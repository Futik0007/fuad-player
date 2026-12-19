import KSPlayer
import SwiftUI

// MARK: - Quick menu (gear button): Volume Boost, Speed, Audio, Subtitles, Advanced Options
// Infuse-style: five large rows (icon + title + value + ›), all visible without scrolling.
// Tapping a row opens its options inside the same panel; picking an option returns to the rows.

struct QuickMenu: View {
    @ObservedObject var model: PlayerModel
    /// Panel width and the height available above the bottom button group (set by PlayerControls).
    var width: CGFloat = 340
    var maxHeight: CGFloat = 300
    @State private var page: Section?

    enum Section { case boost, speed, audio, subtitles, translate }

    /// Five rows + four dividers + vertical padding always fit in `maxHeight` (no minimum that could
    /// push the last row out of the panel on a short landscape screen).
    private var rowHeight: CGFloat { max(30, min(54, (maxHeight - 18) / 5)) }
    private var panelHeight: CGFloat { rowHeight * 5 + 18 }
    private let corner: CGFloat = 30

    var body: some View {
        let _ = model.trackRevision
        ZStack(alignment: .top) {
            if let page {
                detail(page)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            } else {
                mainRows
                    .transition(.move(edge: .leading).combined(with: .opacity))
            }
        }
        .frame(width: width, height: panelHeight, alignment: .top)
        .clipShape(RoundedRectangle(cornerRadius: corner, style: .continuous))
        .foregroundStyle(.white)
        .glassPanel(cornerRadius: corner)
    }

    // MARK: Rows

    private var mainRows: some View {
        VStack(spacing: 0) {
            navRow(.boost, icon: "speaker.wave.3.fill", title: "Volume Boost", value: model.volumeBoostText)
            divider
            navRow(.speed, icon: "gauge.with.dots.needle.67percent", title: "Playback Speed", value: speedText(model.speed))
            divider
            navRow(.audio, icon: "waveform", title: "Audio",
                   value: model.currentAudioTrack.map(PlayerModel.trackName) ?? "None")
            divider
            navRow(.subtitles, icon: "captions.bubble", title: "Subtitles", value: model.selectedSubtitleName)
            divider
            Button {
                model.panel = nil
                model.showAdvanced = true
            } label: {
                rowLabel(icon: "gearshape", title: "Advanced Options", value: nil)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 7)
    }

    private func navRow(_ section: Section, icon: String, title: String, value: String?) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.22)) { page = section }
        } label: {
            rowLabel(icon: icon, title: title, value: value)
        }
    }

    private func rowLabel(icon: String, title: String, value: String?) -> some View {
        HStack(spacing: 14) {
            Image(systemName: icon)
                .font(.system(size: 19, weight: .regular))
                .frame(width: 26)
            Text(title)
                .font(.system(size: 17, weight: .medium))
                .lineLimit(1)
                .layoutPriority(1)
            Spacer(minLength: 8)
            if let value {
                Text(value)
                    .font(.system(size: 15))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Image(systemName: "chevron.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white.opacity(0.45))
        }
        .frame(height: rowHeight)
        .contentShape(Rectangle())
    }

    // MARK: Option pages

    private func title(_ section: Section) -> String {
        switch section {
        case .boost: return "Volume Boost"
        case .speed: return "Playback Speed"
        case .audio: return "Audio"
        case .subtitles: return "Subtitles"
        case .translate: return "Translate Subtitles"
        }
    }

    private func detail(_ section: Section) -> some View {
        VStack(spacing: 0) {
            Button {
                withAnimation(.easeInOut(duration: 0.22)) { page = nil }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 26)
                    Text(title(section)).font(.system(size: 17, weight: .semibold))
                    Spacer()
                }
                .frame(height: rowHeight)
                .contentShape(Rectangle())
            }
            divider
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) { options(section) }
                    .padding(.vertical, 4)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 7)
    }

    @ViewBuilder
    private func options(_ section: Section) -> some View {
        switch section {
        case .boost:
            ForEach(AppSettings.boostChoices, id: \.self) { value in
                option(value == 0 ? "Disabled" : "+\(value)%", selected: model.volumeBoost == value) {
                    model.volumeBoost = value
                }
            }
        case .speed:
            ForEach(AppSettings.speedChoices, id: \.self) { value in
                option(speedText(value), selected: abs(model.speed - value) < 0.01) { model.speed = value }
            }
        case .audio:
            let tracks = model.audioTracks
            if tracks.isEmpty {
                Text("No audio tracks").font(.subheadline).foregroundStyle(.secondary).padding(.vertical, 10)
            }
            ForEach(tracks.indices, id: \.self) { i in
                option(PlayerModel.trackName(tracks[i]), selected: tracks[i].isEnabled) {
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
                       selected: false, icon: "character.bubble", returns: false) {
                    withAnimation(.easeInOut(duration: 0.22)) { page = .translate }
                }
            }
            option("Add from Files…", selected: false, icon: "plus", returns: false) {
                model.panel = nil
                model.showSubtitleImporter = true
            }
        case .translate:
            Text("Translated on this iPhone. The first time, iOS downloads the language.")
                .font(.footnote).foregroundStyle(.white.opacity(0.6)).padding(.vertical, 6)
            ForEach(PlayerModel.translationLanguages, id: \.code) { language in
                option(language.name, selected: model.selectedSubtitleID == "translated-\(language.code)") {
                    model.translateSubtitles(to: language.code)
                }
            }
        }
    }

    private var divider: some View { Divider().overlay(.white.opacity(0.15)) }

    private func speedText(_ v: Double) -> String {
        v == 1 ? "Normal" : String(format: "%gx", v)
    }

    private func option(_ title: String, selected: Bool, icon: String? = nil, returns: Bool = true,
                        action: @escaping () -> Void) -> some View {
        Button {
            action()
            if returns {
                withAnimation(.easeInOut(duration: 0.22).delay(0.12)) { page = nil }
            }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon ?? "checkmark")
                    .font(.system(size: 14, weight: .bold))
                    .opacity(selected || icon != nil ? 1 : 0)
                    .frame(width: 26)
                Text(title).font(.system(size: 16)).lineLimit(2).multilineTextAlignment(.leading)
                Spacer()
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

    enum Tab: String, CaseIterable, Identifiable {
        case video = "Video", audio = "Audio", subtitles = "Subtitles", more = "More"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .video: return "video"
            case .audio: return "speaker.wave.2"
            case .subtitles: return "captions.bubble"
            case .more: return "ellipsis.circle"
            }
        }
    }

    var body: some View {
        NavigationStack {
            Form {
                switch tab {
                case .video: videoSection
                case .audio: audioSection
                case .subtitles: subtitleSection
                case .more: moreSection
                }
            }
            .navigationTitle(tab.rawValue)
            .navigationBarTitleDisplayMode(.inline)
            .safeAreaInset(edge: .bottom) {
                Picker("", selection: $tab) {
                    ForEach(Tab.allCases) { Label($0.rawValue, systemImage: $0.icon).tag($0) }
                }
                .pickerStyle(.segmented)
                .padding(.horizontal, 40)
                .padding(.vertical, 8)
                .background(.bar)
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: { Image(systemName: "xmark.circle.fill").font(.title3) }
                        .foregroundStyle(.secondary)
                }
            }
        }
        .preferredColorScheme(.dark)
        .tint(.orange)
    }

    // MARK: Video

    @ViewBuilder
    private var videoSection: some View {
        Section {
            HStack {
                Image(systemName: "sun.min")
                Slider(value: $model.brightness, in: 0 ... 1)
                Image(systemName: "sun.max.fill")
            }
        } header: { Text("Brightness") }

        Section {
            Picker("Zoom Mode", selection: $model.zoomMode) {
                ForEach(ZoomMode.allCases) { Text($0.rawValue).tag($0) }
            }
            if model.zoomMode == .zoom {
                HStack {
                    Text("Zoom")
                    Slider(value: $model.customZoom, in: 1 ... 3)
                    Text("\(Int(model.customZoom * 100))%").monospacedDigit().foregroundStyle(.secondary)
                }
            }
            Picker("Aspect Ratio", selection: $model.aspect) {
                ForEach(AspectOverride.allCases) { Text($0.rawValue).tag($0) }
            }
            Picker("Playback Speed", selection: $model.speed) {
                ForEach(AppSettings.speedChoices, id: \.self) { v in
                    Text(v == 1 ? "Normal" : String(format: "%gx", v)).tag(v)
                }
            }
        }

        if !model.chapters.isEmpty {
            Section {
                ForEach(Array(model.chapters.enumerated()), id: \.offset) { index, chapter in
                    Button {
                        model.seek(to: chapter.start)
                        dismiss()
                    } label: {
                        HStack {
                            Image(systemName: "checkmark").opacity(model.currentChapterIndex == index ? 1 : 0).foregroundStyle(.orange)
                            Text(chapter.title.isEmpty ? "Chapter \(index + 1)" : chapter.title).foregroundStyle(.primary)
                            Spacer()
                            Text(chapter.start.clockText).monospacedDigit().foregroundStyle(.secondary)
                        }
                    }
                }
            } header: { Text("Chapters") }
        }

        Section {
            let info = model.videoInfo
            ForEach(info.indices, id: \.self) { i in
                LabeledContent(info[i].0) { Text(info[i].1).multilineTextAlignment(.trailing).font(.footnote) }
            }
        } header: { Text("Info") }
    }

    // MARK: More

    @ViewBuilder
    private var moreSection: some View {
        Section {
            Toggle(isOn: $model.nightMode) { Label("Night Mode", systemImage: "moon.stars") }
        } footer: { Text("Softens loud scenes and lifts quiet dialogue.") }

        Section {
            Menu {
                Button("Off") { model.setSleep(minutes: nil) }
                ForEach(PlayerModel.sleepChoices, id: \.self) { m in
                    Button("\(m) minutes") { model.setSleep(minutes: m) }
                }
                Button("End of Video") { model.setSleepAtEnd() }
            } label: {
                LabeledContent { Text(model.sleepText).foregroundStyle(.secondary) } label: {
                    Label("Sleep Timer", systemImage: "moon.zzz").foregroundStyle(.primary)
                }
            }
            Picker(selection: $model.loopMode) {
                ForEach(PlayerModel.LoopMode.allCases) { Text($0.rawValue).tag($0) }
            } label: { Label("Repeat", systemImage: "repeat") }
            Button { model.cycleABRepeat() } label: {
                LabeledContent { Text(model.abText).foregroundStyle(.secondary) } label: {
                    Label("A-B Repeat", systemImage: "point.topleft.down.to.point.bottomright.curvepath").foregroundStyle(.primary)
                }
            }
        }

        Section {
            Button {
                dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { model.takeScreenshot() }
            } label: { Label("Screenshot", systemImage: "camera").foregroundStyle(.primary) }
            Toggle(isOn: $model.showStats) { Label("Playback Info", systemImage: "info.circle") }
        }
    }

    // MARK: Audio

    @ViewBuilder
    private var audioSection: some View {
        let _ = model.trackRevision
        let tracks = model.audioTracks
        Section {
            if tracks.isEmpty { Text("No audio tracks").foregroundStyle(.secondary) }
            ForEach(tracks.indices, id: \.self) { i in
                Button { model.select(audio: tracks[i]) } label: {
                    HStack {
                        Image(systemName: "checkmark").opacity(tracks[i].isEnabled ? 1 : 0).foregroundStyle(.orange)
                        Text(PlayerModel.trackName(tracks[i])).foregroundStyle(.primary)
                    }
                }
            }
        } header: { Text("Audio Tracks") }

        Section {
            Picker("Volume Boost", selection: $model.volumeBoost) {
                ForEach(AppSettings.boostChoices, id: \.self) { Text($0 == 0 ? "Disabled" : "+\($0)%").tag($0) }
            }
            delayRow(title: "Audio Delay", value: $model.audioDelayMs, step: 50)
        } footer: {
            Text("Positive delay plays the sound later, negative earlier.")
        }
    }

    // MARK: Subtitles

    @ViewBuilder
    private var subtitleSection: some View {
        let _ = model.trackRevision
        Section {
            Button { model.selectSubtitle(id: nil) } label: {
                HStack {
                    Image(systemName: "checkmark").opacity(model.selectedSubtitleID == nil ? 1 : 0).foregroundStyle(.orange)
                    Text("Off").foregroundStyle(.primary)
                }
            }
            ForEach(model.subtitleInfos.map { $0.subtitleID }, id: \.self) { id in
                if let info = model.subtitleInfos.first(where: { $0.subtitleID == id }) {
                    Button { model.selectSubtitle(id: id) } label: {
                        HStack {
                            Image(systemName: "checkmark").opacity(model.selectedSubtitleID == id ? 1 : 0).foregroundStyle(.orange)
                            Text(PlayerModel.displayName(info)).foregroundStyle(.primary)
                        }
                    }
                }
            }
            Button {
                dismiss()
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { model.showSubtitleImporter = true }
            } label: {
                Label("Add Subtitle from Files…", systemImage: "plus")
            }
        } header: { Text("Subtitles") }

        Section {
            delayRow(title: "Subtitle Delay", value: $model.subtitleDelayMs, step: 100)
        } footer: {
            Text("Positive delay shows subtitles later, negative earlier.")
        }

        Section {
            Picker("Font", selection: $settings.subFont) {
                ForEach(SubtitleFont.allCases) { Text($0.rawValue).tag($0) }
            }
            Picker("Size", selection: $settings.subSize) {
                ForEach(SubtitleSize.allCases) { Text($0.rawValue).tag($0) }
            }
            Picker("Color", selection: $settings.subColor) {
                ForEach(SubtitleColor.allCases) { c in
                    Label { Text(c.rawValue) } icon: { Circle().fill(c.color).frame(width: 14, height: 14) }.tag(c)
                }
            }
            Picker("Style", selection: $settings.subStyle) {
                ForEach(SubtitleStyle.allCases) { Text($0.rawValue).tag($0) }
            }
            Toggle("Bold", isOn: $settings.subBold)
            VStack(alignment: .leading) {
                Text("Position")
                Slider(value: $settings.subPosition, in: -0.02 ... 0.3)
            }
        } header: { Text("Appearance") }
    }

    private func delayRow(title: String, value: Binding<Int>, step: Int) -> some View {
        HStack {
            Text(title)
            Spacer()
            Button { value.wrappedValue -= step } label: { Image(systemName: "minus.circle.fill").font(.title2) }
                .buttonStyle(.borderless)
            Text("\(value.wrappedValue) ms")
                .monospacedDigit()
                .frame(minWidth: 70)
                .onTapGesture(count: 2) { value.wrappedValue = 0 }
            Button { value.wrappedValue += step } label: { Image(systemName: "plus.circle.fill").font(.title2) }
                .buttonStyle(.borderless)
        }
    }
}
