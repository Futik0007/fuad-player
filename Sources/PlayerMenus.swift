import KSPlayer
import SwiftUI

// MARK: - Quick menu (gear button): Volume Boost, Speed, Audio, Subtitles, Advanced Options

struct QuickMenu: View {
    @ObservedObject var model: PlayerModel
    @State private var expanded: Section?

    enum Section { case boost, speed, audio, subtitles, sleep, loop }

    var body: some View {
        let _ = model.trackRevision
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                row(.boost, icon: "speaker.wave.3.fill", title: "Volume Boost", value: model.volumeBoostText) {
                    ForEach(AppSettings.boostChoices, id: \.self) { value in
                        option(value == 0 ? "Disabled" : "+\(value)%", selected: model.volumeBoost == value) {
                            model.volumeBoost = value
                        }
                    }
                }
                divider
                row(.speed, icon: "gauge.with.dots.needle.67percent", title: "Playback Speed", value: speedText(model.speed)) {
                    ForEach(AppSettings.speedChoices, id: \.self) { value in
                        option(speedText(value), selected: abs(model.speed - value) < 0.01) { model.speed = value }
                    }
                }
                divider
                let tracks = model.audioTracks
                row(.audio, icon: "waveform", title: model.currentAudioTrack.map(PlayerModel.trackName) ?? "Audio",
                    value: tracks.count > 1 ? "\(tracks.count) tracks" : nil) {
                    if tracks.isEmpty {
                        Text("No audio tracks").font(.subheadline).foregroundStyle(.secondary).padding(.vertical, 6)
                    }
                    ForEach(tracks.indices, id: \.self) { i in
                        option(PlayerModel.trackName(tracks[i]), selected: tracks[i].isEnabled) {
                            model.select(audio: tracks[i])
                        }
                    }
                }
                divider
                row(.subtitles, icon: "captions.bubble", title: model.selectedSubtitleName, value: nil) {
                    option("Off", selected: model.selectedSubtitleID == nil) { model.selectSubtitle(id: nil) }
                    ForEach(model.subtitleInfos.map { $0.subtitleID }, id: \.self) { id in
                        if let info = model.subtitleInfos.first(where: { $0.subtitleID == id }) {
                            option(PlayerModel.displayName(info), selected: model.selectedSubtitleID == id) {
                                model.selectSubtitle(id: id)
                            }
                        }
                    }
                    option("Add from Files…", selected: false, icon: "plus") {
                        model.panel = nil
                        model.showSubtitleImporter = true
                    }
                }
                divider
                plainRow(icon: model.nightMode ? "moon.stars.fill" : "moon.stars", title: "Night Mode",
                         value: model.nightMode ? "On" : "Off") {
                    model.nightMode.toggle()
                    model.showToast(model.nightMode ? "Night Mode on: loud scenes are softened" : "Night Mode off")
                }
                divider
                row(.sleep, icon: "moon.zzz", title: "Sleep Timer", value: model.sleepText) {
                    option("Off", selected: model.sleepDeadline == nil && !model.sleepAtEnd) { model.setSleep(minutes: nil) }
                    ForEach(PlayerModel.sleepChoices, id: \.self) { m in
                        option("\(m) minutes", selected: false) { model.setSleep(minutes: m) }
                    }
                    option("End of Video", selected: model.sleepAtEnd) { model.setSleepAtEnd() }
                }
                divider
                row(.loop, icon: model.loopMode.icon, title: "Repeat", value: model.loopMode.rawValue) {
                    ForEach(PlayerModel.LoopMode.allCases) { mode in
                        option(mode.rawValue, selected: model.loopMode == mode) { model.loopMode = mode }
                    }
                }
                divider
                plainRow(icon: "point.topleft.down.to.point.bottomright.curvepath", title: "A-B Repeat", value: model.abText) {
                    model.cycleABRepeat()
                }
                divider
                plainRow(icon: "camera", title: "Screenshot", value: nil) {
                    model.panel = nil
                    model.takeScreenshot()
                }
                divider
                plainRow(icon: "info.circle", title: "Playback Info", value: model.showStats ? "On" : "Off") {
                    model.showStats.toggle()
                    model.panel = nil
                }
                divider
                Button {
                    model.panel = nil
                    model.showAdvanced = true
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "gearshape").frame(width: 22)
                        Text("Advanced Options")
                        Spacer()
                        Image(systemName: "chevron.right").font(.caption.weight(.bold)).foregroundStyle(.white.opacity(0.5))
                    }
                    .padding(.vertical, 12)
                    .contentShape(Rectangle())
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
        }
        .frame(width: 310, height: 270)
        .foregroundStyle(.white)
        .glassPanel(cornerRadius: 24)
    }

    private var divider: some View { Divider().overlay(.white.opacity(0.15)) }

    private func speedText(_ v: Double) -> String {
        v == 1 ? "Normal" : String(format: "%gx", v)
    }

    @ViewBuilder
    private func row<Options: View>(_ section: Section, icon: String, title: String, value: String?, @ViewBuilder options: () -> Options) -> some View {
        Button {
            withAnimation(.easeInOut(duration: 0.2)) { expanded = expanded == section ? nil : section }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon).frame(width: 22)
                Text(title).lineLimit(2).multilineTextAlignment(.leading)
                Spacer(minLength: 8)
                if let value { Text(value).foregroundStyle(.white.opacity(0.6)).lineLimit(1) }
                Image(systemName: "chevron.down")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white.opacity(0.5))
                    .rotationEffect(.degrees(expanded == section ? 180 : 0))
            }
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        if expanded == section {
            VStack(alignment: .leading, spacing: 0) { options() }
                .padding(.leading, 34)
                .padding(.bottom, 6)
        }
    }

    private func plainRow(icon: String, title: String, value: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                Image(systemName: icon).frame(width: 22)
                Text(title)
                Spacer(minLength: 8)
                if let value { Text(value).foregroundStyle(.white.opacity(0.6)).lineLimit(1).font(.subheadline) }
            }
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
    }

    private func option(_ title: String, selected: Bool, icon: String? = nil, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon ?? "checkmark")
                    .font(.caption.weight(.bold))
                    .opacity(selected || icon != nil ? 1 : 0)
                    .frame(width: 14)
                Text(title).font(.subheadline).lineLimit(2).multilineTextAlignment(.leading)
                Spacer()
            }
            .padding(.vertical, 7)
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
                                    Text("\(index + 1). \(entry.media.short)").font(.subheadline.weight(.semibold)).lineLimit(2)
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
        case video = "Video", audio = "Audio", subtitles = "Subtitles"
        var id: String { rawValue }
        var icon: String {
            switch self {
            case .video: return "video"
            case .audio: return "speaker.wave.2"
            case .subtitles: return "captions.bubble"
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
