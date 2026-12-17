import AVFoundation
import Combine
import KSPlayer
import SwiftUI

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
    @Published private(set) var currentTime: Double = 0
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

    // Sound
    @Published var speed: Double { didSet { coordinator.playbackRate = Float(speed) } }
    @Published var volumeBoost: Int { didSet { applyAudioFilters() } }
    @Published var audioDelayMs: Int = 0 { didSet { options.videoDelay = -Double(audioDelayMs) / 1000 } }

    // Subtitles
    @Published var subtitleDelayMs: Int = 0 { didSet { coordinator.subtitleModel.subtitleDelay = Double(subtitleDelayMs) / 1000 } }
    @Published private(set) var trackRevision = 0

    // Chapters / skip
    @Published private(set) var chapters: [Chapter] = []
    @Published private(set) var skipSegment: SkipSegment?
    @Published private(set) var upNextCountdown: Int?
    private var skippedSegments = Set<String>()
    private var autoSkipDeadline: Date?
    private var upNextCancelled = false

    // Live previews
    @Published private(set) var thumbnails: [FFThumbnail] = []
    private var thumbnailTask: Task<Void, Never>?

    private var ticker: AnyCancellable?
    private var hideWork: DispatchWorkItem?
    private var lastSaved = Date.distantPast
    private var externalSubtitleURLs: [URL]
    var onClose: (() -> Void)?

    enum Panel { case quickMenu, episodes }

    struct SkipSegment: Equatable {
        enum Kind { case intro, credits }
        let kind: Kind
        let start: Double
        let end: Double
        var title: String { kind == .intro ? "Skip Intro" : "Skip Credits" }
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
        options = Self.makeOptions(startTime: s.resumePlayback ? library.startTime(for: item) : 0, speed: s.defaultSpeed)
        KSOptions.canBackgroundPlay = s.backgroundPlayback
        KSOptions.canStartPictureInPictureAutomaticallyFromInline = s.autoPiP
        applyAudioFilters()
        ticker = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
    }

    private static func makeOptions(startTime: Double, speed: Double) -> KSOptions {
        let o = KSOptions()
        o.startPlayTime = startTime
        o.startPlayRate = Float(speed)
        o.autoSelectEmbedSubtitle = false
        o.isAccurateSeek = false
        o.hardwareDecode = true
        return o
    }

    var player: MediaPlayerProtocol? { coordinator.playerLayer?.player }

    // MARK: - Lifecycle callbacks from KSVideoPlayer

    func stateChanged(_ layer: KSPlayerLayer, _ state: KSPlayerState) {
        switch state {
        case .readyToPlay:
            isReady = true
            errorText = nil
            duration = layer.player.duration
            naturalSize = layer.player.naturalSize
            chapters = layer.player.chapters
            coordinator.playbackRate = Float(speed)
            applyContentMode()
            applyAudioFilters()
            selectPreferredAudio()
            // External subtitles next to the file; embedded ones are added ~1 s later by KSPlayer.
            if !externalSubtitleURLs.isEmpty {
                coordinator.subtitleModel.addSubtitle(dataSouce: URLSubtitleDataSouce(urls: externalSubtitleURLs))
            }
            coordinator.subtitleModel.subtitleDelay = Double(subtitleDelayMs) / 1000
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                self?.selectPreferredSubtitle()
            }
            startThumbnails()
            scheduleHide()
            rememberMediaInfo(layer.player)
        case .error:
            errorText = "This file couldn't be played."
            isBuffering = false
        case .buffering:
            isBuffering = true
        case .bufferFinished:
            isBuffering = false
        default:
            break
        }
        isPlaying = state.isPlaying
    }

    func finished(error: Error?) {
        if let error {
            errorText = error.localizedDescription
            return
        }
        saveProgress(markFinished: true)
        if settings.continuousPlayback, let next = nextItem, !upNextCancelled {
            play(next)
        } else {
            controlsVisible = true
        }
    }

    // MARK: - Ticker

    private func tick() {
        guard let player else { return }
        let t = player.currentPlaybackTime
        if t.isFinite, !isScrubbing { currentTime = max(0, t) }
        let d = player.duration
        if d.isFinite, d > 0 { duration = d }
        isPlaying = coordinator.state.isPlaying
        updateSkipSegment()
        updateUpNext()
        if Date().timeIntervalSince(lastSaved) > 5 { saveProgress() }
    }

    // MARK: - Transport

    func togglePlay() {
        guard let layer = coordinator.playerLayer else { return }
        if coordinator.state.isPlaying {
            layer.pause()
            isPlaying = false
            showControls(autoHide: false)
        } else {
            layer.play()
            isPlaying = true
            scheduleHide()
        }
    }

    func seek(to time: Double) {
        let target = min(max(0, time), max(0, duration - 0.5))
        currentTime = target
        coordinator.seek(time: target)
    }

    func skipForward() { skip(forward: true) }
    func skipBackward() { skip(forward: false) }

    private func skip(forward: Bool) {
        switch settings.skipMode {
        case .time:
            seek(to: currentTime + Double(forward ? settings.forwardSkip : -settings.backwardSkip))
        case .chapters:
            if forward {
                if let next = chapters.first(where: { $0.start > currentTime + 1 }) { seek(to: next.start) } else { seek(to: currentTime + Double(settings.forwardSkip)) }
            } else {
                let previous = chapters.last { $0.start < currentTime - 3 }
                seek(to: previous?.start ?? 0)
            }
        case .videos:
            if forward { if let next = nextItem { play(next) } } else {
                if currentTime > 5 || previousItem == nil { seek(to: 0) } else if let p = previousItem { play(p) }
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

    private static func skipIcon(forward: Bool, seconds: Int) -> String {
        let supported = [5, 10, 15, 30, 45, 60, 75, 90]
        let base = forward ? "goforward" : "gobackward"
        return supported.contains(seconds) ? "\(base).\(seconds)" : base
    }

    // MARK: - Controls visibility

    func showControls(autoHide: Bool = true) {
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

    func select(audio track: MediaPlayerTrack) {
        player?.select(track: track)
        trackRevision += 1
    }

    private func selectPreferredAudio() {
        let lang = settings.audioLanguage
        guard !lang.isEmpty else { return }
        let tracks = audioTracks
        if let match = tracks.first(where: { Self.matches($0.languageCode, $0.name, lang) }), !match.isEnabled {
            select(audio: match)
        }
    }

    private func applyAudioFilters() {
        var filters = options.audioFilters.filter { !$0.hasPrefix("volume=") }
        if volumeBoost > 0 {
            filters.append("volume=\(String(format: "%.2f", 1 + Double(volumeBoost) / 100))")
        }
        options.audioFilters = filters
    }

    var volumeBoostText: String { volumeBoost == 0 ? "Disabled" : "+\(volumeBoost)%" }

    // MARK: - Subtitles

    var subtitleInfos: [any SubtitleInfo] { coordinator.subtitleModel.subtitleInfos }

    var selectedSubtitleID: String? { coordinator.subtitleModel.selectedSubtitleInfo?.subtitleID }

    var selectedSubtitleName: String {
        guard let info = coordinator.subtitleModel.selectedSubtitleInfo else { return "Off" }
        return Self.displayName(info)
    }

    func selectSubtitle(id: String?) {
        let info = subtitleInfos.first { $0.subtitleID == id }
        coordinator.subtitleModel.selectedSubtitleInfo = info
        if let track = info as? MediaPlayerTrack {
            player?.select(track: track)
        }
        trackRevision += 1
    }

    static func displayName(_ info: any SubtitleInfo) -> String {
        if let track = info as? MediaPlayerTrack {
            var parts: [String] = []
            if let code = track.languageCode, !code.isEmpty {
                parts.append(Locale.current.localizedString(forLanguageCode: code) ?? code)
            }
            if !track.name.isEmpty, !parts.contains(track.name) { parts.append(track.name) }
            return parts.isEmpty ? "Track \(track.trackID)" : parts.joined(separator: " – ")
        }
        return info.name
    }

    static func trackName(_ track: MediaPlayerTrack) -> String {
        var parts: [String] = []
        if let code = track.languageCode, !code.isEmpty {
            parts.append(Locale.current.localizedString(forLanguageCode: code) ?? code)
        }
        let desc = track.description
        if !desc.isEmpty { parts.append(desc) }
        return parts.isEmpty ? "Track \(track.trackID)" : parts.joined(separator: " – ")
    }

    private func selectPreferredSubtitle() {
        let infos = subtitleInfos
        trackRevision += 1
        guard coordinator.subtitleModel.selectedSubtitleInfo == nil else { return }
        let lang = settings.subtitleLanguage
        func language(_ info: any SubtitleInfo) -> String? { (info as? MediaPlayerTrack)?.languageCode }
        var pick: (any SubtitleInfo)?
        switch settings.subtitleMode {
        case .off:
            pick = nil
        case .forcedOnly:
            pick = infos.first { $0.name.localizedCaseInsensitiveContains("forced") }
        case .on:
            if !lang.isEmpty {
                pick = infos.first { Self.matches(language($0), $0.name, lang) }
            }
            if pick == nil { pick = infos.first { !($0 is MediaPlayerTrack) } } // external file next to the video
            if pick == nil { pick = infos.first { !$0.name.localizedCaseInsensitiveContains("forced") } ?? infos.first }
        }
        if let pick { selectSubtitle(id: pick.subtitleID) }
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
        let source = URLSubtitleDataSouce(urls: copied)
        coordinator.subtitleModel.addSubtitle(dataSouce: source)
        if let first = source.infos.first { selectSubtitle(id: first.subtitleID) }
        library.reload()
    }

    private static func matches(_ code: String?, _ name: String, _ lang: String) -> Bool {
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
        for chapter in chapters where currentTime >= chapter.start && currentTime < chapter.end - 1 {
            let t = chapter.title.lowercased()
            let introWords = ["intro", "opening", "op", "giriş", "jenerik", "recap", "previously"]
            let creditWords = ["credits", "ending", "outro", "ed", "end credits", "kapanış"]
            if settings.skipIntros != .off, introWords.contains(where: { t == $0 || t.contains($0) && $0.count > 2 }) {
                segment = SkipSegment(kind: .intro, start: chapter.start, end: chapter.end)
            } else if settings.skipCredits != .off, creditWords.contains(where: { t == $0 || t.contains($0) && $0.count > 2 }) {
                segment = SkipSegment(kind: .credits, start: chapter.start, end: chapter.end)
            }
        }
        if let segment, skippedSegments.contains(segment.key) { return clearSegment() }
        if segment != skipSegment {
            skipSegment = segment
            if let segment {
                let mode = segment.kind == .intro ? settings.skipIntros : settings.skipCredits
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
        let remaining = duration - currentTime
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
        item = next
        externalSubtitleURLs = library.externalSubtitles(for: next)
        options = Self.makeOptions(startTime: settings.resumePlayback ? library.startTime(for: next) : 0, speed: speed)
        applyAudioFilters()
        options.videoDelay = -Double(audioDelayMs) / 1000
        currentTime = 0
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
        showControls()
    }

    // MARK: - Live previews

    private func startThumbnails() {
        guard settings.livePreviews, thumbnails.isEmpty else { return }
        thumbnailTask?.cancel()
        let url = item.url
        thumbnailTask = Task.detached(priority: .utility) { [weak self] in
            let controller = ThumbnailController(thumbnailCount: 60)
            let result = (try? await controller.generateThumbnail(for: url, thumbWidth: 192)) ?? []
            guard !Task.isCancelled else { return }
            await MainActor.run {
                if self?.item.url == url { self?.thumbnails = result }
            }
        }
    }

    func thumbnail(at time: Double) -> UIImage? {
        guard !thumbnails.isEmpty else { return nil }
        var best = thumbnails[0]
        for t in thumbnails where abs(t.time - time) < abs(best.time - time) { best = t }
        return best.image
    }

    // MARK: - Progress

    func saveProgress(markFinished: Bool = false) {
        guard let library, let player else { return }
        let d = player.duration
        let p = markFinished ? d : player.currentPlaybackTime
        guard d > 0, p.isFinite else { return }
        library.saveProgress(for: item, position: p, duration: d)
        lastSaved = Date()
    }

    func close() {
        saveProgress()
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
