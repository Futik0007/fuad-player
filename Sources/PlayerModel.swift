import AVFoundation
import Combine
import KSPlayer
import MediaPlayer
import SwiftUI
#if canImport(Translation)
import Translation
#endif

/// State and actions of the full-screen player. Wraps KSPlayer's coordinator and adds
/// everything Infuse's player offers: zoom modes, aspect override, volume boost,
/// audio / subtitle delay, chapters, skip intro / credits, up next, playlist.
@MainActor
final class PlayerModel: ObservableObject {
    let coordinator = KSVideoPlayer.Coordinator()
    let settings = AppSettings.shared
    private weak var library: Library?

    @Published private(set) var item: VideoItem
    @Published private(set) var options: KSOptions
    let playlist: [VideoItem]

    // Playback state
    /// Shown in the UI; only refreshed while the controls are on screen (saves power).
    @Published private(set) var currentTime: Double = 0
    /// Always-current playback position used by the logic.
    private(set) var now: Double = 0
    /// Set while the engine is being swapped (AirPlay ↔ FFmpeg): where to continue once the new
    /// engine is ready. AVPlayer ignores `startPlayTime`, so the position is applied with a seek.
    private var resumeAt: Double?
    private var resumePlaying = true
    @Published private(set) var duration: Double = 0
    @Published private(set) var isPlaying = false
    @Published private(set) var isBuffering = true
    @Published private(set) var errorText: String?
    @Published private(set) var isReady = false

    // UI state
    @Published var controlsVisible = true
    @Published var isScrubbing = false
    @Published var scrubTime: Double = 0
    @Published var panel: Panel?
    @Published var showAdvanced = false
    @Published var showSubtitleImporter = false

    // Picture
    @Published var zoomMode: ZoomMode { didSet { applyContentMode() } }
    @Published var aspect: AspectOverride = .auto { didSet { applyContentMode() } }
    @Published var customZoom: CGFloat = 1
    @Published private(set) var naturalSize: CGSize = .zero
    @Published var brightness: Double = Double(UIScreen.main.brightness) {
        didSet { UIScreen.main.brightness = CGFloat(brightness) }
    }

    // Press-and-hold 2×
    @Published private(set) var holdBoost = false
    private var wasPausedBeforeHold = false

    // Sound
    @Published var speed: Double {
        didSet {
            // The TV only plays at normal speed.
            if cast != nil, speed != 1 {
                speed = 1
                showToast("Normal speed only while the picture is on the TV")
                return
            }
            coordinator.playbackRate = Float(speed)
            (options as? SmoothOptions)?.fastMode = speed > 1.2
        }
    }
    @Published var volumeBoost: Int { didSet { applyAudioFilters() } }
    @Published var nightMode: Bool = false {
        didSet { applyAudioFilters(); settings.nightMode = nightMode }
    }
    @Published var showStats = false
    @Published var audioDelayMs: Int = 0 { didSet { options.videoDelay = -Double(audioDelayMs) / 1000 } }

    // Subtitles
    @Published var subtitleDelayMs: Int = 0 { didSet { coordinator.subtitleModel.subtitleDelay = Double(subtitleDelayMs) / 1000 } }
    @Published private(set) var trackRevision = 0

    // Chapters / skip
    @Published private(set) var chapters: [Chapter] = []
    @Published private(set) var skipSegment: SkipSegment?
    @Published private(set) var upNextCountdown: Int?
    private var skippedSegments = Set<String>()
    /// Intro / recap / credits times from TheIntroDB / IntroDB (when the file's chapters don't name them).
    private var onlineMarkers: [SkipMarker] = []
    private var markerSource = "—"
    private var markerTask: Task<Void, Never>?
    private var markersItemID: String?
    private var autoSkipDeadline: Date?
    private var upNextCancelled = false

    // Live previews
    @Published private(set) var thumbnails: [FFThumbnail] = []
    private var thumbnailTask: Task<Void, Never>?

    // AirPlay: KSPlayer's FFmpeg engine can only send sound over AirPlay, so files AVPlayer can open
    // are switched to the AVPlayer engine while an AirPlay route is active (picture + sound on the TV).
    @Published private(set) var engineToken = 0
    @Published private(set) var airPlayActive = false {
        didSet {
            guard airPlayActive != oldValue else { return }
            if airPlayActive {
                MacRemote.shared.startBrowsing()
                // Looking for the Mac helper costs network wake-ups: stop if the receiver isn't one.
                DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
                    guard let self, self.airPlayActive, self.remoteMac == nil else { return }
                    MacRemote.shared.stopBrowsing()
                }
            } else {
                MacRemote.shared.stopBrowsing()
            }
        }
    }
    /// While AirPlay is active for an MKV, playback uses an MP4 copy made by `Remuxer`.
    @Published private(set) var playbackURL: URL?
    @Published private(set) var airPlayProgress: Double?
    /// AirPlay is active for a file AVPlayer can't open: sound goes to the device, picture stays here
    /// until the user taps "Send Picture" (the device may be a speaker or a Mac, not a TV).
    @Published private(set) var airPlaySoundOnly = false
    private var remuxTask: Task<Void, Never>?
    /// Files whose AirPlay copy is made without subtitle tracks (a TV refused the one with them).
    private static var plainAirPlayItems = Set<String>()
    /// What the AirPlay receiver said when it refused the video (Playback Info).
    @Published private(set) var airPlayError: String?

    var currentURL: URL { playbackURL ?? item.url }
    private var routeObserver: NSObjectProtocol?
    private var metadataSink: AnyCancellable?
    private var remoteSink: AnyCancellable?
    private var externalObserver: AnyCancellable?
    @Published private(set) var onExternalDisplay = false

    private var ticker: AnyCancellable?
    private var backgroundWork: DispatchWorkItem?
    private var lifecycleObservers: [NSObjectProtocol] = []
    private var hideWork: DispatchWorkItem?
    private var lastSaved = Date.distantPast
    private var nowPlayingTime: Double = 0
    private var nowPlayingDate = Date()
    private var externalSubtitleURLs: [URL]
    var onClose: (() -> Void)?

    enum Panel { case quickMenu, episodes }

    struct SkipSegment: Equatable {
        enum Kind { case intro, recap, credits }
        let kind: Kind
        let start: Double
        let end: Double
        var title: String {
            switch kind {
            case .intro: "Skip Intro"
            case .recap: "Skip Recap"
            case .credits: "Skip Credits"
            }
        }
        var key: String { "\(kind)-\(Int(start))" }
    }

    init(item: VideoItem, library: Library) {
        self.item = item
        self.library = library
        let folderItems = library.items
            .filter { $0.folder == item.folder }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        if let queue = library.queue, queue.contains(item) {
            playlist = queue
        } else {
            playlist = folderItems.isEmpty ? [item] : folderItems
        }
        externalSubtitleURLs = library.externalSubtitles(for: item)
        let s = AppSettings.shared
        zoomMode = s.defaultZoom
        speed = s.defaultSpeed
        volumeBoost = s.defaultVolumeBoost
        nightMode = s.nightMode
        options = Self.makeOptions(startTime: s.resumePlayback ? library.startTime(for: item) : 0, speed: s.defaultSpeed)
        KSOptions.canBackgroundPlay = s.backgroundPlayback
        KSOptions.canStartPictureInPictureAutomaticallyFromInline = s.autoPiP
        applyAudioFilters()
        // Online show / episode names and artwork (they may arrive while the video plays).
        MetadataStore.shared.lookUp(playlist)
        metadataSink = MetadataStore.shared.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.objectWillChange.send() }
        }
        remoteSink = MacRemote.shared.objectWillChange.sink { [weak self] _ in
            DispatchQueue.main.async { self?.objectWillChange.send() }
        }
        // AirPlay detection: the audio route says whether sound goes to an AirPlay device.
        routeObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.checkAirPlayRoute() }
        }
        externalObserver = ExternalDisplay.shared.$isConnected.dropFirst().sink { [weak self] _ in
            Task { @MainActor in self?.updateExternalDisplay() }
        }
        ticker = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        let center = NotificationCenter.default
        lifecycleObservers = [
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.enteredBackground() }
            },
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.enteringForeground() }
            },
        ]
    }

    // MARK: - Power

    /// The screen may lock while a video plays on the TV/Mac (like Infuse); during local playback it stays on.
    private func updateIdleTimer() {
        let off = isPlaying && !airPlayActive && cast == nil
        // KSPlayer switches it on in play(), so compare with the real value.
        guard UIApplication.shared.isIdleTimerDisabled != off else { return }
        UIApplication.shared.isIdleTimerDisabled = off
    }

    /// Listening with the screen locked: after a short while stop reading and decoding the picture
    /// (nobody sees it), so only the sound is decoded. Quick app switches are not affected.
    private func enteredBackground() {
        backgroundWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.suspendVideo() }
        backgroundWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 15, execute: work)
    }

    private func enteringForeground() {
        backgroundWork?.cancel()
        backgroundWork = nil
        if cast == nil { resumeVideo() }
    }

    private func suspendVideo() {
        guard UIApplication.shared.applicationState == .background, isPlaying, !airPlayActive, !onExternalDisplay, cast == nil,
              let me = player as? KSMEPlayer, me.pipController?.isPictureInPictureActive != true,
              let smooth = options as? SmoothOptions, !smooth.videoSuspended,
              var track = me.tracks(mediaType: .video).first(where: { $0.isEnabled })
        else { return }
        smooth.videoSuspended = true
        track.isEnabled = false
        // Drop the queued pictures too (an exact seek, so the sound doesn't jump).
        accurateSeek(to: now)
    }

    private func resumeVideo() {
        guard let smooth = options as? SmoothOptions, smooth.videoSuspended else { return }
        smooth.videoSuspended = false
        guard let me = player as? KSMEPlayer, var track = me.tracks(mediaType: .video).first else { return }
        track.isEnabled = true
        accurateSeek(to: max(0, now))
    }

    private func accurateSeek(to time: Double) {
        guard let layer = coordinator.playerLayer else { return }
        let wasAccurate = options.isAccurateSeek
        options.isAccurateSeek = true
        layer.seek(time: time, autoPlay: coordinator.state.isPlaying) { [weak self] _ in
            Task { @MainActor in self?.options.isAccurateSeek = wasAccurate }
        }
    }

    private static func makeOptions(startTime: Double, speed: Double) -> KSOptions {
        let o = SmoothOptions()
        o.fastMode = speed > 1.2
        o.startPlayTime = startTime
        o.startPlayRate = Float(speed)
        o.autoSelectEmbedSubtitle = false
        o.isAccurateSeek = false
        o.hardwareDecode = true
        // Picture in Picture only from the mini player button, unless the user turned it on for Home.
        o.canStartPictureInPictureAutomaticallyFromInline = AppSettings.shared.autoPiP
        return o
    }

    var player: MediaPlayerProtocol? { coordinator.playerLayer?.player }

    // MARK: - Lifecycle callbacks from KSVideoPlayer

    func stateChanged(_ layer: KSPlayerLayer, _ state: KSPlayerState) {
        // KSPlayer forces AVPlayer for every new URL once an AirPlay route was seen, and AVPlayer can't
        // open MKV, so the next video stayed black. The engine is chosen here instead.
        NotificationCenter.default.removeObserver(layer, name: .MPVolumeViewWirelessRouteActiveDidChange, object: nil)
        switch state {
        case .readyToPlay:
            isReady = true
            readyAt = Date()
            Self.disableAutoAirPlay()
            layer.player.allowsExternalPlayback = true
            layer.player.usesExternalPlaybackWhileExternalScreenIsActive = true
            errorText = nil
            duration = layer.player.duration
            resumeAfterEngineSwitch(layer)
            naturalSize = layer.player.naturalSize
            chapters = layer.player.chapters
            loadOnlineMarkers()
            coordinator.playbackRate = Float(speed)
            applyContentMode()
            applyAudioFilters()
            selectPreferredAudio()
            // External subtitles next to the file; embedded ones are added ~1 s later by KSPlayer.
            if !externalSubtitleURLs.isEmpty {
                coordinator.subtitleModel.addSubtitle(dataSouce: URLSubtitleDataSouce(urls: externalSubtitleURLs.map(SubtitleFiles.utf8Version)))
            }
            coordinator.subtitleModel.subtitleDelay = Double(subtitleDelayMs) / 1000
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                self?.selectPreferredSubtitle()
            }
            startThumbnails()
            scheduleHide()
            if playbackURL == nil {
                rememberMediaInfo(layer.player)
                prepareForAirPlay()
            }
            updateExternalDisplay()
            checkAirPlayRoute()
            if playbackURL != nil {
                Task { @MainActor [weak self] in await self?.selectCopySubtitle() }
            }
            Task { @MainActor [weak self] in
                // KSPlayer fills in its own (empty) info first; overwrite it a moment later.
                try? await Task.sleep(nanoseconds: 300_000_000)
                self?.updateNowPlaying(full: true)
            }
        case .error:
            if retryAirPlayIfRefused(nil) { break }
            resumeAt = nil
            errorText = "This file couldn't be played."
            isBuffering = false
        case .buffering:
            isBuffering = true
        case .bufferFinished:
            isBuffering = false
        default:
            break
        }
        isPlaying = state.isPlaying || cast?.held == true
    }

    func finished(error: Error?) {
        if let error {
            // The state change came first without the reason; keep the real one for Playback Stats.
            if airPlayActive, airPlayError == nil || airPlayError == "unknown" {
                airPlayError = Self.describe(error, item: nil)
            }
            if retryAirPlayIfRefused(error) { return }
            if airPlayActive, playbackURL == nil, remuxTask != nil || airPlayProgress != nil { return }
            errorText = error.localizedDescription
            return
        }
        saveProgress(markFinished: true)
        if sleepAtEnd {
            sleepAtEnd = false
            sleepDeadline = nil
            coordinator.playerLayer?.pause()
            showControls(autoHide: false)
            return
        }
        switch loopMode {
        case .one:
            seek(to: 0)
            coordinator.playerLayer?.play()
            return
        case .all:
            if let next = nextItem { play(next) } else if let first = playlist.first { play(first) }
            return
        case .off:
            break
        }
        if settings.continuousPlayback, let next = nextItem, !upNextCancelled {
            play(next)
        } else {
            showControls(autoHide: false)
        }
    }

    // MARK: - Ticker

    private var backgroundTicks = 0

    private func tick() {
        guard let player else { return }
        // Screen locked / app in the background: once a second is plenty (fewer wake-ups).
        if UIApplication.shared.applicationState == .background {
            backgroundTicks += 1
            if backgroundTicks % 4 != 0 { return }
        }
        let t = player.currentPlaybackTime
        if t.isFinite, !isScrubbing, resumeAt == nil { now = max(0, t) }
        // Publishing re-renders the player UI, so only do it when something on screen shows it.
        if controlsVisible, !isScrubbing, abs(currentTime - now) >= 0.2 { currentTime = now }
        let d = player.duration
        if d.isFinite, d > 0, abs(d - duration) > 0.5 { duration = d }
        // Waiting for the TV (TVCast) counts as playing.
        let playing = coordinator.state.isPlaying || cast?.held == true
        if playing != isPlaying {
            isPlaying = playing
            updateNowPlaying(full: false)
        }
        updateIdleTimer()
        askTVAboutDLNA()
        updateSkipSegment()
        updateUpNext()
        checkSleepTimer()
        checkABRepeat()
        if resumeAt == nil, Date().timeIntervalSince(lastSaved) > 10 { saveProgress(quiet: true) }
        // Lock screen: iOS counts the time on by itself; rewrite it only after a jump (seek) or speed change.
        let expected = nowPlayingTime + (isPlaying ? speed * Date().timeIntervalSince(nowPlayingDate) : 0)
        if abs(now - expected) > 1.5 { updateNowPlaying(full: false) }
    }

    // MARK: - Transport

    func togglePlay() {
        guard let layer = coordinator.playerLayer else { return }
        if let cast, cast.held {
            cast.userPausedWhileHeld()
            isPlaying = false
            showControls(autoHide: false)
        } else if coordinator.state.isPlaying {
            layer.pause()
            isPlaying = false
            showControls(autoHide: false)
        } else {
            layer.play()
            isPlaying = true
            scheduleHide()
        }
    }

    func beginHoldBoost() {
        guard !holdBoost, coordinator.playerLayer != nil, cast == nil else { return }
        holdBoost = true
        wasPausedBeforeHold = !coordinator.state.isPlaying
        coordinator.playbackRate = 2
        (options as? SmoothOptions)?.fastMode = true
        if wasPausedBeforeHold { coordinator.playerLayer?.play() }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        hideWork?.cancel()
        panel = nil
        controlsVisible = false
    }

    func endHoldBoost() {
        guard holdBoost else { return }
        holdBoost = false
        coordinator.playbackRate = Float(speed)
        (options as? SmoothOptions)?.fastMode = speed > 1.2
        if wasPausedBeforeHold { coordinator.playerLayer?.pause() }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    func seek(to time: Double) {
        let target = min(max(0, time), max(0, duration - 0.5))
        currentTime = target
        now = target
        // Keep the current state: seeking while paused stays paused (like Infuse).
        coordinator.playerLayer?.seek(time: target, autoPlay: coordinator.state.isPlaying) { _ in }
        cast?.userSeeked(to: target)
    }

    func skipForward() { skip(forward: true) }
    func skipBackward() { skip(forward: false) }

    private func skip(forward: Bool) {
        switch settings.skipMode {
        case .time:
            seek(to: now + Double(forward ? settings.forwardSkip : -settings.backwardSkip))
        case .chapters:
            if forward {
                if let next = chapters.first(where: { $0.start > now + 1 }) { seek(to: next.start) } else { seek(to: now + Double(settings.forwardSkip)) }
            } else {
                let previous = chapters.last { $0.start < now - 3 }
                seek(to: previous?.start ?? 0)
            }
        case .videos:
            if forward { if let next = nextItem { play(next) } } else {
                if now > 5 || previousItem == nil { seek(to: 0) } else if let p = previousItem { play(p) }
            }
        }
        scheduleHide()
    }

    var forwardIcon: String {
        switch settings.skipMode {
        case .time: return Self.skipIcon(forward: true, seconds: settings.forwardSkip)
        case .chapters: return "forward.end"
        case .videos: return "forward.end.alt"
        }
    }

    var backwardIcon: String {
        switch settings.skipMode {
        case .time: return Self.skipIcon(forward: false, seconds: settings.backwardSkip)
        case .chapters: return "backward.end"
        case .videos: return "backward.end.alt"
        }
    }

    /// Plain circular arrows like Infuse (the interval is shown when you double-tap).
    private static func skipIcon(forward: Bool, seconds _: Int) -> String {
        forward ? "goforward" : "gobackward"
    }

    // MARK: - Controls visibility

    func showControls(autoHide: Bool = true) {
        currentTime = now
        withAnimation(.easeOut(duration: 0.2)) { controlsVisible = true }
        if autoHide { scheduleHide() } else { hideWork?.cancel() }
    }

    func toggleControls() {
        if controlsVisible, panel == nil {
            withAnimation(.easeOut(duration: 0.2)) { controlsVisible = false }
        } else if panel != nil {
            withAnimation { panel = nil }
            scheduleHide()
        } else {
            showControls()
        }
    }

    func scheduleHide() {
        hideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, self.isPlaying, !self.isScrubbing, self.panel == nil, !self.showAdvanced else { return }
                withAnimation(.easeOut(duration: 0.3)) { self.controlsVisible = false }
            }
        }
        hideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 4, execute: work)
    }

    // MARK: - Picture

    func applyContentMode() {
        guard let player else { return }
        if aspect != .auto {
            player.contentMode = .scaleToFill
            return
        }
        switch zoomMode {
        case .fit, .zoom: player.contentMode = .scaleAspectFit
        case .fill: player.contentMode = .scaleAspectFill
        case .stretch: player.contentMode = .scaleToFill
        }
    }

    func cycleZoom() {
        switch zoomMode {
        case .fit: zoomMode = .fill
        case .fill: zoomMode = .stretch
        case .stretch, .zoom: zoomMode = .fit
        }
        customZoom = 1
        settings.defaultZoom = zoomMode == .zoom ? .fit : zoomMode
    }

    /// Size of the video view inside the container for the current aspect override.
    func videoFrame(in size: CGSize) -> CGSize {
        guard let ratio = aspect.ratio, size.width > 0, size.height > 0 else { return size }
        if size.width / size.height > ratio {
            return CGSize(width: size.height * ratio, height: size.height)
        } else {
            return CGSize(width: size.width, height: size.width / ratio)
        }
    }

    func togglePiP() {
        coordinator.playerLayer?.isPipActive.toggle()
    }

    // MARK: - Audio

    var audioTracks: [MediaPlayerTrack] { player?.tracks(mediaType: .audio) ?? [] }

    var currentAudioTrack: MediaPlayerTrack? { audioTracks.first { $0.isEnabled } }

    func select(audio track: MediaPlayerTrack, remember: Bool = true) {
        player?.select(track: track)
        trackRevision += 1
        if remember, let code = track.languageCode, !code.isEmpty {
            UserDefaults.standard.set(SubtitleMemory.normalize(code), forKey: "lastAudioLanguage")
        }
    }

    private func selectPreferredAudio() {
        let lang = UserDefaults.standard.string(forKey: "lastAudioLanguage") ?? settings.audioLanguage
        guard !lang.isEmpty else { return }
        let tracks = audioTracks
        if let match = tracks.first(where: { Self.matches($0.languageCode, $0.name, lang) }), !match.isEnabled {
            select(audio: match, remember: false)
        }
    }

    private func applyAudioFilters() {
        var filters = options.audioFilters.filter { !$0.hasPrefix("volume=") && !$0.hasPrefix("acompressor") }
        if nightMode {
            // Night mode: quiet the explosions, keep dialogue (dynamic range compression).
            filters.append("acompressor=threshold=0.08:ratio=4:attack=10:release=150:makeup=2.5")
        }
        if volumeBoost > 0 {
            filters.append("volume=\(String(format: "%.2f", 1 + Double(volumeBoost) / 100))")
        }
        options.audioFilters = filters
    }

    var volumeBoostText: String { volumeBoost == 0 ? "Disabled" : "+\(volumeBoost)%" }

    // MARK: - Subtitles

    /// The subtitles to offer. During AirPlay with the MP4 copy these are the copy's own text tracks
    /// (AVPlayer shows them on the TV); otherwise KSPlayer's list, without duplicates (each engine
    /// start adds its tracks again; the newest object of an ID is the live one).
    var subtitleInfos: [any SubtitleInfo] {
        if usingCopySubtitles { return copySubtitles }
        var seen = Set<String>()
        let newestFirst = coordinator.subtitleModel.subtitleInfos.reversed().filter { seen.insert($0.subtitleID).inserted }
        return Array(newestFirst.reversed())
    }

    var selectedSubtitleID: String? {
        if usingCopySubtitles { return copySubtitles.first { $0.isEnabled }?.subtitleID }
        return coordinator.subtitleModel.selectedSubtitleInfo?.subtitleID
    }

    var selectedSubtitleName: String {
        let info: (any SubtitleInfo)?
        if usingCopySubtitles {
            info = copySubtitles.first { $0.isEnabled }
        } else {
            info = coordinator.subtitleModel.selectedSubtitleInfo
        }
        guard let info else { return "Off" }
        return Self.displayName(info)
    }

    /// `remember`: the user picked this, so the next video starts with a matching subtitle.
    func selectSubtitle(id: String?, remember: Bool = true) {
        let info = subtitleInfos.first { $0.subtitleID == id }
        if usingCopySubtitles {
            selectCopySubtitle(info as? CopySubtitle)
        } else {
            coordinator.subtitleModel.selectedSubtitleInfo = info
            if let track = info as? MediaPlayerTrack {
                player?.select(track: track)
            }
        }
        // Carry the choice over when the engine changes (AirPlay on / off).
        subtitleRestore = (id: usingCopySubtitles ? nil : id, memory: SubtitleMemory.make(info))
        trackRevision += 1
        if remember { SubtitleMemory.save(info) }
    }

    // MARK: Translated subtitles (Apple Translation, iOS 18+)

    struct TranslationJob: Identifiable {
        let id = UUID()
        let source: String?
        let target: String
        let cues: [SubtitleCue]
        let cacheURL: URL
    }

    @Published private(set) var translationJob: TranslationJob?
    @Published private(set) var translationProgress: Double?

    static let translationLanguages: [(code: String, name: String)] = [
        ("de", "German"), ("tr", "Turkish"), ("en", "English"), ("ru", "Russian"), ("fr", "French"),
        ("es", "Spanish"), ("it", "Italian"), ("nl", "Dutch"), ("pt", "Portuguese"), ("pl", "Polish"),
        ("uk", "Ukrainian"), ("ar", "Arabic"), ("ja", "Japanese"), ("ko", "Korean"), ("zh", "Chinese"),
    ]

    /// Translation runs on the phone's own subtitle overlay (not while the picture is on AirPlay).
    var canTranslate: Bool {
        if #available(iOS 18.0, *) { return !usingCopySubtitles }
        return false
    }

    /// The subtitle to translate: the one on screen, else the first embedded / external text track.
    private func translationSource() -> (url: URL, stream: Int32?, language: String?, key: String)? {
        let infos = subtitleInfos
        let selected = coordinator.subtitleModel.selectedSubtitleInfo
        let candidate = (selected is CueSubtitle ? nil : selected)
            ?? infos.first { $0 is MediaPlayerTrack } ?? infos.first { $0 is URLSubtitleInfo }
        if let track = candidate as? MediaPlayerTrack {
            let language = track.languageCode.flatMap { $0.isEmpty ? nil : SubtitleMemory.normalize($0) }
            return (item.url, Int32(track.trackID), language, "track\(track.trackID)")
        }
        if let file = candidate as? URLSubtitleInfo {
            return (file.downloadURL, nil, SubtitleMemory.guessLanguage(file.name), file.downloadURL.lastPathComponent)
        }
        return nil
    }

    func translateSubtitles(to target: String) {
        guard translationJob == nil, translationProgress == nil else { return }
        guard let source = translationSource() else {
            showToast("There is no text subtitle to translate.")
            return
        }
        let name = Self.translationLanguages.first { $0.code == target }?.name ?? target
        if source.language == target {
            showToast("These subtitles are already in \(name).")
            return
        }
        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Translations", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let safe = (item.id + "-" + source.key).replacingOccurrences(of: "/", with: "__")
        let cacheURL = folder.appendingPathComponent("\(safe).\(target).json")
        // Translated before: instant.
        if let data = try? Data(contentsOf: cacheURL), let cues = try? JSONDecoder().decode([SubtitleCue].self, from: data) {
            showTranslated(cues, target: target)
            return
        }
        translationProgress = 0
        showToast("Reading the subtitles…")
        let url = source.url, stream = source.stream
        Task.detached(priority: .userInitiated) { [weak self] in
            let result = Result { () throws -> [SubtitleCue] in
                // A video's subtitles may already be read (AirPlay prepares them).
                if let stream, let cached = SubtitleCache.shared.tracks(for: url)?[stream], !cached.isEmpty { return cached }
                return try SubtitleExtractor.extract(from: url, stream: stream)
            }
            await MainActor.run {
                guard let self else { return }
                switch result {
                case let .success(cues) where !cues.isEmpty:
                    self.showToast("Translating subtitles to \(name)…")
                    self.translationJob = TranslationJob(source: source.language, target: target, cues: cues, cacheURL: cacheURL)
                case .success:
                    self.translationProgress = nil
                    self.showToast("These subtitles have no text to translate.")
                case let .failure(error):
                    self.translationProgress = nil
                    self.showToast(error.localizedDescription)
                }
            }
        }
    }

    #if canImport(Translation)
    @available(iOS 18.0, *)
    func runTranslation(_ session: TranslationSession) async {
        guard let job = translationJob else { return }
        defer {
            translationJob = nil
            translationProgress = nil
        }
        do {
            try await session.prepareTranslation() // downloads the language once (iOS asks)
            var translated = job.cues
            let batch = 150
            for startIndex in stride(from: 0, to: job.cues.count, by: batch) {
                let range = startIndex ..< min(startIndex + batch, job.cues.count)
                let requests = range.map { TranslationSession.Request(sourceText: job.cues[$0].text, clientIdentifier: String($0)) }
                for response in try await session.translations(from: requests) {
                    if let id = response.clientIdentifier.flatMap(Int.init), id < translated.count {
                        translated[id].text = response.targetText
                    }
                }
                translationProgress = Double(range.upperBound) / Double(job.cues.count)
            }
            if let data = try? JSONEncoder().encode(translated) { try? data.write(to: job.cacheURL, options: .atomic) }
            showTranslated(translated, target: job.target)
        } catch {
            showToast("Translation failed: \(error.localizedDescription)")
        }
    }
    #endif

    /// The last translation, put back after an engine switch (AirPlay on / off empties the list).
    private var lastTranslation: (cues: [SubtitleCue], target: String)?

    private func showTranslated(_ cues: [SubtitleCue], target: String, quiet: Bool = false) {
        lastTranslation = (cues, target)
        let name = Self.translationLanguages.first { $0.code == target }?.name ?? target
        let info = CueSubtitle(id: "translated-\(target)", name: "\(name) (Translated)", cues: cues)
        coordinator.subtitleModel.addSubtitle(info: info)
        let live = coordinator.subtitleModel.subtitleInfos.last { $0.subtitleID == info.subtitleID } ?? info
        coordinator.subtitleModel.selectedSubtitleInfo = live
        subtitleRestore = (id: live.subtitleID, memory: SubtitleMemory.make(live))
        trackRevision += 1
        if !quiet { showToast("\(name) subtitles ready") }
    }

    // MARK: Subtitles across engine switches / AirPlay copy

    /// The subtitle that was on before the engine changed, put back once the new engine lists its tracks.
    private var subtitleRestore: (id: String?, memory: SubtitleMemory)?
    @Published private(set) var copySubtitles: [CopySubtitle] = []
    private var copySubtitleGroup: AVMediaSelectionGroup?
    private var usingCopySubtitles: Bool { playbackURL != nil && player is KSAVPlayer && !copySubtitles.isEmpty }

    /// The picture (and its subtitles) is on an AirPlay screen; the phone only has the controls.
    var showsAirPlayScreen: Bool { airPlayActive && player is KSAVPlayer && !airPlaySoundOnly }

    /// The Mac receiving our AirPlay, when Fuad Mac Remote runs on it: then the volume buttons,
    /// the volume slider and the swipes control the Mac's volume and brightness.
    var remoteMac: String? {
        airPlayActive ? MacRemote.shared.mac(named: airPlayDeviceName) : nil
    }

    var airPlayDeviceName: String {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        let local: [AVAudioSession.Port] = [.builtInSpeaker, .builtInReceiver, .headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE]
        let port = outputs.first { $0.portType == .airPlay } ?? outputs.first { !local.contains($0.portType) }
        return port?.portName ?? "AirPlay"
    }

    static func displayName(_ info: any SubtitleInfo) -> String {
        if let copy = info as? CopySubtitle { return copy.name }
        if let translated = info as? CueSubtitle { return translated.name }
        if let track = info as? MediaPlayerTrack {
            var parts: [String] = []
            let language = languageName(track.languageCode)
            if let language { parts.append(language) }
            let title = track.name.trimmingCharacters(in: .whitespaces)
            if isInformative(title, language: language) { parts.append(title) }
            return parts.isEmpty ? "Track \(track.trackID)" : parts.joined(separator: " – ")
        }
        // External file: "Movie.tr.srt" → "Türkçe (file)"
        if let code = SubtitleMemory.guessLanguage(info.name), let lang = languageName(code) {
            return "\(lang) · \(info.name)"
        }
        return info.name
    }

    /// Infuse-style audio track label: "English – Dolby Digital 5.1".
    static func trackName(_ track: MediaPlayerTrack) -> String {
        var parts: [String] = []
        let language = languageName(track.languageCode)
        if let language { parts.append(language) }
        let desc = track.description.lowercased()
        let tokens = desc.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
        let codecs: [(String, String)] = [
            ("eac3", "Dolby Digital Plus"), ("ac3", "Dolby Digital"), ("truehd", "Dolby TrueHD"), ("dts", "DTS"),
            ("aac", "AAC"), ("flac", "FLAC"), ("opus", "Opus"), ("vorbis", "Vorbis"), ("mp3", "MP3"),
            ("mp2", "MP2"), ("alac", "ALAC"), ("pcm", "PCM"),
        ]
        var label = ""
        if let first = tokens.first, let codec = codecs.first(where: { first.hasPrefix($0.0) }) {
            label = codec.1
            if codec.0 == "dts", desc.contains("dts-hd ma") || desc.contains("dts-hd") { label = "DTS-HD" }
        }
        let channelMap: [(String, String)] = [("7.1", "7.1"), ("6.1", "6.1"), ("5.1", "5.1"), ("5.0", "5.0"), ("quad", "4.0"),
                                              ("2.1", "2.1"), ("stereo", "Stereo"), ("mono", "Mono")]
        if let ch = channelMap.first(where: { desc.contains($0.0) }) {
            label += label.isEmpty ? ch.1 : " \(ch.1)"
        }
        if !label.isEmpty { parts.append(label) }
        let title = track.name.trimmingCharacters(in: .whitespaces)
        if isInformative(title, language: language), !parts.contains(title) { parts.append(title) }
        return parts.isEmpty ? "Track \(track.trackID)" : parts.joined(separator: " – ")
    }

    private static func languageName(_ code: String?) -> String? {
        guard let code, !code.isEmpty, code != "und" else { return nil }
        let two = SubtitleMemory.normalize(code)
        return Locale.current.localizedString(forLanguageCode: two) ?? Locale.current.localizedString(forLanguageCode: code)
    }

    /// Hides titles that only repeat the language ("rus", "English").
    private static func isInformative(_ title: String, language: String?) -> Bool {
        guard !title.isEmpty else { return false }
        let t = title.lowercased()
        if t.count <= 3 { return false }
        if let language, t == language.lowercased() { return false }
        if let english = Locale(identifier: "en").localizedString(forLanguageCode: SubtitleMemory.normalize(t)), english.lowercased() == t { return false }
        return true
    }

    private func selectPreferredSubtitle() {
        let infos = subtitleInfos
        trackRevision += 1
        guard coordinator.subtitleModel.selectedSubtitleInfo == nil else { return }
        // 0) The engine just changed (AirPlay on / off): put back what was on before.
        if let restore = subtitleRestore, !(player is KSAVPlayer) {
            subtitleRestore = nil
            if restore.memory.off { return }
            if restore.id?.hasPrefix("translated-") == true, let last = lastTranslation {
                showTranslated(last.cues, target: last.target, quiet: true)
                return
            }
            if let match = infos.first(where: { restore.id != nil && $0.subtitleID == restore.id }) ?? restore.memory.bestMatch(in: infos) {
                selectSubtitle(id: match.subtitleID, remember: false)
                return
            }
        }
        // 1) Same kind of subtitle the user chose last time (language / external file / off).
        if let memory = SubtitleMemory.load() {
            if memory.off { return }
            if let match = memory.bestMatch(in: infos) {
                selectSubtitle(id: match.subtitleID, remember: false)
                return
            }
        }
        let lang = settings.subtitleLanguage
        func language(_ info: any SubtitleInfo) -> String? { (info as? MediaPlayerTrack)?.languageCode }
        var pick: (any SubtitleInfo)?
        switch settings.subtitleMode {
        case .off:
            pick = nil
        case .forcedOnly:
            pick = infos.first { $0.name.localizedCaseInsensitiveContains("forced") }
        case .on:
            // External file next to the video wins: the user put it there on purpose.
            pick = infos.first { !($0 is MediaPlayerTrack) }
            if pick == nil {
                var wanted: [String] = []
                if !lang.isEmpty { wanted.append(lang) }
                wanted += Locale.preferredLanguages.map { SubtitleMemory.normalize(String($0.prefix(2))) }
                wanted.append("en")
                for code in wanted {
                    if let m = infos.first(where: { Self.matches(language($0), $0.name, code) && !$0.name.localizedCaseInsensitiveContains("forced") }) {
                        pick = m
                        break
                    }
                }
            }
        }
        if let pick { selectSubtitle(id: pick.subtitleID, remember: false) }
    }

    func addSubtitleFiles(_ urls: [URL]) {
        guard let library else { return }
        var copied: [URL] = []
        let folder = item.url.deletingLastPathComponent()
        for src in urls {
            let scoped = src.startAccessingSecurityScopedResource()
            defer { if scoped { src.stopAccessingSecurityScopedResource() } }
            let target = Library.uniqueURL(for: src.lastPathComponent, in: folder)
            if (try? FileManager.default.copyItem(at: src, to: target)) != nil { copied.append(target) }
        }
        guard !copied.isEmpty else { return }
        externalSubtitleURLs.append(contentsOf: copied)
        let source = URLSubtitleDataSouce(urls: copied.map(SubtitleFiles.utf8Version))
        coordinator.subtitleModel.addSubtitle(dataSouce: source)
        if let first = source.infos.first { selectSubtitle(id: first.subtitleID) }
        library.reload()
    }

    static func matches(_ code: String?, _ name: String, _ lang: String) -> Bool {
        let lang = lang.lowercased()
        if let code = code?.lowercased(), !code.isEmpty {
            if code == lang || code.hasPrefix(lang) { return true }
            // ISO 639-2 codes used by MKV ("tur", "eng", "aze", "ger"/"deu", "rus", …)
            let three: [String: [String]] = [
                "tr": ["tur"], "en": ["eng"], "az": ["aze"], "de": ["ger", "deu"], "ru": ["rus"], "fr": ["fre", "fra"],
                "es": ["spa"], "it": ["ita"], "ar": ["ara"], "ja": ["jpn"], "ko": ["kor"], "pt": ["por"], "nl": ["dut", "nld"],
            ]
            if three[lang]?.contains(code) == true { return true }
        }
        let n = name.lowercased()
        let name = Locale(identifier: "en").localizedString(forLanguageCode: lang)?.lowercased() ?? lang
        return n.contains(".\(lang).") || n.hasSuffix(".\(lang)") || n.contains("[\(lang)]") || n.contains(name)
    }

    // MARK: - Chapters, skip intro / credits

    var currentChapterIndex: Int? {
        chapters.lastIndex { $0.start <= currentTime + 0.5 }
    }

    private func updateSkipSegment() {
        var segment: SkipSegment?
        for chapter in chapters where now >= chapter.start && now < chapter.end - 1 {
            let t = chapter.title.lowercased()
            let introWords = ["intro", "opening", "op", "giriş", "jenerik", "recap", "previously"]
            let creditWords = ["credits", "ending", "outro", "ed", "end credits", "kapanış"]
            if settings.skipIntros != .off, introWords.contains(where: { t == $0 || t.contains($0) && $0.count > 2 }) {
                segment = SkipSegment(kind: .intro, start: chapter.start, end: chapter.end)
            } else if settings.skipCredits != .off, creditWords.contains(where: { t == $0 || t.contains($0) && $0.count > 2 }) {
                segment = SkipSegment(kind: .credits, start: chapter.start, end: chapter.end)
            }
        }
        if segment == nil {
            for m in onlineMarkers where now >= m.start && now < m.end - 1 {
                switch m.kind {
                case .intro where settings.skipIntros != .off: segment = SkipSegment(kind: .intro, start: m.start, end: m.end)
                case .recap where settings.skipIntros != .off: segment = SkipSegment(kind: .recap, start: m.start, end: m.end)
                case .credits where settings.skipCredits != .off: segment = SkipSegment(kind: .credits, start: m.start, end: m.end)
                default: break
                }
            }
        }
        if let segment, skippedSegments.contains(segment.key) { return clearSegment() }
        if segment != skipSegment {
            skipSegment = segment
            if let segment {
                let mode = segment.kind == .credits ? settings.skipCredits : settings.skipIntros
                switch mode {
                case .autoInstant: autoSkipDeadline = Date()
                case .autoDelay: autoSkipDeadline = Date().addingTimeInterval(5)
                default: autoSkipDeadline = nil
                }
            }
        }
        if let deadline = autoSkipDeadline, Date() >= deadline, skipSegment != nil {
            performSkip()
        }
    }

    /// Asked once per episode when it is ready (duration known); two small requests, then saved for 30 days.
    private func loadOnlineMarkers() {
        // Engine switches (AirPlay) report "ready" again for the same file.
        guard markersItemID != item.id else { return }
        markerTask?.cancel()
        onlineMarkers = []
        markerSource = "—"
        guard settings.skipIntros != .off || settings.skipCredits != .off, duration > 120 else { return }
        let item = self.item
        let media = item.media
        let ids = MetadataStore.shared.metadata(for: item)?.skipIDs ?? SkipMarkers.IDs()
        let queries = media.episode != nil ? MetadataStore.showQueries(for: item) : []
        let d = duration
        markersItemID = item.id
        markerSource = "looking…"
        markerTask = Task.detached(priority: .utility) { [weak self] in
            let result = await SkipMarkers.markers(key: item.id, ids: ids, season: media.season, episode: media.episode, duration: d) {
                queries.isEmpty ? nil : await MetadataStore.externalIDs(queries: queries)
            }
            await MainActor.run {
                guard let self, self.item.id == item.id, !Task.isCancelled else { return }
                self.onlineMarkers = result.markers
                self.markerSource = result.source
            }
        }
    }

    var autoSkip: Bool { settings.autoSkip }

    func toggleAutoSkip() {
        settings.autoSkip.toggle()
        objectWillChange.send()
        showToast(settings.autoSkip ? "Auto skip intro & credits: On" : "Auto skip: Off (button only)")
    }

    private func clearSegment() {
        if skipSegment != nil { skipSegment = nil }
        autoSkipDeadline = nil
    }

    var autoSkipRemaining: Int? {
        guard let deadline = autoSkipDeadline else { return nil }
        return max(0, Int(ceil(deadline.timeIntervalSinceNow)))
    }

    func performSkip() {
        guard let segment = skipSegment else { return }
        skippedSegments.insert(segment.key)
        autoSkipDeadline = nil
        skipSegment = nil
        if segment.kind == .credits, segment.end >= duration - 2, let next = nextItem, settings.continuousPlayback {
            play(next)
        } else {
            seek(to: segment.end)
        }
    }

    // MARK: - Up next

    var nextItem: VideoItem? {
        guard let i = playlist.firstIndex(of: item), i + 1 < playlist.count else { return nil }
        return playlist[i + 1]
    }

    var previousItem: VideoItem? {
        guard let i = playlist.firstIndex(of: item), i > 0 else { return nil }
        return playlist[i - 1]
    }

    private func updateUpNext() {
        guard settings.continuousPlayback, nextItem != nil, duration > 60, !upNextCancelled else {
            if upNextCountdown != nil { upNextCountdown = nil }
            return
        }
        let remaining = duration - now
        let creditsStart = skipSegment?.kind == .credits ? skipSegment?.start : nil
        if remaining <= 20 || creditsStart != nil && remaining <= 120 {
            let value = max(0, Int(remaining.rounded(.down)))
            if upNextCountdown != value { upNextCountdown = min(value, 20) }
        } else if upNextCountdown != nil {
            upNextCountdown = nil
        }
    }

    func cancelUpNext() {
        upNextCancelled = true
        upNextCountdown = nil
    }

    func play(_ next: VideoItem) {
        saveProgress()
        guard let library else { return }
        cancelAirPlayCopy()
        playbackURL = nil
        item = next
        usingHLS = false
        KSOptions.firstPlayerType = KSMEPlayer.self
        if airPlayActive {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 600_000_000)
                self?.startAirPlay()
            }
        }
        externalSubtitleURLs = library.externalSubtitles(for: next)
        options = Self.makeOptions(startTime: settings.resumePlayback ? library.startTime(for: next) : 0, speed: speed)
        applyAudioFilters()
        options.videoDelay = -Double(audioDelayMs) / 1000
        currentTime = 0
        now = 0
        abStart = nil
        abEnd = nil
        duration = 0
        isReady = false
        chapters = []
        thumbnails = []
        skipSegment = nil
        skippedSegments = []
        upNextCountdown = nil
        upNextCancelled = false
        panel = nil
        thumbnailTask?.cancel()
        thumbnailTask = nil
        showControls()
    }

    // MARK: - Live previews

    /// Live previews are generated lazily: 20 s after playback starts (so opening a video stays fast),
    /// immediately on the first scrub, and never in Low Power Mode unless the user scrubs.
    private func startThumbnails(force: Bool = false) {
        guard settings.livePreviews, thumbnails.isEmpty, thumbnailTask == nil else { return }
        if !force, ProcessInfo.processInfo.isLowPowerModeEnabled { return }
        let url = item.url
        thumbnailTask = Task.detached(priority: .background) { [weak self] in
            if !force { try? await Task.sleep(nanoseconds: 20_000_000_000) }
            guard !Task.isCancelled else { return }
            let controller = ThumbnailController(thumbnailCount: 50)
            let result = (try? await controller.generateThumbnail(for: url, thumbWidth: 176)) ?? []
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if self?.item.url == url { self?.thumbnails = result }
            }
        }
    }

    func beginScrubbing() {
        if thumbnails.isEmpty, thumbnailTask == nil { startThumbnails(force: true) }
    }

    func thumbnail(at time: Double) -> UIImage? {
        guard !thumbnails.isEmpty else { return nil }
        var best = thumbnails[0]
        for t in thumbnails where abs(t.time - time) < abs(best.time - time) { best = t }
        return best.image
    }

    // MARK: - Lock screen / Control Center

    func updateNowPlaying(full: Bool) {
        guard let player else { return }
        let center = MPNowPlayingInfoCenter.default()
        var info = center.nowPlayingInfo ?? [:]
        if full {
            info[MPMediaItemPropertyTitle] = item.displayDetail.map { "\(item.displayTitle) · \($0)" } ?? item.displayTitle
            info[MPMediaItemPropertyAlbumTitle] = item.folder.isEmpty ? "Fuad Player" : (item.folder as NSString).lastPathComponent
            info[MPNowPlayingInfoPropertyMediaType] = MPNowPlayingInfoMediaType.video.rawValue
            if let image = ThumbnailCache.shared.image(for: item) {
                info[MPMediaItemPropertyArtwork] = Self.artwork(image)
            }
            registerRemoteCommands()
        }
        info[MPMediaItemPropertyPlaybackDuration] = player.duration
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = now
        info[MPNowPlayingInfoPropertyPlaybackRate] = isPlaying ? speed : 0
        center.nowPlayingInfo = info
        nowPlayingTime = now
        nowPlayingDate = Date()
    }

    /// Built outside the main actor: iOS calls the artwork handler on a background thread.
    nonisolated private static func artwork(_ image: UIImage) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: image.size) { _ in image }
    }

    private func registerRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()
        center.skipForwardCommand.preferredIntervals = [NSNumber(value: settings.forwardSkip)]
        center.skipBackwardCommand.preferredIntervals = [NSNumber(value: settings.backwardSkip)]
        center.nextTrackCommand.removeTarget(nil)
        center.previousTrackCommand.removeTarget(nil)
        center.nextTrackCommand.isEnabled = nextItem != nil
        center.previousTrackCommand.isEnabled = previousItem != nil
        // iOS shows ±10 s instead of previous / next whenever skipping is on, on the Lock Screen and
        // in Control Center alike (it can't differ). Episode buttons when the setting says so.
        let episodes = settings.lockScreenEpisodes && (nextItem != nil || previousItem != nil)
        center.skipForwardCommand.isEnabled = !episodes
        center.skipBackwardCommand.isEnabled = !episodes
        center.nextTrackCommand.addTarget { [weak self] _ in
            guard let self, let next = self.nextItem else { return .noSuchContent }
            self.play(next)
            return .success
        }
        center.previousTrackCommand.addTarget { [weak self] _ in
            guard let self, let previous = self.previousItem else { return .noSuchContent }
            self.play(previous)
            return .success
        }
    }

    // MARK: - Playback info (stats overlay)

    var statsLines: [(String, String)] {
        guard let player else { return [] }
        var rows: [(String, String)] = []
        rows.append(("Engine", player is KSAVPlayer ? "AVPlayer" : "FFmpeg · \(options.hardwareDecode ? "hardware decode" : "software")"))
        let videoTracks = player.tracks(mediaType: .video)
        let saved = library?.mediaInfo[item.id]
        if let video = videoTracks.first(where: { $0.isEnabled }) ?? videoTracks.first {
            rows.append(("Video", video.description))
        } else if let saved, !saved.video.isEmpty {
            rows.append(("Video", saved.video))
        }
        if naturalSize != .zero { rows.append(("Size", "\(Int(naturalSize.width))×\(Int(naturalSize.height))")) }
        if let audio = currentAudioTrack ?? player.tracks(mediaType: .audio).first {
            rows.append(("Audio", audio.description))
        } else if let saved, !saved.audio.isEmpty {
            rows.append(("Audio", saved.audio))
        }
        if let info = player.dynamicInfo {
            rows.append(("Display", String(format: "%.1f fps", info.displayFPS)))
            if info.videoBitrate > 0 { rows.append(("Video bitrate", "\(info.videoBitrate / 1000) kbps")) }
            if info.audioBitrate > 0 { rows.append(("Audio bitrate", "\(info.audioBitrate / 1000) kbps")) }
            rows.append(("A/V sync", String(format: "%+.0f ms", info.audioVideoSyncDiff * 1000)))
            rows.append(("Dropped", "\(info.droppedVideoFrameCount) frames"))
        }
        rows.append(("Speed", String(format: "%gx", Double(coordinator.playbackRate))))
        rows.append(("Skip markers", chapters.isEmpty ? markerSource : markerSource + " · chapters first"))
        let bundle = Bundle.main
        let version = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
        let build = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"
        rows.append(("App", "\(version) (\(build))"))
        rows.append(("Show info", MetadataStore.shared.status(for: item)))
        if airPlayActive {
            let mode: String
            if usingHLS {
                mode = "HLS stream" + (hlsSession.map { $0.passAudio ? " · Dolby sound" : $0.copyAudio ? " · AAC sound" : " · AAC (converted)" } ?? "")
                if let hlsSession { rows.append(("TV asked", hlsSession.requestSummary)) }
            } else if playbackURL?.scheme == "http" {
                mode = canAirPlayVideo ? "file over Wi-Fi" : (Self.plainAirPlayItems.contains(item.id) ? "MP4 copy (no subtitles)" : "MP4 copy")
            } else if playbackURL != nil { mode = "MP4 copy (file)" } else { mode = airPlaySoundOnly ? "sound only" : "preparing…" }
            rows.append(("AirPlay", mode + " · \(airPlayDeviceName)"))
        }
        if airPlayActive { rows.append(("TV DLNA", tvReport ?? "asking…")) }
        if let cast { rows.append(("TV picture", cast.tv.name + " · " + cast.summary)) }
        if !castLog.isEmpty { rows.append(("Phone sound", castLog)) }
        if let airPlayError { rows.append(("AirPlay error", airPlayError)) }
        return rows
    }

    // MARK: - AirPlay

    /// KSPlayer sets the "long-form video" route policy, which lets iOS switch to the last AirPlay TV
    /// on its own. Reset it so AirPlay only starts when the user picks a device.
    static func disableAutoAirPlay() {
        guard !KSOptions.keepsAudioSession else { return }
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, policy: .default)
    }

    /// iOS throws away the video layer's picture while the app is in the background, and a paused
    /// player never sends a new frame, so the screen came back black. Put the last decoded frame back
    /// directly on the layer: no seek, no overlay, nothing visibly changes.
    func redrawPausedFrame() {
        guard !isPlaying, isReady,
              let me = player as? KSMEPlayer,
              let view = me.videoOutput as? MetalPlayView,
              let buffer = view.pixelBuffer?.cvPixelBuffer
        else { return }
        let layer = view.displayLayer
        if layer.status == .failed || layer.requiresFlushToResumeDecoding { layer.flush() }
        var format: CMVideoFormatDescription?
        CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescriptionOut: &format)
        guard let format else { return }
        var timing = CMSampleTimingInfo(duration: .invalid, presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: buffer, formatDescription: format,
                                                 sampleTiming: &timing, sampleBufferOut: &sample)
        guard let sample else { return }
        if let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: true) as? [NSMutableDictionary],
           let first = attachments.first {
            first[kCMSampleAttachmentKey_DisplayImmediately] = true
        }
        layer.enqueue(sample)
    }

    /// Called on audio route changes and when a video becomes ready.
    func checkAirPlayRoute() {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        let airPlay = outputs.contains { $0.portType == .airPlay }
        if airPlay, cast != nil || castConnecting {
            // The TV was chosen in the AirPlay list: the sound goes there, plain AirPlay takes over.
            endCast()
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                self?.checkAirPlayRoute()
            }
            return
        }
        // Screen Mirroring also routes the sound over AirPlay, but there the picture is already on the TV.
        wirelessRouteChanged(airPlay && !ExternalDisplay.shared.isConnected)
        // "Sound on iPhone" was asked for, and the phone / AirPods were chosen in the list.
        if !airPlay, let pending = castPending {
            castPending = nil
            beginCast(ip: pending.ip, playing: pending.playing)
        }
    }

    // MARK: - Screen Mirroring (external display)

    /// The FFmpeg engine draws into layers inside its view; during mirroring those layers are moved
    /// to the TV window and put back afterwards (the SwiftUI-owned view itself never moves).
    private var movedViews: [UIView] = []
    private weak var movedHost: UIView?

    /// Moves the picture to the TV while mirroring, and back to the phone afterwards.
    func updateExternalDisplay() {
        let display = ExternalDisplay.shared
        guard let host = coordinator.playerLayer?.player.view else { return }
        if movedHost != nil, movedHost !== host {
            // Engine changed: the old layers belong to a view that's gone.
            movedViews.forEach { $0.removeFromSuperview() }
            movedViews = []
            movedHost = nil
        }
        // AVPlayer (MP4 / AirPlay copy) sends the picture to the TV by itself.
        if display.isConnected, let root = display.root, !(player is KSAVPlayer) {
            if airPlayActive { wirelessRouteChanged(false) } // mirroring replaces the AirPlay copy
            if movedViews.isEmpty {
                movedViews = host.subviews
                movedHost = host
                for view in movedViews.reversed() {
                    view.removeFromSuperview()
                    view.translatesAutoresizingMaskIntoConstraints = true
                    view.frame = root.bounds
                    view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                    root.insertSubview(view, at: 0)
                }
            }
            display.setOverlay(AnyView(ExternalSubtitles(subtitles: coordinator.subtitleModel)))
            display.bringOverlayToFront()
            display.show(true)
            if !onExternalDisplay {
                onExternalDisplay = true
                showToast("Playing on the TV")
            }
        } else {
            restoreVideoViews()
            display.setOverlay(nil)
            display.show(false)
            onExternalDisplay = false
        }
    }

    private func restoreVideoViews() {
        guard let host = movedHost else {
            movedViews = []
            return
        }
        for view in movedViews {
            view.removeFromSuperview()
            host.addSubview(view) // MetalPlayView pins its subviews with constraints again
        }
        movedViews = []
        movedHost = nil
    }

    private func releaseExternalDisplay() {
        restoreVideoViews()
        ExternalDisplay.shared.setOverlay(nil)
        ExternalDisplay.shared.show(false)
        onExternalDisplay = false
    }

    // MARK: - Picture on the TV, sound on the phone (TVCast)

    private var cast: TVCast?
    private var castStart: Task<Void, Never>?
    private var readyAt = Date.distantPast
    private var castLog = ""
    private var castPending: (ip: String, playing: Bool)?
    /// The TV shows the picture and the phone plays the sound.
    @Published private(set) var soundOnPhone = false
    @Published private(set) var castConnecting = false

    var castTVName: String { cast?.tv.name ?? "the TV" }
    /// What the TV is doing, nil while everything runs.
    var castStatus: String? {
        if castConnecting { return "Connecting…" }
        guard let status = cast?.status, !status.isEmpty else { return nil }
        switch status {
        case "allow it on the TV": return "If the TV asks, choose Allow"
        case "loading on the TV": return "Loading on the TV…"
        default: return "Matching picture and sound…"
        }
    }

    /// Does this AirPlay TV also play by itself (DLNA)? Asked once per TV, remembered for `castTV`.
    @Published private(set) var tvReport: String?
    private var tvReportIP: String?
    private func askTVAboutDLNA() {
        guard airPlayActive, isReady, now > 0, let ip = AirPlayServer.shared.receiverIP, ip != tvReportIP else { return }
        tvReportIP = ip
        tvReport = nil
        Task.detached(priority: .utility) { [weak self] in
            let tv = DLNARenderer.find(ip: ip)
            await MainActor.run {
                self?.tvReport = tv?.report ?? "DLNA no answer"
                if let tv { AppSettings.shared.castTV = (ip, tv.name) }
            }
        }
    }

    /// The TV offered for "picture there, sound here" while nothing is on a TV.
    var castChoice: String? { airPlayActive || soundOnPhone || castConnecting || onExternalDisplay ? nil : settings.castTV?.name }

    /// Picture on the TV, sound on the phone. iOS doesn't let an app leave AirPlay (the sound stays on the
    /// TV whatever the audio session says), so with AirPlay on the user picks the phone in Apple's list,
    /// which opens by itself; the rest starts as soon as the sound is here.
    func putSoundOnPhone() {
        guard cast == nil, !castConnecting else { return }
        castLog = ""
        guard airPlayActive else {
            guard let ip = settings.castTV?.ip else { return }
            beginCast(ip: ip, playing: coordinator.state.isPlaying)
            return
        }
        guard let ip = AirPlayServer.shared.receiverIP ?? settings.castTV?.ip else {
            showToast("Wait until the picture is on the TV, then try again")
            return
        }
        castPending = (ip, coordinator.state.isPlaying)
        showToast("Choose iPhone or your AirPods in the list")
        openAirPlayList()
    }

    /// Sound (and picture) on the TV with AirPlay: only the user can choose it, in Apple's list.
    func putSoundOnTV() {
        guard cast != nil else { return }
        showToast("Choose the TV in the list")
        openAirPlayList()
    }

    /// Everything back on the phone.
    func stopCast() { endCast() }

    private func openAirPlayList() {
        showControls(autoHide: false)
        // The menu has to be gone first.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            if !AirPlayButton.open() { self?.showToast("Tap the AirPlay button and choose there") }
        }
    }

    /// The list closed: if AirPlay simply goes on, the wish is forgotten.
    func airPlayListClosed() {
        scheduleHide()
        guard castPending != nil else { return }
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            guard let self, self.castPending != nil, self.airPlayActive else { return }
            self.castPending = nil
        }
    }

    private func beginCast(ip: String, playing: Bool) {
        castConnecting = true
        castStart?.cancel()
        castStart = Task { @MainActor [weak self] in
            let tv = await Task.detached(priority: .userInitiated) { DLNARenderer.find(ip: ip) }.value
            guard let self, !Task.isCancelled else { return }
            guard let tv else {
                self.castConnecting = false
                self.castLog = "no DLNA answer from \(ip)"
                self.showToast("The TV wasn't found. Turn it on, or start AirPlay once")
                return
            }
            self.settings.castTV = (ip, tv.name)
            // After AirPlay the phone's own player opens first, at the same position.
            let end = Date().addingTimeInterval(12)
            @MainActor func ready() -> Bool { self.isReady && self.resumeAt == nil && self.player is KSMEPlayer }
            while !ready(), Date() < end, !Task.isCancelled { try? await Task.sleep(nanoseconds: 100_000_000) }
            guard !Task.isCancelled else { return }
            guard ready() else {
                self.castConnecting = false
                self.castLog = "the phone's player didn't start"
                return
            }
            if self.speed != 1 { self.speed = 1 }
            if playing, !self.coordinator.state.isPlaying { self.coordinator.playerLayer?.play() }
            // KSPlayer would allow iOS to move the sound to the last AirPlay TV by itself (long-form policy).
            Self.disableAutoAirPlay()
            KSOptions.keepsAudioSession = true
            let cast = TVCast(tv: tv, phone: self.castPhone()) { [weak self] reason in self?.castEnded(reason) }
            self.cast = cast
            self.soundOnPhone = true
            self.castConnecting = false
            cast.start()
            self.showToast("Picture on \(tv.name), sound here")
        }
    }

    private func castPhone() -> TVCast.Phone {
        TVCast.Phone(
            wanted: { [weak self] in
                // Subtitles are chosen about 1.5 s after a video opens: wait for them.
                guard let self, self.isReady, self.resumeAt == nil, self.player is KSMEPlayer,
                      Date().timeIntervalSince(self.readyAt) > 2 else { return nil }
                let selected = self.coordinator.subtitleModel.selectedSubtitleInfo?.subtitleID ?? ""
                return TVCast.Wanted(video: self.item.url, subtitle: selected.isEmpty ? "" : "\(selected)@\(self.subtitleDelayMs)",
                                     title: self.item.displayTitle, duration: self.duration)
            },
            isReady: { [weak self] in self?.isReady == true },
            isPlaying: { [weak self] in self?.coordinator.state.isPlaying == true },
            time: { [weak self] in
                let t = self?.player?.currentPlaybackTime ?? 0
                return t.isFinite ? t : self?.now ?? 0
            },
            play: { [weak self] in self?.coordinator.playerLayer?.play() },
            pause: { [weak self] in self?.coordinator.playerLayer?.pause() },
            seek: { [weak self] time in await self?.castSeek(to: time) },
            rate: { [weak self] rate in self?.coordinator.playbackRate = rate },
            delay: { [weak self] in Double(self?.settings.phoneSoundDelayMs ?? 0) / 1000 },
            soundOnly: { [weak self] in self?.dropPicture() },
            srt: { [weak self] in await self?.castSubtitle() },
            changed: { [weak self] in
                guard let self else { return }
                self.isBuffering = self.cast?.held == true
                self.objectWillChange.send()
            }
        )
    }

    /// The TV shows the picture: don't read and decode it here too.
    private func dropPicture() {
        guard let me = player as? KSMEPlayer, let smooth = options as? SmoothOptions, !smooth.videoSuspended,
              me.tracks(mediaType: .audio).isEmpty == false,
              var track = me.tracks(mediaType: .video).first(where: { $0.isEnabled }) else { return }
        smooth.videoSuspended = true
        track.isEnabled = false
        accurateSeek(to: me.currentPlaybackTime)
    }

    private func castSeek(to time: Double) async {
        guard let layer = coordinator.playerLayer else { return }
        let options = options
        options.isAccurateSeek = true
        var done = false
        layer.seek(time: time, autoPlay: false) { _ in done = true }
        for _ in 0 ..< 80 where !done { try? await Task.sleep(nanoseconds: 30_000_000) }
        options.isAccurateSeek = false
        now = time
    }

    private func castSubtitle() async -> Data? {
        let delay = Double(subtitleDelayMs) / 1000, video = item.url
        let info = coordinator.subtitleModel.selectedSubtitleInfo
        if let ready = info as? CueSubtitle { return SRT.data(ready.cues, delay: delay) }
        var stream: Int32?
        var file = video
        if let track = info as? MediaPlayerTrack { stream = Int32(track.trackID) } else if let url = info as? URLSubtitleInfo { file = url.downloadURL } else { return nil }
        let source = file, wanted = stream
        let cues = await Task.detached(priority: .userInitiated) { () -> [SubtitleCue] in
            if let wanted { return SubtitleCache.shared.cues(for: source, stream: wanted, timeout: 20) ?? [] }
            return (try? SubtitleExtractor.extract(from: source, stream: nil)) ?? []
        }.value
        if cues.isEmpty {
            showToast("This subtitle can't be shown on the TV")
            return nil
        }
        return SRT.data(cues, delay: delay)
    }

    private func castEnded(_ reason: TVCast.End) {
        cast = nil
        soundOnPhone = false
        KSOptions.keepsAudioSession = false
        if case .closing = reason { return }
        isBuffering = false
        resumeVideo()
        switch reason {
        case .closing: break
        case .user: break
        case .stoppedOnTV:
            castLog += " · stopped on the TV"
            showToast("Stopped on the TV: continuing on the iPhone")
        case .lost:
            castLog += " · the TV stopped answering"
            showToast("The TV stopped answering: continuing on the iPhone")
        case let .refused(why):
            castLog += " · TV: \(why)"
            showToast("The TV didn't start the video: \(why)")
        }
    }

    /// The TV stops and gets its sound back; the phone goes on.
    private func endCast(closing: Bool = false) {
        castStart?.cancel()
        castStart = nil
        castPending = nil
        castConnecting = false
        cast?.stop(closing: closing)
    }

    var canAirPlayVideo: Bool { ["mp4", "m4v", "mov"].contains(item.url.pathExtension.lowercased()) }

    private func wirelessRouteChanged(_ active: Bool) {
        guard active != airPlayActive else { return }
        airPlayActive = active
        let usingAVPlayer = player is KSAVPlayer
        if active {
            startAirPlay()
        } else {
            airPlaySoundOnly = false
            usingHLS = false
            cancelAirPlayCopy()
            if usingAVPlayer || playbackURL != nil {
                playbackURL = nil
                switchEngine(to: KSMEPlayer.self)
            }
        }
    }

    private static var airPlayFolder: URL {
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("AirPlay", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Files that can't be streamed as HLS (not H.264, no keyframes, refused): they use the MP4 copy.
    private static var hlsUnsupportedItems = Set<String>()
    private var usingHLS = false
    /// HLS stream folder on the phone's server, its subtitles, and the one baked into the playlist.
    private var hlsBase: URL?
    private var hlsSession: HLSSession?
    private var prepareWork: DispatchWorkItem?
    private var hlsSubtitles: [HLSSession.Subtitle] = []
    private var hlsSubtitle: Int?

    /// Picture and sound to the AirPlay device at once: MP4 / MOV files are served as they are,
    /// everything else as an HLS stream made on demand (like Infuse). The MP4 copy is the fallback.
    private func startAirPlay() {
        let source = item.url
        settings.lastAirPlay = Date()
        if canAirPlayVideo {
            Task { @MainActor [weak self] in
                let served = await AirPlayServer.shared.url(for: source)
                guard let self, self.airPlayActive, self.item.url == source else { return }
                if let served {
                    self.playbackURL = served
                    self.switchEngine(to: KSAVPlayer.self)
                } else if !(self.player is KSAVPlayer) {
                    self.switchEngine(to: KSAVPlayer.self)
                }
                self.showToast("AirPlay: picture and sound on \(self.airPlayDeviceName)")
            }
            return
        }
        guard !Self.hlsUnsupportedItems.contains(item.id) else {
            startAirPlayCopy()
            return
        }
        let id = item.id
        let audio = currentAudioTrack.map { Int32($0.trackID) }
        let subtitleOn = coordinator.subtitleModel.selectedSubtitleInfo != nil
        // Dolby goes to TVs as it is (no converting on the phone); the Mac's AirPlay receiver plays no AC3.
        let dolby = settings.airPlayDolby && !airPlayDeviceName.localizedCaseInsensitiveContains("mac") && remoteMac == nil
        Task.detached(priority: .userInitiated) { [weak self] in
            let session = try? HLSSession.prepared(source: source, preferredAudio: audio, dolby: dolby)
            // Start at once: subtitles are usually ready (prepared while playing / at launch); if not,
            // they are read now while the TV loads the first pieces.
            if subtitleOn, session?.subtitles.isEmpty == false { SubtitleCache.shared.prepare(source, qos: .userInitiated) }
            var url: URL?
            if let session { url = await AirPlayServer.shared.url(for: session) }
            let subtitles = session?.subtitles ?? []
            await MainActor.run {
                guard let self, self.airPlayActive, self.item.url == source else { return }
                guard let url else {
                    Self.hlsUnsupportedItems.insert(id)
                    self.startAirPlayCopy()
                    return
                }
                self.usingHLS = true
                self.hlsSession = session
                self.rememberAirPlaySubtitle()
                let base = url.deletingLastPathComponent()
                self.hlsBase = base
                self.hlsSubtitles = subtitles
                self.hlsSubtitle = self.hlsSubtitleIndex(for: self.airPlaySubtitle)
                self.playbackURL = base.appendingPathComponent(HLSSession.masterName(subtitle: self.hlsSubtitle))
                self.switchEngine(to: KSAVPlayer.self)
                self.showToast("AirPlay: picture and sound on \(self.airPlayDeviceName)")
            }
        }
    }

    /// MKV → MP4 (stream copy) so AVPlayer can send picture and sound to the TV.
    private func startAirPlayCopy() {
        guard remuxTask == nil else { return }
        let source = item.url
        let plain = Self.plainAirPlayItems.contains(item.id)
        // v3 (2.19): AAC audio (AC3 too) + faststart; ".nosubs": without subtitle tracks
        let target = Self.airPlayFolder.appendingPathComponent(item.id.replacingOccurrences(of: "/", with: "__") + (plain ? ".airplay3.nosubs.mp4" : ".airplay3.mp4"))
        // Reuse a finished copy of this file
        if let attrs = try? FileManager.default.attributesOfItem(atPath: target.path),
           (attrs[.size] as? Int64 ?? 0) > 1_000_000,
           UserDefaults.standard.string(forKey: "airplay.done") == target.lastPathComponent {
            useAirPlayCopy(target)
            return
        }
        // Need roughly the file size in free space
        let free = (try? URL(fileURLWithPath: NSHomeDirectory()).resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage) ?? 0
        if free > 0, free < item.size + 300_000_000 {
            showToast("Not enough free space to prepare AirPlay (needs \(item.size.fileSizeText)).")
            return
        }
        // Clean up older copies
        for file in (try? FileManager.default.contentsOfDirectory(at: Self.airPlayFolder, includingPropertiesForKeys: nil)) ?? [] where file != target {
            try? FileManager.default.removeItem(at: file)
        }
        let audioStream = currentAudioTrack.map { Int32($0.trackID) }
        MainActorFlag.cancelled = false
        airPlayProgress = 0
        remuxTask = Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try Remuxer.remux(input: source, output: target, preferredAudio: audioStream, includeSubtitles: !plain, progress: { p in
                    Task { @MainActor in self?.airPlayProgress = p }
                }, isCancelled: {
                    // Read on the remux thread; the flag is only set from the main actor.
                    MainActorFlag.cancelled
                })
                await MainActor.run {
                    guard let self else { return }
                    self.remuxTask = nil
                    self.airPlayProgress = nil
                    UserDefaults.standard.set(target.lastPathComponent, forKey: "airplay.done")
                    if self.airPlayActive, self.item.url == source { self.useAirPlayCopy(target) }
                }
            } catch {
                await MainActor.run {
                    guard let self else { return }
                    self.remuxTask = nil
                    self.airPlayProgress = nil
                    if !MainActorFlag.cancelled {
                        self.showToast("AirPlay: \(error.localizedDescription) Sound only.")
                        self.airPlaySoundOnly = self.airPlayActive
                    }
                }
            }
        }
    }

    func sendPictureToAirPlay() {
        airPlaySoundOnly = false
        startAirPlay()
    }

    func cancelAirPlayPicture() {
        cancelAirPlayCopy()
        if airPlayActive, !canAirPlayVideo {
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 600_000_000)
                self?.startAirPlayCopy()
            }
        }
    }

    /// Language of the subtitle shown when the AirPlay copy starts (nil = subtitles off).
    private var airPlaySubtitle: (on: Bool, language: String?) = (false, nil)
    /// The file's own audio track name ("English - Dolby Digital 5.1"), shown while AirPlay plays the
    /// stream / copy whose sound was converted to AAC.
    private var airPlaySourceAudioName: String?

    /// Name of the audio being heard, as in the file (also during AirPlay).
    var audioTitle: String {
        if playbackURL != nil, let name = airPlaySourceAudioName { return name }
        return currentAudioTrack.map(Self.trackName) ?? "Audio"
    }

    /// The AirPlay copy carries the text subtitles as MP4 text tracks; AVPlayer shows the chosen
    /// one on the phone and on the TV. They are listed in the Subtitles menu while the copy plays.
    /// While the video plays on the phone, quietly get AirPlay ready (once per file, low priority):
    /// the stream's index and the subtitles, so the TV starts and shows subtitles at once.
    private func prepareForAirPlay() {
        prepareWork?.cancel()
        guard !canAirPlayVideo, !Self.hlsUnsupportedItems.contains(item.id) else { return }
        let source = item.url
        let audio = currentAudioTrack.map { Int32($0.trackID) }
        guard settings.usesAirPlayLately else { return }
        let dolby = settings.airPlayDolby
        // Efficiency cores, slowly: nobody waits for this (it only makes a later AirPlay start at once).
        let work = DispatchWorkItem {
            DispatchQueue.global(qos: .background).async {
                SubtitleCache.shared.prepare(source, qos: .background)
                _ = try? HLSSession.prepared(source: source, preferredAudio: audio, dolby: dolby)
            }
        }
        prepareWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 8, execute: work)
    }

    private func hlsSubtitleIndex(for choice: (on: Bool, language: String?)) -> Int? {
        guard choice.on, !hlsSubtitles.isEmpty else { return nil }
        if let language = choice.language,
           let i = hlsSubtitles.firstIndex(where: { $0.language.map(SubtitleMemory.normalize) == language }) {
            return i
        }
        return 0
    }

    private func selectCopySubtitle() async {
        guard let av = player as? KSAVPlayer, let item = av.player.currentItem,
              let group = try? await item.asset.loadMediaSelectionGroup(for: .legible) else { return }
        copySubtitleGroup = group
        if usingHLS {
            // The list is the file's subtitles; the stream carries only the chosen one.
            copySubtitles = hlsSubtitles.enumerated().map { i, sub in
                CopySubtitle(index: i, name: sub.name, language: sub.language.map(SubtitleMemory.normalize), translated: false)
            }
            copySubtitles.forEach { $0.isEnabled = $0.index == hlsSubtitle }
            let option = hlsSubtitle == nil ? nil : group.options.first {
                !$0.hasMediaCharacteristic(.containsOnlyForcedSubtitles)
                    && !$0.hasMediaCharacteristic(AVMediaCharacteristic(rawValue: "public.machine-generated"))
            }
            item.select(option, in: group)
            trackRevision += 1
            return
        }
        var counts: [String: Int] = [:]
        // iOS adds a "forced only" twin for every subtitle track ("English 2"): list the real ones.
        let forcedOnly = AVMediaCharacteristic.containsOnlyForcedSubtitles
        copySubtitles = group.options.enumerated().compactMap { index, option -> CopySubtitle? in
            if option.hasMediaCharacteristic(forcedOnly) { return nil }
            let tag = option.extendedLanguageTag ?? option.locale?.identifier
            let language = tag.map { SubtitleMemory.normalize(String($0.prefix(3)).replacingOccurrences(of: "-", with: "")) }
            // iOS 27 adds subtitles translated on the device from the English track ("… Translated").
            let translated = option.hasMediaCharacteristic(AVMediaCharacteristic(rawValue: "public.machine-generated"))
                || option.displayName.localizedCaseInsensitiveContains("translated")
            var name = option.displayName
            if translated {
                name = (language.flatMap { Locale(identifier: "en").localizedString(forLanguageCode: $0) } ?? name) + " (Translated)"
            }
            counts[name, default: 0] += 1
            if counts[name, default: 0] > 1 { name += " \(counts[name, default: 0])" }
            return CopySubtitle(index: index, name: name, language: language, translated: translated)
        }
        // iOS adds translations for languages the file already has (a second "Russian"): leave those out.
        let real = Set(copySubtitles.filter { !$0.translated }.compactMap(\.language))
        copySubtitles = copySubtitles.filter { !$0.translated || !($0.language.map(real.contains) ?? false) }
        var pick: CopySubtitle?
        if airPlaySubtitle.on {
            pick = copySubtitles.first { airPlaySubtitle.language != nil && $0.language == airPlaySubtitle.language } ?? copySubtitles.first
        }
        selectCopySubtitle(pick)
    }

    private func selectCopySubtitle(_ subtitle: CopySubtitle?) {
        if usingHLS, let base = hlsBase {
            // Reload the stream with the new subtitle baked in (the receiver ignores live changes).
            let index = subtitle?.index
            airPlaySubtitle = (subtitle != nil, subtitle?.language)
            copySubtitles.forEach { $0.isEnabled = $0 === subtitle }
            trackRevision += 1
            guard index != hlsSubtitle else { return }
            hlsSubtitle = index
            playbackURL = base.appendingPathComponent(HLSSession.masterName(subtitle: index))
            switchEngine(to: KSAVPlayer.self)
            return
        }
        guard let av = player as? KSAVPlayer, let item = av.player.currentItem, let group = copySubtitleGroup else { return }
        let option = subtitle.flatMap { $0.index < group.options.count ? group.options[$0.index] : nil }
        item.select(option, in: group)
        copySubtitles.forEach { $0.isEnabled = $0 === subtitle }
        airPlaySubtitle = (subtitle != nil, subtitle?.language)
        trackRevision += 1
    }

    /// The subtitle that is on now, to pick the same language on the AirPlay screen.
    private func rememberAirPlaySubtitle() {
        let selected = coordinator.subtitleModel.selectedSubtitleInfo
        let language = (selected as? MediaPlayerTrack)?.languageCode.flatMap { $0.isEmpty ? nil : SubtitleMemory.normalize($0) }
            ?? selected.flatMap { SubtitleMemory.guessLanguage($0.name) }
        airPlaySubtitle = (selected != nil, language)
        if !(player is KSAVPlayer) { airPlaySourceAudioName = currentAudioTrack.map(Self.trackName) }
    }

    private func useAirPlayCopy(_ url: URL) {
        usingHLS = false
        rememberAirPlaySubtitle()
        // Give AVPlayer an http address on the phone's Wi-Fi instead of the file: TVs and projectors
        // (Samsung, LG …) only play what they can fetch themselves, like they do from Infuse.
        Task { @MainActor [weak self] in
            let served = await AirPlayServer.shared.url(for: url)
            guard let self, self.airPlayActive else { return }
            self.playbackURL = served ?? url
            self.switchEngine(to: KSAVPlayer.self)
            self.showToast("AirPlay: picture and sound on \(self.airPlayDeviceName)")
        }
    }

    /// The AirPlay receiver refused the MP4 copy ("Cannot play"; Samsung / LG TVs and projectors).
    /// The first time, make a copy without subtitle tracks and try again from the same position.
    /// Returns true when a retry was started (no error shown then).
    private func retryAirPlayIfRefused(_ error: Error?) -> Bool {
        guard airPlayActive, playbackURL != nil, player is KSAVPlayer else { return false }
        airPlayError = Self.describe(error, item: (player as? KSAVPlayer)?.player.currentItem)
        if usingHLS {
            // The stream didn't work on this receiver: fall back to the MP4 copy (with subtitles first).
            usingHLS = false
            Self.hlsUnsupportedItems.insert(item.id)
            if resumeAt == nil, now > 1 { resumeAt = now }
            resumePlaying = true
            playbackURL = nil
            switchEngine(to: KSMEPlayer.self)
            showToast("\(airPlayDeviceName) refused the stream. Preparing a copy instead…")
            startAirPlayCopy()
            return true
        }
        guard !Self.plainAirPlayItems.contains(item.id) else {
            errorText = "\(airPlayDeviceName) can't play this over AirPlay. Screen Mirroring (Control Center) works with every TV."
            return true
        }
        Self.plainAirPlayItems.insert(item.id)
        // Keep the position: the refused player reports 0, and resumeAt stays set so nothing overwrites `now`.
        if resumeAt == nil, now > 1 { resumeAt = now }
        resumePlaying = true
        playbackURL = nil
        switchEngine(to: KSMEPlayer.self) // sound keeps playing on the TV while the new copy is made
        showToast("\(airPlayDeviceName) refused the video. Trying again without subtitles…")
        startAirPlayCopy()
        return true
    }

    private static func describe(_ error: Error?, item: AVPlayerItem?) -> String {
        var parts: [String] = []
        if let error = error ?? item?.error {
            let ns = error as NSError
            parts.append("\(ns.domain) \(ns.code): \(ns.localizedDescription)")
            if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
                parts.append("← \(underlying.domain) \(underlying.code)")
            }
        }
        if let event = item?.errorLog()?.events.last {
            parts.append("log: \(event.errorDomain) \(event.errorStatusCode) \(event.errorComment ?? "")")
        }
        return parts.isEmpty ? "unknown" : parts.joined(separator: " ")
    }

    private func cancelAirPlayCopy() {
        guard remuxTask != nil else { return }
        MainActorFlag.cancelled = true
        remuxTask = nil
        airPlayProgress = nil
    }

    private func switchEngine(to type: MediaPlayerProtocol.Type) {
        saveProgress()
        if !(player is KSAVPlayer) {
            let selected = coordinator.subtitleModel.selectedSubtitleInfo
            subtitleRestore = (id: selected?.subtitleID, memory: SubtitleMemory.make(selected))
        }
        // The old engine's subtitle tracks are dead objects (they showed nothing and piled up as
        // duplicates); setting the URL again empties the list, the new engine fills it.
        copySubtitles = []
        copySubtitleGroup = nil
        coordinator.subtitleModel.url = item.url
        if resumeAt == nil {
            let t = player?.currentPlaybackTime ?? now
            let position = t.isFinite && t > 0 ? t : now
            resumeAt = position > 1 ? position : nil
            now = position
            resumePlaying = coordinator.state.isPlaying || !isReady
        }
        KSOptions.firstPlayerType = type
        options = Self.makeOptions(startTime: now, speed: speed)
        applyAudioFilters()
        options.videoDelay = -Double(audioDelayMs) / 1000
        isReady = false
        // KSPlayerLayer swaps the engine (and its view) in place when the URL is set again
        // with a different first player type. Recreating the SwiftUI view instead killed playback.
        coordinator.playerLayer?.set(url: currentURL, options: options)
        engineToken += 1
    }

    /// Continue from where the previous engine was (the new one starts at 0 otherwise).
    private func resumeAfterEngineSwitch(_ layer: KSPlayerLayer) {
        guard let target = resumeAt else { return }
        resumeAt = nil
        let position = duration > 1 ? min(target, duration - 0.5) : target
        now = position
        currentTime = position
        let current = layer.player.currentPlaybackTime
        if !current.isFinite || abs(current - position) > 1.5 {
            layer.seek(time: position, autoPlay: resumePlaying) { _ in }
        }
        if !resumePlaying { layer.pause() }
    }

    // MARK: - Lock, sleep timer, loop, A-B repeat, screenshot

    @Published var isLocked = false
    @Published private(set) var sleepDeadline: Date?
    @Published private(set) var sleepAtEnd = false
    @Published var loopMode: LoopMode = .off
    @Published private(set) var abStart: Double?
    @Published private(set) var abEnd: Double?
    @Published var toast: String?

    enum LoopMode: String, CaseIterable, Identifiable {
        case off = "Off", one = "Repeat Video", all = "Repeat All"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .off: return "repeat"
            case .one: return "repeat.1"
            case .all: return "repeat"
            }
        }
    }

    static let sleepChoices = [15, 30, 45, 60, 90]

    var sleepText: String {
        if sleepAtEnd { return "End of Video" }
        guard let deadline = sleepDeadline else { return "Off" }
        let left = max(0, deadline.timeIntervalSinceNow)
        return "\(Int(ceil(left / 60))) min left"
    }

    func setSleep(minutes: Int?) {
        sleepAtEnd = false
        sleepDeadline = minutes.map { Date().addingTimeInterval(Double($0) * 60) }
        showToast(minutes.map { "Sleep timer: \($0) min" } ?? "Sleep timer off")
    }

    func setSleepAtEnd() {
        sleepDeadline = nil
        sleepAtEnd = true
        showToast("Stops at the end of this video")
    }

    private func checkSleepTimer() {
        guard let deadline = sleepDeadline, Date() >= deadline else { return }
        sleepDeadline = nil
        coordinator.playerLayer?.pause()
        saveProgress()
        showControls(autoHide: false)
        showToast("Sleep timer ended")
    }

    /// A-B repeat: first tap sets A, second sets B, third clears.
    func cycleABRepeat() {
        if abStart == nil {
            abStart = now
            showToast("A set at \(now.clockText)")
        } else if abEnd == nil, let a = abStart, now > a + 1 {
            abEnd = now
            showToast("Repeating \(a.clockText) – \(now.clockText)")
            seek(to: a)
        } else {
            abStart = nil
            abEnd = nil
            showToast("A-B repeat off")
        }
    }

    var abText: String {
        if let a = abStart, let b = abEnd { return "\(a.clockText)–\(b.clockText)" }
        if let a = abStart { return "A \(a.clockText) · tap for B" }
        return "Off"
    }

    private func checkABRepeat() {
        guard let a = abStart, let b = abEnd, now >= b else { return }
        seek(to: a)
    }

    func takeScreenshot() {
        guard let player else { return }
        Task {
            guard let image = await player.thumbnailImageAtCurrentTime() else {
                showToast("Couldn't capture the frame")
                return
            }
            UIImageWriteToSavedPhotosAlbum(UIImage(cgImage: image), nil, nil, nil)
            showToast("Screenshot saved to Photos")
        }
    }

    func showToast(_ text: String) {
        withAnimation(.easeOut(duration: 0.2)) { toast = text }
        let shown = text
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            if self?.toast == shown { withAnimation(.easeOut(duration: 0.3)) { self?.toast = nil } }
        }
    }

    // MARK: - Progress

    func saveProgress(markFinished: Bool = false, quiet: Bool = false) {
        guard let library, let player else { return }
        let d = player.duration
        let p = markFinished ? d : (resumeAt ?? player.currentPlaybackTime)
        guard d > 0, p.isFinite else { return }
        library.saveProgress(for: item, position: p, duration: d, quiet: quiet)
        lastSaved = Date()
    }

    func close() {
        backgroundWork?.cancel()
        prepareWork?.cancel()
        endCast(closing: true)
        hlsSession?.releasePieces()
        MacRemote.shared.stopBrowsing()
        lifecycleObservers.forEach { NotificationCenter.default.removeObserver($0) }
        lifecycleObservers = []
        releaseExternalDisplay()
        externalObserver?.cancel()
        cancelAirPlayCopy()
        // The AirPlay copy can be several GB: don't keep it around.
        try? FileManager.default.removeItem(at: Self.airPlayFolder)
        AirPlayServer.shared.stop()
        UserDefaults.standard.removeObject(forKey: "airplay.done")
        saveProgress()
        KSOptions.firstPlayerType = KSMEPlayer.self
        if let routeObserver { NotificationCenter.default.removeObserver(routeObserver) }
        thumbnailTask?.cancel()
        ticker?.cancel()
        hideWork?.cancel()
        onClose?()
    }

    // MARK: - Info

    private func rememberMediaInfo(_ player: MediaPlayerProtocol) {
        let video = player.tracks(mediaType: .video).first { $0.isEnabled }
        let audio = player.tracks(mediaType: .audio)
        let info = MediaInfo(
            duration: player.duration,
            width: Int(player.naturalSize.width),
            height: Int(player.naturalSize.height),
            video: video?.description ?? "",
            audio: (audio.first { $0.isEnabled } ?? audio.first)?.description ?? "",
            audioTracks: audio.count,
            subtitleTracks: player.tracks(mediaType: .subtitle).count,
            frameRate: Double(video?.nominalFrameRate ?? 0)
        )
        library?.saveMediaInfo(info, for: item)
    }

    var videoInfo: [(String, String)] {
        var rows: [(String, String)] = []
        if let track = player?.tracks(mediaType: .video).first(where: { $0.isEnabled }) {
            rows.append(("Video", track.description))
            if track.nominalFrameRate > 0 { rows.append(("Frame rate", String(format: "%.3f fps", track.nominalFrameRate))) }
            rows.append(("Dynamic range", (track.dynamicRange ?? .sdr).description))
        }
        if naturalSize != .zero { rows.append(("Resolution", "\(Int(naturalSize.width))×\(Int(naturalSize.height))")) }
        if let audio = currentAudioTrack { rows.append(("Audio", audio.description)) }
        rows.append(("File", item.url.lastPathComponent))
        rows.append(("Size", item.size.fileSizeText))
        return rows
    }
}


/// Remembers the last subtitle the user picked (language, external file or off)
/// so the next video — in this session or later — starts with the same kind of subtitle.
struct SubtitleMemory: Codable {
    var off: Bool
    var external: Bool
    var language: String?
    var name: String
    var forced: Bool

    private static let key = "lastSubtitleChoice.v1"

    static func make(_ info: (any SubtitleInfo)?) -> SubtitleMemory {
        guard let info else {
            return SubtitleMemory(off: true, external: false, language: nil, name: "", forced: false)
        }
        if let copy = info as? CopySubtitle {
            // A text track of the AirPlay copy: it came from the video file itself.
            return SubtitleMemory(off: false, external: false, language: copy.language ?? guessLanguage(copy.name),
                                  name: copy.name, forced: copy.name.localizedCaseInsensitiveContains("forced"))
        }
        let track = info as? MediaPlayerTrack
        let lang = track?.languageCode.flatMap { $0.isEmpty ? nil : normalize($0) } ?? guessLanguage(info.name)
        return SubtitleMemory(off: false, external: track == nil, language: lang, name: info.name,
                              forced: info.name.localizedCaseInsensitiveContains("forced"))
    }

    static func save(_ info: (any SubtitleInfo)?) {
        let memory = make(info)
        if let data = try? JSONEncoder().encode(memory) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    static func load() -> SubtitleMemory? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(SubtitleMemory.self, from: data)
    }

    func bestMatch(in infos: [any SubtitleInfo]) -> (any SubtitleInfo)? {
        func lang(_ info: any SubtitleInfo) -> String? {
            if let track = info as? MediaPlayerTrack, let code = track.languageCode, !code.isEmpty { return SubtitleMemory.normalize(code) }
            return SubtitleMemory.guessLanguage(info.name)
        }
        func isForced(_ info: any SubtitleInfo) -> Bool { info.name.localizedCaseInsensitiveContains("forced") }
        func isExternal(_ info: any SubtitleInfo) -> Bool { !(info is MediaPlayerTrack) }

        let candidates = infos.filter { isForced($0) == forced }
        if let language {
            // Same language and same source first, then same language anywhere.
            if let m = candidates.first(where: { lang($0) == language && isExternal($0) == external }) { return m }
            if let m = candidates.first(where: { lang($0) == language }) { return m }
        }
        // Same track name (e.g. "English SDH").
        if let m = candidates.first(where: { $0.name == name && !name.isEmpty }) { return m }
        // External file chosen last time and the language is unknown: take the external file of this video.
        if external, language == nil, let m = infos.first(where: isExternal) { return m }
        return nil
    }

    static func normalize(_ code: String) -> String {
        let c = code.lowercased()
        let map: [String: String] = [
            "tur": "tr", "eng": "en", "aze": "az", "ger": "de", "deu": "de", "rus": "ru", "fre": "fr", "fra": "fr",
            "spa": "es", "ita": "it", "ara": "ar", "jpn": "ja", "kor": "ko", "por": "pt", "dut": "nl", "nld": "nl",
            "chi": "zh", "zho": "zh", "per": "fa", "fas": "fa", "pol": "pl", "ukr": "uk", "gre": "el", "ell": "el",
        ]
        if let two = map[c] { return two }
        return c.count > 2 ? String(c.prefix(2)) : c
    }

    /// Language from a subtitle file name like "Show.S01E01.tr.srt", "… Turkish.srt", "[eng]".
    static func guessLanguage(_ name: String) -> String? {
        let lower = name.lowercased()
        let words: [(String, String)] = [
            ("turkish", "tr"), ("türkçe", "tr"), ("turkce", "tr"), ("english", "en"), ("azerbaijani", "az"),
            ("azərbaycan", "az"), ("german", "de"), ("deutsch", "de"), ("russian", "ru"), ("french", "fr"),
            ("spanish", "es"), ("italian", "it"), ("arabic", "ar"), ("japanese", "ja"), ("korean", "ko"),
        ]
        for (word, code) in words where lower.contains(word) { return code }
        let tokens = lower.split { !$0.isLetter }.map(String.init)
        let codes = ["tr", "tur", "en", "eng", "az", "aze", "de", "ger", "deu", "ru", "rus", "fr", "fre", "es", "spa", "it", "ita", "ar", "ara"]
        // Look from the end: "Movie.Name.2020.tr" — the language tag is usually last.
        for token in tokens.reversed() where codes.contains(token) { return normalize(token) }
        return nil
    }
}

/// KSPlayer's default A/V sync flushes the whole video queue when video falls behind,
/// which shows up as jumps at 2× (or on slow frames). This version keeps up smoothly by
/// skipping single frames, and only flushes when video is far behind.
final class SmoothOptions: KSOptions {
    /// Playing faster than ~1.2×: drop frames on an even pattern (show one, skip one at 2×).
    var fastMode = false
    /// Screen locked, sound only: the picture is not read or decoded, so buffering looks at the sound alone.
    var videoSuspended = false

    override func playable(capacitys: [CapacityProtocol], isFirst: Bool, isSeek: Bool) -> LoadingState {
        let used = videoSuspended ? capacitys.filter { $0.mediaType != .video } : capacitys
        return super.playable(capacitys: used.isEmpty ? capacitys : used, isFirst: isFirst, isSeek: isSeek)
    }

    override func videoClockSync(main: KSClock, nextVideoTime: TimeInterval, fps: Double, frameCount: Int) -> (Double, ClockProcessType) {
        let clock = main.time.seconds + CACurrentMediaTime() - main.lastMediaTime
        let desire = clock - videoDelay
        let diff = nextVideoTime - desire
        let frame = 1 / max(fps, 1)
        if diff >= frame / 2 {
            return (diff, .remain)
        }
        // At normal speed allow a little jitter; when playing fast, skip as soon as we're half a frame late
        // so 2× shows every other frame evenly instead of an uneven show-show-skip pattern (judder).
        if diff > (fastMode ? -0.5 : -1.5) * frame {
            return (diff, .next)
        }
        if diff < -2.5 {
            // Really far behind (e.g. after a stall): catch up in one go.
            return (diff, frameCount > 1 ? .flush : .dropGOPPacket)
        }
        // Show this frame and drop the next one: at 2× this displays every other frame, evenly.
        return (diff, .dropNextFrame)
    }
}


/// Cancellation flag for the remux loop (single AirPlay copy at a time).
enum MainActorFlag {
    nonisolated(unsafe) static var cancelled = false
}

/// A text subtitle track of the AirPlay MP4 copy (shown by AVPlayer on the TV).
final class CopySubtitle: SubtitleInfo {
    let index: Int
    let name: String
    let language: String?
    let translated: Bool
    var delay: TimeInterval = 0
    var isEnabled = false
    var subtitleID: String { "airplay-copy-\(index)" }

    init(index: Int, name: String, language: String?, translated: Bool = false) {
        self.index = index
        self.name = name
        self.language = language
        self.translated = translated
    }

    /// AVPlayer draws these itself; nothing for the phone's subtitle overlay.
    func search(for _: TimeInterval) -> [SubtitlePart] { [] }
}
