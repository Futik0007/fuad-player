import AVFoundation
import KSPlayer

/// "Sound on iPhone" while the picture plays on an AirPlay TV.
///
/// The TV gets the HLS stream without its audio (`v-master…`), the phone plays the same stream's audio
/// (`a-master.m3u8`) with a second, never external AVPlayer. This class keeps that sound on the TV's
/// clock: a big gap (start, seek, stall) is closed with one exact seek and a timed start, a small drift
/// by playing up to 4 % faster or slower until it is gone (pitch stays the same).
@MainActor
final class PhoneSound {
    struct Video {
        var time: Double
        var rate: Float // 0 = paused
    }

    /// The TV's position, nil while there is none (loading, seeking, engine change).
    var video: () -> Video? = { nil }
    /// Positive: the sound comes later.
    var delay: () -> Double = { 0 }

    private let player = AVPlayer()
    private var loop: Task<Void, Never>?
    private var active = false
    private var aligning = false
    private var holdUntil = Date.distantPast
    private var lead = 0.4
    private var drift = 0.0
    private var settled = 0
    private var lastVideo: (time: Double, date: Date)?
    private var url: URL?

    var status: String {
        guard let item = player.currentItem else { return "no sound loaded" }
        if item.status == .failed {
            let e = item.error as NSError?
            return "sound failed: \(e?.domain ?? "?") \(e?.code ?? 0)"
        }
        guard active else { return "waiting" }
        return player.rate > 0 ? "in sync ±\(Int(abs(drift) * 1000)) ms" : "paused"
    }

    init() {
        player.allowsExternalPlayback = false
        // Needed for the timed start (setRate(_:time:atHostTime:)).
        player.automaticallyWaitsToMinimizeStalling = false
        player.preventsDisplaySleepDuringVideoPlayback = false
    }

    func load(_ url: URL) {
        guard url != self.url else { return }
        self.url = url
        let item = AVPlayerItem(url: url)
        item.audioTimePitchAlgorithm = .timeDomain
        item.preferredForwardBufferDuration = 15
        player.replaceCurrentItem(with: item)
        reset()
    }

    /// Start following the TV (the audio route is on the phone now).
    func start() {
        guard loop == nil else { return }
        active = true
        reset()
        loop = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let wait = self?.follow() else { return }
                try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            }
        }
    }

    func stop() {
        loop?.cancel()
        loop = nil
        active = false
        player.pause()
        player.replaceCurrentItem(with: nil)
        url = nil
        reset()
    }

    private func reset() {
        aligning = false
        holdUntil = .distantPast
        lead = 0.4
        drift = 0
        settled = 0
        lastVideo = nil
    }

    /// One look at both clocks; returns when to look again (seldom once in sync: fewer wake-ups).
    private func follow() -> Double {
        guard let item = player.currentItem, item.status == .readyToPlay, !aligning else { return 0.25 }
        guard let v = video(), v.rate > 0, !stalled(v) else {
            if player.rate != 0 { player.pause() }
            drift = 0
            settled = 0
            return 0.25
        }
        guard Date() > holdUntil else { return 0.1 }
        let gap = player.currentTime().seconds - (v.time - delay())
        guard gap.isFinite else { return 0.25 }
        if player.rate == 0 || abs(gap) > 0.35 {
            align()
            return 0.1
        }
        drift = settled == 0 ? gap : drift * 0.7 + gap * 0.3
        settled += 1
        var rate = v.rate
        if abs(drift) > 0.03 { rate *= Float(1 - max(-0.04, min(0.04, drift * 0.4))) }
        if abs(player.rate - rate) > 0.002 { player.rate = rate }
        return abs(drift) < 0.04 && settled > 12 ? 1 : 0.25
    }

    /// The TV says "playing" but its position stands still (it is loading).
    private func stalled(_ v: Video) -> Bool {
        guard let last = lastVideo, abs(v.time - last.time) < 0.01 else {
            lastVideo = (v.time, Date())
            return false
        }
        return Date().timeIntervalSince(last.date) > 0.6
    }

    /// Go a little ahead of the TV, wait there, and start exactly when the TV arrives.
    private func align() {
        guard let v = video() else { return }
        aligning = true
        let item = player.currentItem
        player.pause()
        let target = max(0, v.time - delay() + lead * Double(v.rate))
        player.seek(to: CMTime(seconds: target, preferredTimescale: 90000), toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] done in
            Task { @MainActor in
                guard let self, self.active, self.player.currentItem === item else { return }
                self.aligning = false
                guard done, let v = self.video(), v.rate > 0 else { return }
                let wait = (target - (v.time - self.delay())) / Double(v.rate)
                if wait < 0.03 {
                    // Loading took longer than the head start: take a bigger one.
                    self.lead = min(4, self.lead * 1.7)
                    return
                }
                guard wait < 6 else { return } // the TV jumped meanwhile
                let host = CMTimeAdd(CMClockGetTime(CMClockGetHostTimeClock()), CMTime(seconds: wait, preferredTimescale: 90000))
                self.player.setRate(v.rate, time: CMTime(seconds: target, preferredTimescale: 90000), atHostTime: host)
                self.drift = 0
                self.settled = 0
                self.holdUntil = Date().addingTimeInterval(wait + 0.4)
            }
        }
    }
}

/// iOS moves an app's sound to the AirPlay TV together with the picture and has no documented switch to
/// split them. These audio session set-ups don't use AirPlay for sound, so the sound should fall back to
/// the phone / headphones; whether the picture stays on the TV is up to iOS and is checked after each one.
enum PhoneSoundMethod: Int, CaseIterable, Identifiable {
    case record = 0, multiRoute, ambient, unchanged

    var id: Int { rawValue }
    var name: String {
        switch self {
        case .record: "1 · No-AirPlay session"
        case .multiRoute: "2 · Multi-route session"
        case .ambient: "3 · Ambient (screen on)"
        case .unchanged: "4 · Unchanged session"
        }
    }

    /// Tried by itself, in this order. (4 can't be checked by the app: only you hear where it comes out.)
    static let automatic: [PhoneSoundMethod] = [.record, .multiRoute, .ambient]

    @MainActor
    func apply() throws {
        let session = AVAudioSession.sharedInstance()
        KSOptions.keepsAudioSession = true
        switch self {
        case .record: try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker, .allowBluetoothA2DP])
        case .multiRoute: try session.setCategory(.multiRoute, mode: .default, options: [])
        case .ambient: try session.setCategory(.ambient, mode: .default, options: [])
        case .unchanged: break
        }
        try session.setActive(true)
    }

    @MainActor
    static func restore() {
        guard KSOptions.keepsAudioSession else { return }
        KSOptions.keepsAudioSession = false
        PlayerModel.disableAutoAirPlay()
        try? AVAudioSession.sharedInstance().setActive(true)
    }
}
