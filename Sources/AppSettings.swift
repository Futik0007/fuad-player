import Combine
import SwiftUI

/// User preferences (Infuse-style "Settings › Playback / Audio / Subtitles").
/// Every property is persisted in UserDefaults.
@MainActor
final class AppSettings: ObservableObject {
    static let shared = AppSettings()

    enum SubtitleMode: String, CaseIterable, Identifiable {
        case on = "On", forcedOnly = "Forced Only", off = "Off"
        var id: String { rawValue }
    }

    enum SkipMode: String, CaseIterable, Identifiable {
        case time = "Time", chapters = "Chapters", videos = "Videos"
        var id: String { rawValue }
    }

    enum SkipIntroMode: String, CaseIterable, Identifiable {
        case on = "On", autoDelay = "Auto (Delay)", autoInstant = "Auto (Instant)", off = "Off"
        var id: String { rawValue }
        var isAuto: Bool { self == .autoDelay || self == .autoInstant }
    }

    @Published var subtitleMode: SubtitleMode { didSet { save(subtitleMode.rawValue, "subtitleMode") } }
    @Published var gestures: Bool { didSet { save(gestures, "gestures") } }
    @Published var skipMode: SkipMode { didSet { save(skipMode.rawValue, "skipMode") } }
    @Published var forwardSkip: Int { didSet { save(forwardSkip, "forwardSkip") } }
    @Published var backwardSkip: Int { didSet { save(backwardSkip, "backwardSkip") } }
    /// Lock Screen / Control Center: previous · next episode instead of ±10 s.
    @Published var lockScreenEpisodes: Bool { didSet { save(lockScreenEpisodes, "lockScreenEpisodes.v2") } }
    @Published var continuousPlayback: Bool { didSet { save(continuousPlayback, "continuousPlayback") } }
    @Published var resumePlayback: Bool { didSet { save(resumePlayback, "resumePlayback") } }
    @Published var backgroundPlayback: Bool { didSet { save(backgroundPlayback, "backgroundPlayback") } }
    @Published var autoPiP: Bool { didSet { save(autoPiP, "autoPiP.v2") } }
    /// AirPlay to a TV: send Dolby (AC3/E-AC3) as it is instead of converting it to stereo AAC on the phone.
    @Published var airPlayDolby: Bool { didSet { save(airPlayDolby, "airPlayDolby") } }
    /// AirPlay picture on the TV, sound from the iPhone (speaker, AirPods …). See PhoneSound.
    @Published var airPlaySoundOnPhone: Bool { didSet { save(airPlaySoundOnPhone, "airPlaySoundOnPhone") } }
    /// Milliseconds the phone's sound is moved (+ = later); TVs show the picture with their own delay.
    @Published var phoneSoundDelayMs: Int { didSet { save(phoneSoundDelayMs, "phoneSoundDelayMs") } }
    /// PhoneSoundMethod to use, -1 = find one that works.
    @Published var phoneSoundMethod: Int { didSet { save(phoneSoundMethod, "phoneSoundMethod") } }
    /// Last AirPlay use: AirPlay is prepared ahead only for people who use it.
    var lastAirPlay: Date? {
        get { UserDefaults.standard.object(forKey: "lastAirPlay") as? Date }
        set { UserDefaults.standard.set(newValue, forKey: "lastAirPlay") }
    }
    var usesAirPlayLately: Bool { lastAirPlay.map { Date().timeIntervalSince($0) < 30 * 86400 } ?? false }
    @Published var landscapeLock: Bool { didSet { save(landscapeLock, "landscapeLock") } }
    @Published var defaultSpeed: Double { didSet { save(defaultSpeed, "defaultSpeed") } }
    @Published var skipIntros: SkipIntroMode { didSet { save(skipIntros.rawValue, "skipIntros.v2") } }
    @Published var skipCredits: SkipIntroMode { didSet { save(skipCredits.rawValue, "skipCredits.v2") } }
    /// The player's auto-skip button: intros (and recaps) and credits together.
    var autoSkip: Bool {
        get { skipIntros.isAuto && skipCredits.isAuto }
        set {
            skipIntros = newValue ? .autoDelay : .on
            skipCredits = newValue ? .autoDelay : .on
        }
    }
    @Published var livePreviews: Bool { didSet { save(livePreviews, "livePreviews") } }
    @Published var defaultZoom: ZoomMode { didSet { save(defaultZoom.rawValue, "defaultZoom") } }
    @Published var defaultVolumeBoost: Int { didSet { save(defaultVolumeBoost, "defaultVolumeBoost") } }
    @Published var nightMode: Bool { didSet { save(nightMode, "nightMode") } }

    // Language preferences ("" = automatic)
    @Published var audioLanguage: String { didSet { save(audioLanguage, "audioLanguage") } }
    @Published var subtitleLanguage: String { didSet { save(subtitleLanguage, "subtitleLanguage") } }

    // Subtitle appearance
    @Published var subFont: SubtitleFont { didSet { save(subFont.rawValue, "subFont") } }
    @Published var subSize: SubtitleSize { didSet { save(subSize.rawValue, "subSize") } }
    @Published var subColor: SubtitleColor { didSet { save(subColor.rawValue, "subColor") } }
    @Published var subStyle: SubtitleStyle { didSet { save(subStyle.rawValue, "subStyle") } }
    @Published var subBold: Bool { didSet { save(subBold, "subBold") } }
    @Published var subPosition: Double { didSet { save(subPosition, "subPosition") } }

    // Library
    @Published var showFilenames: Bool { didSet { save(showFilenames, "showFilenames") } }
    /// The user's own TMDB API key (v3). With it, show / movie info comes from TMDB like in Infuse.
    /// Kept only on this phone (the repository is public).
    @Published var tmdbKey: String {
        didSet {
            let trimmed = tmdbKey.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed != tmdbKey { tmdbKey = trimmed; return }
            save(tmdbKey, "tmdbKey")
            MetadataStore.shared.sourceChanged()
        }
    }
    @Published var watchedIndicators: Bool { didSet { save(watchedIndicators, "watchedIndicators") } }
    @Published var gridLayout: Bool { didSet { save(gridLayout, "gridLayout") } }

    private init() {
        let d = UserDefaults.standard
        subtitleMode = SubtitleMode(rawValue: d.string(forKey: "subtitleMode") ?? "") ?? .on
        gestures = d.object(forKey: "gestures") as? Bool ?? true
        skipMode = SkipMode(rawValue: d.string(forKey: "skipMode") ?? "") ?? .time
        forwardSkip = d.object(forKey: "forwardSkip") as? Int ?? 10
        backwardSkip = d.object(forKey: "backwardSkip") as? Int ?? 10
        // 2.31: Control Center's ±10 s matters most (iOS shows the same buttons on the Lock Screen).
        lockScreenEpisodes = d.object(forKey: "lockScreenEpisodes.v2") as? Bool ?? false
        continuousPlayback = d.object(forKey: "continuousPlayback") as? Bool ?? true
        resumePlayback = d.object(forKey: "resumePlayback") as? Bool ?? true
        backgroundPlayback = d.object(forKey: "backgroundPlayback") as? Bool ?? true
        // 2.18: off by default (new key so the old "on" value is not carried over).
        autoPiP = d.object(forKey: "autoPiP.v2") as? Bool ?? false
        airPlayDolby = d.object(forKey: "airPlayDolby") as? Bool ?? true
        airPlaySoundOnPhone = d.object(forKey: "airPlaySoundOnPhone") as? Bool ?? false
        phoneSoundDelayMs = d.object(forKey: "phoneSoundDelayMs") as? Int ?? 0
        phoneSoundMethod = d.object(forKey: "phoneSoundMethod") as? Int ?? -1
        landscapeLock = d.object(forKey: "landscapeLock") as? Bool ?? true
        defaultSpeed = d.object(forKey: "defaultSpeed") as? Double ?? 1.0
        // Default (like asked): skip automatically after a short countdown, the button can be tapped earlier.
        skipIntros = SkipIntroMode(rawValue: d.string(forKey: "skipIntros.v2") ?? "") ?? .autoDelay
        skipCredits = SkipIntroMode(rawValue: d.string(forKey: "skipCredits.v2") ?? "") ?? .autoDelay
        livePreviews = d.object(forKey: "livePreviews") as? Bool ?? true
        defaultZoom = ZoomMode(rawValue: d.string(forKey: "defaultZoom") ?? "") ?? .fit
        defaultVolumeBoost = d.object(forKey: "defaultVolumeBoost") as? Int ?? 0
        nightMode = d.object(forKey: "nightMode") as? Bool ?? false
        audioLanguage = d.string(forKey: "audioLanguage") ?? ""
        subtitleLanguage = d.string(forKey: "subtitleLanguage") ?? ""
        subFont = SubtitleFont(rawValue: d.string(forKey: "subFont") ?? "") ?? .standard
        subSize = SubtitleSize(rawValue: d.string(forKey: "subSize") ?? "") ?? .medium
        subColor = SubtitleColor(rawValue: d.string(forKey: "subColor") ?? "") ?? .white
        subStyle = SubtitleStyle(rawValue: d.string(forKey: "subStyle") ?? "") ?? .shadow
        subBold = d.object(forKey: "subBold") as? Bool ?? false
        subPosition = d.object(forKey: "subPosition") as? Double ?? 0
        showFilenames = d.object(forKey: "showFilenames") as? Bool ?? false
        tmdbKey = d.string(forKey: "tmdbKey") ?? ""
        watchedIndicators = d.object(forKey: "watchedIndicators") as? Bool ?? true
        gridLayout = d.object(forKey: "gridLayout") as? Bool ?? false
    }

    private func save(_ value: Any, _ key: String) {
        UserDefaults.standard.set(value, forKey: key)
    }

    static let skipChoices = [3, 5, 10, 15, 30, 60]
    static let speedChoices: [Double] = [0.25, 0.5, 0.75, 1.0, 1.25, 1.5, 1.75, 2.0, 2.5, 3.0]
    static let boostChoices = [0, 50, 100, 150, 200, 250, 300]

    static let languages: [(code: String, name: String)] = [
        ("", "Auto"), ("tr", "Türkçe"), ("en", "English"), ("az", "Azərbaycanca"), ("de", "Deutsch"),
        ("ru", "Русский"), ("fr", "Français"), ("es", "Español"), ("it", "Italiano"), ("ar", "العربية"),
        ("ja", "日本語"), ("ko", "한국어"), ("pt", "Português"), ("nl", "Nederlands"),
    ]

    static func languageName(_ code: String) -> String {
        languages.first { $0.code == code }?.name ?? code
    }
}

// MARK: - Player enums shared by settings and the player

enum ZoomMode: String, CaseIterable, Identifiable {
    case fit = "Fit", fill = "Fill", stretch = "Stretch", zoom = "Zoom"
    var id: String { rawValue }
    var icon: String {
        switch self {
        case .fit: return "rectangle.arrowtriangle.2.inward"
        case .fill: return "rectangle.arrowtriangle.2.outward"
        case .stretch: return "arrow.left.and.right.square"
        case .zoom: return "plus.magnifyingglass"
        }
    }
}

enum AspectOverride: String, CaseIterable, Identifiable {
    case auto = "Auto", r4x3 = "4:3", r16x9 = "16:9", r185 = "1.85:1", r235 = "2.35:1", r239 = "2.39:1"
    var id: String { rawValue }
    var ratio: CGFloat? {
        switch self {
        case .auto: return nil
        case .r4x3: return 4.0 / 3.0
        case .r16x9: return 16.0 / 9.0
        case .r185: return 1.85
        case .r235: return 2.35
        case .r239: return 2.39
        }
    }
}

enum SubtitleFont: String, CaseIterable, Identifiable {
    case standard = "Default", rounded = "Rounded", serif = "Serif", mono = "Monospaced"
    var id: String { rawValue }
    var design: Font.Design {
        switch self {
        case .standard: return .default
        case .rounded: return .rounded
        case .serif: return .serif
        case .mono: return .monospaced
        }
    }
}

enum SubtitleSize: String, CaseIterable, Identifiable {
    case small = "Small", medium = "Medium", large = "Large", extraLarge = "Extra Large"
    var id: String { rawValue }
    /// Font size as a fraction of the player's height (scales with the screen / rotation).
    var heightFraction: CGFloat {
        switch self {
        case .small: return 0.05
        case .medium: return 0.062
        case .large: return 0.075
        case .extraLarge: return 0.09
        }
    }
}

enum SubtitleColor: String, CaseIterable, Identifiable {
    case white = "White", yellow = "Yellow", green = "Green", cyan = "Cyan", pink = "Pink", gray = "Gray"
    var id: String { rawValue }
    var color: Color {
        switch self {
        case .white: return .white
        case .yellow: return Color(red: 1, green: 0.9, blue: 0.2)
        case .green: return Color(red: 0.45, green: 1, blue: 0.45)
        case .cyan: return Color(red: 0.4, green: 0.95, blue: 1)
        case .pink: return Color(red: 1, green: 0.55, blue: 0.8)
        case .gray: return Color(white: 0.78)
        }
    }
}

enum SubtitleStyle: String, CaseIterable, Identifiable {
    case shadow = "Drop Shadow", outline = "Outline", box = "Background", none = "None"
    var id: String { rawValue }
}
