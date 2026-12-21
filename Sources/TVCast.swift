import AVFoundation
import KSPlayer
import UIKit

/// Picture on the TV, sound on the iPhone / AirPods.
///
/// The TV gets the file's address over DLNA and plays it itself, muted: nothing is converted. The phone
/// plays the same file with its normal player (sound only) and follows the TV's clock:
/// - start, seek, big gap: the phone waits, paused, a little ahead until the TV gets there;
/// - small drift: up to 5 % faster / slower until it is gone (the pitch stays the same).
/// The phone's play / pause / seek are passed on to the TV, the TV remote's pause / play to the phone.
@MainActor
final class TVCast {
    /// What the TV should play now.
    struct Wanted {
        var video: URL
        var subtitle: String // identifies the chosen subtitle ("" = off)
        var title: String
        var duration: Double
        var id: String { video.path + "|" + subtitle }
    }

    /// The phone's player.
    struct Phone {
        var wanted: () -> Wanted? // nil while a video is being opened
        var isReady: () -> Bool
        var isPlaying: () -> Bool
        var time: () -> Double
        var play: () -> Void
        var pause: () -> Void
        /// Exact, stays paused.
        var seek: (Double) async -> Void
        var rate: (Float) -> Void
        /// Seconds the sound should come later.
        var delay: () -> Double
        /// Stop decoding the picture here.
        var soundOnly: () -> Void
        /// The chosen subtitle as SRT (nil: none, or a picture subtitle).
        var srt: () async -> Data?
        var changed: () -> Void
    }

    enum End { case user, closing, stoppedOnTV, lost, refused(String) }

    let tv: DLNARenderer
    private let phone: Phone
    private let ended: (End) -> Void
    private var loop: Task<Void, Never>?
    private let queue = DispatchQueue(label: "fuadplayer.tvcast", qos: .userInitiated)

    /// The phone is paused by us, not by the user: it waits for the TV.
    private(set) var held = false { didSet { if held != oldValue { holdChanged() } } }
    private(set) var status = "" { didSet { if status != oldValue { phone.changed() } } }
    private var heldAt: Double?
    private var heldSince = 0.0
    private var background = UIBackgroundTaskIdentifier.invalid

    private var intent = true // the user wants it to play
    private var tvPlaying = false
    private var tvEnded = false
    private var pausedSince = 0.0
    private var loaded: Wanted?
    private var seekTarget: Double?
    private var sound: DLNARenderer.Sound?
    private var clock = TVClock()
    private var nextPoll = 0.0
    private var lastCommand = 0.0
    private var lastState = 0.0
    private var misses = 0
    private var oddStates = 0
    private var settleUntil = 0.0
    private var gap = 0.0
    private var gapCount = 0
    private var bigGaps = 0
    private var nudging = false

    private var uptime: Double { ProcessInfo.processInfo.systemUptime }

    init(tv: DLNARenderer, phone: Phone, ended: @escaping (End) -> Void) {
        self.tv = tv
        self.phone = phone
        self.ended = ended
    }

    var summary: String {
        var parts = [status.isEmpty ? (tvPlaying ? "playing" : "paused") : status]
        if tvPlaying { parts.append("TV clock ±\(Int(min(9.99, clock.uncertainty) * 1000)) ms") }
        if !held, gapCount > 0 { parts.append("gap \(Int(gap * 1000)) ms") }
        return parts.joined(separator: " · ")
    }

    func start() {
        intent = phone.isPlaying()
        loop = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let wait = await self?.step() else { return }
                try? await Task.sleep(nanoseconds: UInt64(max(0.02, wait) * 1_000_000_000))
            }
        }
    }

    /// The user moved the position on the phone.
    func userSeeked(to time: Double) {
        seekTarget = time
        tvEnded = false
        heldAt = nil
    }

    /// The user tapped pause while the phone was waiting for the TV.
    func userPausedWhileHeld() {
        held = false
        intent = false
        status = ""
    }

    /// Ends it from the phone's side: the TV stops and gets its sound back.
    func stop(closing: Bool = false) { finish(closing ? .closing : .user) }

    private func finish(_ reason: End) {
        guard loop != nil else { return }
        loop?.cancel()
        loop = nil
        if nudging { phone.rate(1) }
        let wasWaiting = held && intent
        held = false
        let tv = tv, sound = sound
        queue.async {
            if case .stoppedOnTV = reason {} else { _ = tv.stop() }
            if let sound { tv.restore(sound) }
        }
        ended(reason)
        if case .closing = reason { return }
        if wasWaiting { phone.play() }
    }

    private func io<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in queue.async { continuation.resume(returning: work()) } }
    }

    private func nap(_ seconds: Double) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }

    // MARK: - Holding the phone

    private func hold() {
        guard !held, phone.isPlaying() else { return }
        intent = true
        held = true
        heldSince = uptime
        heldAt = nil
        if nudging { nudging = false; phone.rate(1) }
        phone.pause()
    }

    /// A paused app in the background would be put to sleep: ask for time while waiting.
    private func holdChanged() {
        if held {
            background = UIApplication.shared.beginBackgroundTask { [weak self] in
                guard let self else { return }
                UIApplication.shared.endBackgroundTask(self.background)
                self.background = .invalid
            }
        } else if background != .invalid {
            UIApplication.shared.endBackgroundTask(background)
            background = .invalid
        }
        phone.changed()
    }

    // MARK: - One round

    /// Returns the seconds to wait before the next one, nil when it is over.
    private func step() async -> Double? {
        guard loop != nil else { return nil }
        guard let wanted = phone.wanted() else {
            // The next video is being opened: silence here, the old picture stops there.
            if phone.isReady() {
                if phone.isPlaying() { held = false }
                hold()
            }
            if tvPlaying {
                tvPlaying = false
                pausedSince = uptime
                let tv = tv
                _ = await io { tv.pause() }
            }
            return 0.15
        }
        if wanted.id != loaded?.id {
            // Subtitle taps and delay steps: wait until the choice stands still.
            if wanted.video == loaded?.video {
                await nap(1.2)
                guard phone.wanted()?.id == wanted.id else { return 0.1 }
            }
            await load(wanted)
            return 0.05
        }
        let playing = phone.isPlaying()
        if held {
            if playing { held = false } // the user pressed play on the lock screen: aligned again below
        } else {
            intent = playing
        }
        if tvEnded { return 0.5 }
        if intent != tvPlaying {
            if intent { await resumeTV() } else { await pauseTV() }
            return 0.05
        }
        if let target = seekTarget {
            seekTarget = nil
            hold()
            status = "seeking"
            await seekTV(to: target)
            return 0.1
        }
        if uptime >= nextPoll { await poll(wanted) }
        guard loop != nil else { return nil }
        guard intent, tvPlaying else { return 0.5 }
        return await align()
    }

    // MARK: - Commands

    private func load(_ wanted: Wanted) async {
        hold()
        let start = max(0, seekTarget ?? heldAt ?? phone.time())
        seekTarget = nil
        status = "loading on the TV"
        phone.soundOnly()
        let srt = wanted.subtitle.isEmpty ? nil : await phone.srt()
        let tv = tv
        guard let served = await AirPlayServer.shared.castURL(for: wanted.video, mkvType: tv.mkvType, srt: srt) else { return finish(.refused("no Wi-Fi")) }
        guard loop != nil else { return }
        if sound == nil { sound = await io { tv.silence() } }
        let title = wanted.title, duration = wanted.duration
        @Sendable func open() -> DLNARenderer.Reply {
            let r = tv.open(served.video, type: served.type, title: title, duration: duration, size: served.size, captions: served.captions)
            if r.ok { _ = tv.play() }
            return r
        }
        // The first time, the TV asks on its screen whether this phone may play: until then it doesn't
        // answer or says no. So keep asking, slowly, for 45 s.
        let begin = uptime
        var opened = await io { open() }
        var tried = uptime
        var started = false
        while uptime - begin < 45, loop != nil {
            let state = await io { tv.state() }
            if opened.ok, state == "PLAYING" { started = true; break }
            if !opened.ok || uptime - begin > 6 { status = "allow it on the TV" }
            if uptime - tried > 4 {
                tried = uptime
                if !opened.ok {
                    opened = await io { open() }
                } else if state == "STOPPED" || state == "NO_MEDIA_PRESENT" || state == "PAUSED_PLAYBACK" {
                    _ = await io { tv.play() }
                }
            }
            await nap(0.5)
        }
        guard loop != nil else { return }
        guard started else { return finish(.refused(opened.ok ? "it didn't start" : opened.problem)) }
        loaded = wanted
        tvPlaying = true
        tvEnded = false
        misses = 0
        oddStates = 0
        // The new video may have reset the mute.
        if case .unmute? = sound { _ = await io { tv.silence() } }
        if start > 3 { await seekTV(to: start) } else { restartClock() }
        status = "syncing"
    }

    private func seekTV(to time: Double) async {
        let tv = tv
        for _ in 0 ..< 10 where loop != nil {
            if await io({ tv.seek(to: time).ok }) { break }
            await nap(0.5)
        }
        restartClock()
    }

    private func resumeTV() async {
        // After a long pause iOS may have closed our server, and TVs forget the file: open it again.
        if pausedSince > 0, uptime - pausedSince > 30 { loaded = nil; return }
        hold()
        let tv = tv
        _ = await io { tv.play() }
        tvPlaying = true
        status = "syncing"
        restartClock()
    }

    private func pauseTV() async {
        let tv = tv
        _ = await io { tv.pause() }
        tvPlaying = false
        pausedSince = uptime
        lastCommand = uptime
        status = ""
    }

    private func restartClock() {
        clock = TVClock()
        lastCommand = uptime
        nextPoll = uptime + 0.3
        gapCount = 0
        bigGaps = 0
    }

    // MARK: - The TV's clock

    private func poll(_ wanted: Wanted) async {
        let tv = tv
        if tvPlaying {
            guard let p = await io({ tv.position() }) else {
                misses += 1
                nextPoll = uptime + 1
                if misses > 8 { finish(.lost) }
                return
            }
            misses = 0
            clock.add(p.seconds, exact: p.exact, before: p.before, after: p.after)
            nextPoll = clock.nextLook(after: uptime)
        } else {
            nextPoll = uptime + 2
            if uptime - pausedSince > 120 { return }
        }
        // Did somebody use the TV's remote? (Not right after our own commands.)
        guard uptime - lastState > 2.5, uptime - lastCommand > 3 else { return }
        lastState = uptime
        let state = await io { tv.state() }
        guard loop != nil else { return }
        switch state {
        case "STOPPED"?, "NO_MEDIA_PRESENT"?:
            oddStates += 1
            guard oddStates > 1 else { return }
            if wanted.duration > 0, wanted.duration - phone.time() < 20 {
                tvEnded = true // let the sound finish
                if held { held = false; phone.play() }
            } else {
                finish(.stoppedOnTV)
            }
        case "PAUSED_PLAYBACK"? where tvPlaying:
            oddStates += 1
            guard oddStates > 1 else { return }
            oddStates = 0
            tvPlaying = false
            pausedSince = uptime
            intent = false
            if held { held = false } else { phone.pause() }
            status = ""
        case "PLAYING"? where !tvPlaying:
            tvPlaying = true
            intent = true
            held = true
            heldSince = uptime
            heldAt = nil
            status = "syncing"
            restartClock()
        default:
            oddStates = 0
        }
    }

    // MARK: - Following it

    private func align() async -> Double {
        // Usually ±50 ms after a few looks; a TV with a rough clock must not keep the sound waiting forever.
        let patience = held ? uptime - heldSince : 0
        let enough = held ? (patience > 15 ? 1.0 : patience > 8 ? 0.3 : 0.13) : 0.25
        guard clock.runs, clock.uncertainty < enough else { return 0.1 }
        let target = clock.time(at: uptime) - phone.delay()
        if held {
            let ahead = (heldAt ?? phone.time()) - target
            if ahead < -0.05 || ahead > 6 {
                // Jump to a point the TV reaches soon, and wait there.
                let point = max(0, target + 1.5)
                if point < 1.6 { return 0.1 }
                await phone.seek(point)
                heldAt = point
                return 0.02
            }
            if ahead > 0.5 { return min(ahead - 0.4, 0.3) }
            await nap(max(0, ahead - 0.04))
            guard loop != nil, held, seekTarget == nil else { return 0.05 }
            held = false
            heldAt = nil
            phone.play()
            status = ""
            settleUntil = uptime + 1.2
            gapCount = 0
            bigGaps = 0
            return 0.3
        }
        guard uptime > settleUntil else { return 0.2 }
        let now = phone.time() - target
        gap = gapCount == 0 ? now : gap * 0.75 + now * 0.25
        gapCount += 1
        if abs(now) > 1.2 {
            bigGaps += 1
            if bigGaps > 3 {
                status = "syncing"
                hold()
            }
            return 0.2
        }
        bigGaps = 0
        if gapCount < 5 { return 0.15 }
        if nudging ? abs(gap) > 0.02 : abs(gap) > 0.06 {
            nudging = true
            let size = max(0.01, min(0.05, abs(gap) * 0.3))
            phone.rate(Float(gap > 0 ? 1 - size : 1 + size))
            return 0.2
        }
        if nudging {
            nudging = false
            phone.rate(1)
        }
        return 0.5
    }
}

/// The TV only says whole seconds ("0:12:34"). Each answer still limits where it really is: with
/// position = uptime + offset, an answer s read between t0 and t1 means s - t1 ≤ offset < s + 1 - t0.
/// Asking around the moment the second changes narrows that to the network's delay after a few answers.
struct TVClock {
    private var low = -Double.infinity
    private var high = Double.infinity
    private var updated = 0.0
    private var last: (seconds: Double, at: Double)?
    private var steps = 0

    /// It was seen running (not just loaded or jumping).
    var runs: Bool { steps >= 2 }
    var uncertainty: Double { high - low < 100 ? (high - low) / 2 : 100 }
    func time(at uptime: Double) -> Double { uptime + (low + high) / 2 }

    mutating func add(_ seconds: Double, exact: Bool, before: Double, after: Double) {
        let newLow = seconds - after
        let newHigh = seconds + (exact ? 0.02 : 1) - before
        defer { updated = after; if last?.seconds != seconds { last = (seconds, after) } }
        if let last {
            let moved = seconds - last.seconds, passed = after - last.at
            if abs(moved - passed) > 1.6 {
                // Jumped or standing still (loading): start again.
                (low, high) = (newLow, newHigh)
                steps = 0
                return
            }
            if moved > 0 { steps += 1 }
        } else {
            (low, high) = (newLow, newHigh)
            return
        }
        // Two clocks never run exactly alike.
        let age = max(0, after - updated) * 0.003
        low -= age
        high += age
        let a = max(low, newLow), b = min(high, newHigh)
        if a < b {
            (low, high) = (a, b)
        } else if newLow >= high {
            // The TV is a little further than thought.
            (low, high) = (newLow, min(newHigh, newLow + 0.12))
        } else {
            (low, high) = (max(newLow, newHigh - 0.12), newHigh)
        }
    }

    /// Best moment for the next question: when the second should be changing.
    func nextLook(after uptime: Double) -> Double {
        guard uncertainty < 100, steps > 0 else { return uptime + 0.35 }
        let earliest = uptime + (uncertainty > 0.06 ? 0.25 : 4)
        let position = time(at: earliest)
        return earliest + (position.rounded(.up) - position)
    }
}

/// iOS keeps an app's sound on the AirPlay TV as long as it can: once the picture ends, the TV stays
/// on as an AirPlay speaker. These steps bring the sound back to the phone (speaker, headphones, AirPods),
/// each one firmer than the one before; after each it is checked where the sound really goes.
@MainActor
enum LocalSound {
    static var onAirPlay: Bool {
        AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
    }

    static var outputs: String {
        let names = AVAudioSession.sharedInstance().currentRoute.outputs.map(\.portName)
        return names.isEmpty ? "none" : names.joined(separator: "+")
    }

    /// Returns whether the sound left AirPlay, and what each step did (for Playback Stats).
    /// Nothing should be playing meanwhile.
    static func enter() async -> (ok: Bool, log: String) {
        KSOptions.keepsAudioSession = true
        let session = AVAudioSession.sharedInstance()
        var log: [String] = []
        func attempt(_ name: String, _ work: () throws -> Void) async -> Bool {
            var note = ""
            do { try work() } catch { note = " err\((error as NSError).code)" }
            for _ in 0 ..< 15 {
                try? await Task.sleep(nanoseconds: 100_000_000)
                if !onAirPlay { break }
            }
            // It must stay there: iOS sometimes goes back to the TV a moment later.
            if !onAirPlay { try? await Task.sleep(nanoseconds: 500_000_000) }
            log.append("\(name)→\(outputs)\(note)")
            return !onAirPlay
        }
        let options: AVAudioSession.CategoryOptions = [.defaultToSpeaker, .allowBluetoothA2DP]
        if await attempt("a", {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            try session.setCategory(.playAndRecord, mode: .default, options: options)
            try session.setActive(true)
        }) { return (true, log.joined(separator: " ")) }
        if await attempt("b", { try session.overrideOutputAudioPort(.speaker) }) {
            // The speaker was forced: give AirPods / headphones a chance, unless that means the TV again.
            if await attempt("b2", { try session.overrideOutputAudioPort(.none) }) { return (true, log.joined(separator: " ")) }
            if await attempt("b3", { try session.overrideOutputAudioPort(.speaker) }) { return (true, log.joined(separator: " ")) }
        }
        if await attempt("c", {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            try session.setCategory(.multiRoute, mode: .default, options: [])
            try session.setActive(true)
        }) { return (true, log.joined(separator: " ")) }
        if await attempt("d", {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            try session.setCategory(.playAndRecord, mode: .videoRecording, options: options)
            try session.setActive(true)
            try session.overrideOutputAudioPort(.speaker)
        }) { return (true, log.joined(separator: " ")) }
        return (false, log.joined(separator: " "))
    }

    static func leave() {
        guard KSOptions.keepsAudioSession else { return }
        KSOptions.keepsAudioSession = false
        PlayerModel.disableAutoAirPlay()
        try? AVAudioSession.sharedInstance().setActive(true)
    }
}

enum SRT {
    static func data(_ cues: [SubtitleCue], delay: Double) -> Data {
        func clock(_ t: Double) -> String {
            let ms = Int((max(0, t) * 1000).rounded())
            return String(format: "%02d:%02d:%02d,%03d", ms / 3_600_000, ms / 60000 % 60, ms / 1000 % 60, ms % 1000)
        }
        var text = "\u{FEFF}"
        for (i, cue) in cues.sorted(by: { $0.start < $1.start }).enumerated() {
            text += "\(i + 1)\r\n\(clock(cue.start + delay)) --> \(clock(cue.end + delay))\r\n"
            text += cue.text.replacingOccurrences(of: "\n\n", with: "\n").replacingOccurrences(of: "\n", with: "\r\n") + "\r\n\r\n"
        }
        return Data(text.utf8)
    }
}
