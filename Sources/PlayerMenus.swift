import KSPlayer
import SwiftUI

// MARK: - Quick menu (gear button): Playback Speed, Audio, Subtitles, Advanced Options
// Like Infuse: four plain rows (the audio and subtitle rows show what is playing). Tapping a row
// opens its choices in place (the panel grows upwards); choosing one closes it again.

struct QuickMenu: View {
    @ObservedObject var model: PlayerModel
    /// Panel width and the height it may grow to (set by PlayerControls).
    var width: CGFloat = 280
    var maxHeight: CGFloat = 400
    @State private var open: Section?

    enum Section { case boost, speed, audio, subtitles, translate }

    private let corner: CGFloat = 32

    var body: some View {
        let _ = model.trackRevision
        VStack(alignment: .leading, spacing: 0) {
            if let open {
                Button {
                    withAnimation(.easeInOut(duration: 0.22)) { self.open = nil }
                } label: {
                    rowLabel(icon: icon(open), title: title(open), trailing: "chevron.down", bold: true)
                }
                Divider().overlay(.white.opacity(0.15)).padding(.vertical, 4)
                ViewThatFits(in: .vertical) {
                    VStack(alignment: .leading, spacing: 0) { options(open) }
                    ScrollView(showsIndicators: false) {
                        VStack(alignment: .leading, spacing: 0) { options(open) }
                    }
                }
                .frame(maxHeight: max(120, maxHeight - 90))
            } else {
                row(.boost)
                row(.speed)
                row(.audio)
                row(.subtitles)
                Button {
                    model.panel = nil
                    model.showAdvanced = true
                } label: {
                    rowLabel(icon: "gearshape.fill", title: "Advanced Options", trailing: nil)
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
        .frame(width: width, alignment: .leading)
        .foregroundStyle(.white)
        .glassPanel(cornerRadius: corner)
    }

    // MARK: Rows

    private func row(_ section: Section) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.22)) { open = section }
        } label: {
            rowLabel(icon: icon(section), title: title(section), trailing: "chevron.right")
        }
    }

    private func rowLabel(icon: String, title: String, trailing: String?, bold: Bool = false) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 20, weight: .regular))
                .foregroundStyle(.white.opacity(0.7))
                .frame(width: 26)
            Text(title)
                .font(.system(size: 17, weight: bold ? .semibold : .regular))
                .lineLimit(2)
                .multilineTextAlignment(.leading)
            Spacer(minLength: 8)
            if let trailing {
                Image(systemName: trailing)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.6))
            }
        }
        .padding(.vertical, 11)
        .contentShape(Rectangle())
    }

    private func icon(_ section: Section) -> String {
        switch section {
        case .boost: return "speaker.wave.3.fill"
        case .speed: return "gauge.with.dots.needle.33percent"
        case .audio: return "music.note"
        case .subtitles: return "text.bubble"
        case .translate: return "character.bubble"
        }
    }

    /// Infuse shows the current audio / subtitle track as the row's title.
    private func title(_ section: Section) -> String {
        switch section {
        case .boost: return model.volumeBoost == 0 ? "Volume Boost" : "+\(model.volumeBoost)%"
        case .speed: return "Playback Speed"
        case .audio: return model.audioTitle
        case .subtitles: return model.selectedSubtitleID == nil ? "Subtitles Off" : model.selectedSubtitleName
        case .translate: return "Translate Subtitles"
        }
    }

    // MARK: Choices

    @ViewBuilder
    private func options(_ section: Section) -> some View {
        switch section {
        case .boost:
            ForEach(AppSettings.boostChoices, id: \.self) { value in
                option(value == 0 ? "Off" : "+\(value)%", selected: model.volumeBoost == value) { model.volumeBoost = value }
            }
        case .speed:
            ForEach(AppSettings.speedChoices.filter { $0 >= 0.5 && $0 <= 2 }, id: \.self) { value in
                option(value == 1 ? "Normal" : String(format: "%gx", value), selected: abs(model.speed - value) < 0.01) {
                    model.speed = value
                }
            }
        case .audio:
            let tracks = model.audioTracks
            if tracks.isEmpty {
                Text("No audio tracks").font(.subheadline).foregroundStyle(.secondary).padding(.vertical, 10)
            }
            ForEach(tracks.indices, id: \.self) { i in
                option(tracks.count == 1 ? model.audioTitle : PlayerModel.trackName(tracks[i]), selected: tracks[i].isEnabled) {
                    model.select(audio: tracks[i])
                }
            }
        case .subtitles:
            option("Off", selected: model.selectedSubtitleID == nil) { model.selectSubtitle(id: nil) }
            ForEach(model.subtitleInfos.map { $0.subtitleID }, id: \.self) { id in
                if let info = model.subtitleInfos.first(where: { $0.subtitleID == id }) {
                    option(PlayerModel.displayName(info), selected: model.selectedSubtitleID == id) {
                        model.selectSubtitle(id: id)
                    }
                }
            }
            if model.canTranslate {
                option(model.translationProgress.map { "Translating… \(Int($0 * 100))%" } ?? "Translate…",
                       selected: false, icon: "character.bubble", closes: false) {
                    withAnimation(.easeInOut(duration: 0.22)) { open = .translate }
                }
            }
            option("Add from Files…", selected: false, icon: "plus", closes: false) {
                model.panel = nil
                model.showSubtitleImporter = true
            }
        case .translate:
            ForEach(PlayerModel.translationLanguages, id: \.code) { language in
                option(language.name, selected: model.selectedSubtitleID == "translated-\(language.code)") {
                    model.translateSubtitles(to: language.code)
                }
            }
        }
    }

    private func option(_ title: String, selected: Bool, icon: String? = nil, closes: Bool = true,
                        action: @escaping () -> Void) -> some View {
        Button {
            action()
            if closes {
                withAnimation(.easeInOut(duration: 0.22).delay(0.1)) { open = nil }
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon ?? "checkmark")
                    .font(.system(size: 15, weight: .semibold))
                    .opacity(selected || icon != nil ? 1 : 0)
                    .frame(width: 22)
                Text(title).font(.system(size: 17)).lineLimit(2).multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(.vertical, 10)
            .contentShape(Rectangle())
        }
    }
}

// MARK: - Episodes / playlist

struct EpisodesPanel: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(model.playlist.enumerated()), id: \.element.id) { index, entry in
                        Button {
                            if entry != model.item { model.play(entry) }
                        } label: {
                            HStack(spacing: 10) {
                                Image(systemName: "checkmark")
                                    .font(.caption.weight(.bold))
                                    .opacity(entry == model.item ? 1 : 0)
                                    .frame(width: 14)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(index + 1). \(entry.episodeLine)").font(.subheadline.weight(.semibold)).lineLimit(2)
                                    Text(entry.size.fileSizeText).font(.caption).foregroundStyle(.white.opacity(0.55))
                                }
                                Spacer()
                            }
                            .padding(.vertical, 9)
                            .contentShape(Rectangle())
                        }
                        .id(entry.id)
                        Divider().overlay(.white.opacity(0.12))
                    }
                }
                .padding(.horizontal, 16)
            }
            .onAppear { proxy.scrollTo(model.item.id, anchor: .center) }
        }
        .foregroundStyle(.white)
        .frame(width: 300, height: 280)
        .glassPanel(cornerRadius: 24)
    }
}

// MARK: - Advanced Options (Video / Audio / Subtitles tabs)

struct AdvancedOptionsView: View {
    @ObservedObject var model: PlayerModel
    @ObservedObject private var settings = AppSettings.shared
    @Environment(\.dismiss) private var dismiss
    @State private var tab: Tab = .video

    /// Like Infuse: three tabs in a floating bar at the bottom.
    enum Tab: String, CaseIterable, Identifiable {
        case video = "Video", audio = "Audio", subtitles = "Subtitles"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .video: return "video"
            case .audio: return "speaker.wave.2"
            case .subtitles: return "text.bubble"
            }
        }
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .bottom) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        switch tab {
                        case .video: videoTab
                        case .audio: audioTab
                        case .subtitles: subtitleTab
                        }
                    }
                    .padding(.horizontal, 28)
                    .padding(.bottom, 120)
                }
                tabBar.padding(.bottom, 10)
            }
            .background(Color.black.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text(tab.rawValue).font(.system(size: 22, weight: .bold))
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button { dismiss() } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 17, weight: .semibold))
                            .frame(width: 40, height: 40)
                            .background(Circle().fill(Color.white.opacity(0.12)))
                    }
                    .foregroundStyle(.white)
                }
            }
            .toolbarBackground(.black, for: .navigationBar)
        }
        .preferredColorScheme(.dark)
        .tint(.orange)
    }

    private var tabBar: some View {
        HStack(spacing: 4) {
            ForEach(Tab.allCases) { t in
                Button {
                    tab = t
                } label: {
                    HStack(spacing: 8) {
                        Image(systemName: t.icon).font(.system(size: 18, weight: .regular))
                        Text(t.rawValue).font(.system(size: 16, weight: .medium))
                    }
                    .foregroundStyle(tab == t ? Color.orange : Color.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(Capsule().fill(Color.white.opacity(tab == t ? 0.1 : 0)))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(5)
        .background(Capsule().fill(Color(white: 0.13)))
        .overlay(Capsule().stroke(Color.white.opacity(0.08)))
    }

    // MARK: Video

    @ViewBuilder
    private var videoTab: some View {
        sectionTitle("Brightness")
        HStack(spacing: 16) {
            Image(systemName: "sun.min").foregroundStyle(.secondary)
            Slider(value: $model.brightness, in: 0 ... 1)
            Image(systemName: "sun.max").foregroundStyle(.secondary)
        }
        .padding(.vertical, 12)
        separator

        if !model.chapters.isEmpty {
            link("Chapters", value: model.currentChapterIndex.map { model.chapters[$0].start.clockText } ?? "") {
                ChoiceList(title: "Chapters", options: model.chapters.enumerated().map { index, chapter in
                    (index, (chapter.title.isEmpty ? "Chapter \(index + 1)" : chapter.title) + "  ·  " + chapter.start.clockText)
                }, isSelected: { $0 == model.currentChapterIndex }) { index in
                    model.seek(to: model.chapters[index].start)
                    dismiss()
                }
            }
        }
        link("Playback Speed", value: speedText(model.speed)) {
            ChoiceList(title: "Playback Speed", options: AppSettings.speedChoices.map { ($0, speedText($0)) },
                       isSelected: { abs($0 - model.speed) < 0.01 }) { model.speed = $0 }
        }
        link("Zoom", value: model.zoomMode.rawValue) {
            ChoiceList(title: "Zoom", options: ZoomMode.allCases.map { ($0, $0.rawValue) },
                       isSelected: { $0 == model.zoomMode }) { model.zoomMode = $0 }
        }
        if model.zoomMode == .zoom {
            HStack(spacing: 16) {
                Text("Zoom Level").font(.system(size: 18))
                Slider(value: $model.customZoom, in: 1 ... 3)
                Text("\(Int(model.customZoom * 100))%").monospacedDigit().foregroundStyle(.secondary)
            }
            .padding(.vertical, 14)
            separator
        }
        link("Aspect Ratio", value: model.aspect.rawValue) {
            ChoiceList(title: "Aspect Ratio", options: AspectOverride.allCases.map { ($0, $0.rawValue) },
                       isSelected: { $0 == model.aspect }) { model.aspect = $0 }
        }
        link("Sleep Timer", value: model.sleepText) {
            ChoiceList(title: "Sleep Timer",
                       options: [(0, "Off")] + PlayerModel.sleepChoices.map { ($0, "\($0) minutes") } + [(-1, "End of Video")],
                       isSelected: { _ in false }) { minutes in
                switch minutes {
                case 0: model.setSleep(minutes: nil)
                case -1: model.setSleepAtEnd()
                default: model.setSleep(minutes: minutes)
                }
            }
        }
        link("Repeat", value: model.loopMode.rawValue) {
            ChoiceList(title: "Repeat", options: PlayerModel.LoopMode.allCases.map { ($0, $0.rawValue) },
                       isSelected: { $0 == model.loopMode }) { model.loopMode = $0 }
        }
        action("A-B Repeat", value: model.abText) { model.cycleABRepeat() }
        link("Playback Stats (HUD)", value: model.showStats ? "On" : "Off") {
            ChoiceList(title: "Playback Stats (HUD)", options: [(true, "On"), (false, "Off")],
                       isSelected: { $0 == model.showStats }) { model.showStats = $0 }
        }
        action("Screenshot", value: nil) {
            dismiss()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { model.takeScreenshot() }
        }
        link("Video Info", value: "") { InfoList(rows: model.videoInfo) }
    }

    // MARK: Audio

    @ViewBuilder
    private var audioTab: some View {
        let _ = model.trackRevision
        let tracks = model.audioTracks
        link("Audio Track", value: model.audioTitle) {
            ChoiceList(title: "Audio Track", options: tracks.indices.map { ($0, PlayerModel.trackName(tracks[$0])) },
                       isSelected: { tracks[$0].isEnabled }) { model.select(audio: tracks[$0]) }
        }
        link("Volume Boost", value: model.volumeBoost == 0 ? "Off" : "+\(model.volumeBoost)%") {
            ChoiceList(title: "Volume Boost", options: AppSettings.boostChoices.map { ($0, $0 == 0 ? "Off" : "+\($0)%") },
                       isSelected: { $0 == model.volumeBoost }) { model.volumeBoost = $0 }
        }
        link("Night Mode", value: model.nightMode ? "On" : "Off") {
            ChoiceList(title: "Night Mode", options: [(true, "On"), (false, "Off")],
                       isSelected: { $0 == model.nightMode }, footer: "Softens loud scenes and lifts quiet dialogue.") {
                model.nightMode = $0
            }
        }
        link("AirPlay Sound", value: settings.airPlaySoundOnPhone ? "iPhone" : "TV") {
            ChoiceList(title: "AirPlay Sound", options: [(false, "TV"), (true, "iPhone / AirPods")],
                       isSelected: { $0 == settings.airPlaySoundOnPhone },
                       footer: "iPhone: the picture plays on the TV and the sound here (speaker, AirPods…). Test version: iOS may refuse it.") {
                model.setAirPlaySound(onPhone: $0)
            }
        }
        if settings.airPlaySoundOnPhone {
            delayRow("iPhone Sound Delay", value: $settings.phoneSoundDelayMs, step: 50)
            link("iPhone Sound Method", value: PhoneSoundMethod(rawValue: settings.phoneSoundMethod)?.name ?? "Auto") {
                ChoiceList(title: "iPhone Sound Method", options: [(-1, "Auto")] + PhoneSoundMethod.allCases.map { ($0.rawValue, $0.name) },
                           isSelected: { $0 == settings.phoneSoundMethod },
                           footer: "Auto tries 1, 2 and 3 and keeps the first that works.") { model.setPhoneSoundMethod($0) }
            }
        }
        delayRow("Audio Delay", value: $model.audioDelayMs, step: 50)
    }

    // MARK: Subtitles

    @ViewBuilder
    private var subtitleTab: some View {
        let _ = model.trackRevision
        let infos = model.subtitleInfos
        link("Subtitles", value: model.selectedSubtitleID == nil ? "Off" : model.selectedSubtitleName) {
            ChoiceList(title: "Subtitles",
                       options: [("", "Off")] + infos.map { ($0.subtitleID, PlayerModel.displayName($0)) },
                       isSelected: { $0.isEmpty ? model.selectedSubtitleID == nil : model.selectedSubtitleID == $0 }) { id in
                model.selectSubtitle(id: id.isEmpty ? nil : id)
            }
        }
        if model.canTranslate {
            link("Translate", value: model.translationProgress.map { "\(Int($0 * 100))%" } ?? "") {
                ChoiceList(title: "Translate Subtitles", options: PlayerModel.translationLanguages.map { ($0.code, $0.name) },
                           isSelected: { model.selectedSubtitleID == "translated-\($0)" },
                           footer: "Translated on this iPhone. The first time, iOS downloads the language.") {
                    model.translateSubtitles(to: $0)
                }
            }
        }
        action("Add from Files…", value: nil) {
            dismiss()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { model.showSubtitleImporter = true }
        }
        delayRow("Subtitle Delay", value: $model.subtitleDelayMs, step: 100)

        sectionTitle("Appearance")
        link("Font", value: settings.subFont.rawValue) {
            ChoiceList(title: "Font", options: SubtitleFont.allCases.map { ($0, $0.rawValue) },
                       isSelected: { $0 == settings.subFont }) { settings.subFont = $0 }
        }
        link("Size", value: settings.subSize.rawValue) {
            ChoiceList(title: "Size", options: SubtitleSize.allCases.map { ($0, $0.rawValue) },
                       isSelected: { $0 == settings.subSize }) { settings.subSize = $0 }
        }
        link("Color", value: settings.subColor.rawValue) {
            ChoiceList(title: "Color", options: SubtitleColor.allCases.map { ($0, $0.rawValue) },
                       isSelected: { $0 == settings.subColor }) { settings.subColor = $0 }
        }
        link("Style", value: settings.subStyle.rawValue) {
            ChoiceList(title: "Style", options: SubtitleStyle.allCases.map { ($0, $0.rawValue) },
                       isSelected: { $0 == settings.subStyle }) { settings.subStyle = $0 }
        }
        link("Bold", value: settings.subBold ? "On" : "Off") {
            ChoiceList(title: "Bold", options: [(true, "On"), (false, "Off")],
                       isSelected: { $0 == settings.subBold }) { settings.subBold = $0 }
        }
        HStack(spacing: 16) {
            Text("Position").font(.system(size: 18))
            Slider(value: $settings.subPosition, in: -0.02 ... 0.3)
        }
        .padding(.vertical, 14)
        separator
    }

    // MARK: Building blocks

    private var separator: some View { Divider().overlay(Color.white.opacity(0.12)) }

    private func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.top, 22)
            .padding(.bottom, 4)
    }

    private func rowLabel(_ title: String, value: String?, chevron: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(title).font(.system(size: 18)).foregroundStyle(.white)
                Spacer(minLength: 12)
                if let value, !value.isEmpty {
                    Text(value).font(.system(size: 17)).foregroundStyle(.secondary).lineLimit(1)
                }
                if chevron {
                    Image(systemName: "chevron.right").font(.system(size: 14, weight: .semibold)).foregroundStyle(.tertiary)
                }
            }
            .padding(.vertical, 16)
            .contentShape(Rectangle())
            separator
        }
    }

    private func link<Destination: View>(_ title: String, value: String, @ViewBuilder destination: @escaping () -> Destination) -> some View {
        NavigationLink { destination() } label: { rowLabel(title, value: value, chevron: true) }
            .buttonStyle(.plain)
    }

    private func action(_ title: String, value: String?, perform: @escaping () -> Void) -> some View {
        Button(action: perform) { rowLabel(title, value: value, chevron: false) }
            .buttonStyle(.plain)
    }

    private func delayRow(_ title: String, value: Binding<Int>, step: Int) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Text(title).font(.system(size: 18))
                Spacer()
                Button { value.wrappedValue -= step } label: { Image(systemName: "minus.circle.fill").font(.title2) }
                    .buttonStyle(.borderless)
                Text("\(value.wrappedValue) ms")
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .frame(minWidth: 76)
                    .onTapGesture(count: 2) { value.wrappedValue = 0 }
                Button { value.wrappedValue += step } label: { Image(systemName: "plus.circle.fill").font(.title2) }
                    .buttonStyle(.borderless)
            }
            .padding(.vertical, 12)
            separator
        }
    }

    private func speedText(_ v: Double) -> String { v == 1 ? "Normal" : String(format: "%gx", v) }
}

/// A plain list of choices with a checkmark (Infuse style), opened from an Advanced Options row.
private struct ChoiceList<Value>: View {
    let title: String
    let options: [(Value, String)]
    let isSelected: (Value) -> Bool
    var footer: String?
    let choose: (Value) -> Void
    @Environment(\.dismiss) private var dismiss

    init(title: String, options: [(Value, String)], isSelected: @escaping (Value) -> Bool, footer: String? = nil,
         choose: @escaping (Value) -> Void)
    {
        self.title = title
        self.options = options
        self.isSelected = isSelected
        self.footer = footer
        self.choose = choose
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(options.indices, id: \.self) { i in
                    Button {
                        choose(options[i].0)
                        dismiss()
                    } label: {
                        VStack(spacing: 0) {
                            HStack(spacing: 14) {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(.orange)
                                    .opacity(isSelected(options[i].0) ? 1 : 0)
                                    .frame(width: 22)
                                Text(options[i].1).font(.system(size: 18)).foregroundStyle(.white)
                                Spacer()
                            }
                            .padding(.vertical, 16)
                            .contentShape(Rectangle())
                            Divider().overlay(Color.white.opacity(0.12))
                        }
                    }
                    .buttonStyle(.plain)
                }
                if let footer {
                    Text(footer).font(.footnote).foregroundStyle(.secondary).padding(.top, 12)
                }
            }
            .padding(.horizontal, 28)
            .padding(.bottom, 40)
        }
        .background(Color.black.ignoresSafeArea())
        .navigationTitle(title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// Read-only rows (video information).
private struct InfoList: View {
    let rows: [(String, String)]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                ForEach(rows.indices, id: \.self) { i in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(rows[i].0).font(.system(size: 15)).foregroundStyle(.secondary)
                        Text(rows[i].1).font(.system(size: 17)).foregroundStyle(.white)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.vertical, 12)
                    Divider().overlay(Color.white.opacity(0.12))
                }
            }
            .padding(.horizontal, 28)
        }
        .background(Color.black.ignoresSafeArea())
        .navigationTitle("Video Info")
        .navigationBarTitleDisplayMode(.inline)
    }
}
