import SwiftUI

/// Infuse-style Settings tab.
struct SettingsView: View {
    @ObservedObject var updater: Updater
    @EnvironmentObject private var library: Library
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var thumbnails = ThumbnailCache.shared
    @State private var confirmClearProgress = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    UpdateBanner(updater: updater)
                    Button {
                        Task { await updater.check() }
                    } label: {
                        Label("Check for Updates", systemImage: "arrow.down.circle")
                    }
                    LabeledContent("Version", value: LibraryView.versionText.replacingOccurrences(of: "Fuad Player ", with: ""))
                } header: { Text("Fuad Player") }

                Section {
                    NavigationLink { PlaybackSettings() } label: { Label("Playback", systemImage: "playpause") }
                    NavigationLink { SubtitleSettings() } label: { Label("Subtitles", systemImage: "captions.bubble") }
                    NavigationLink { AudioSettings() } label: { Label("Audio", systemImage: "speaker.wave.2") }
                    NavigationLink { LanguageSettings() } label: { Label("Language", systemImage: "globe") }
                    NavigationLink { GeneralSettings() } label: { Label("General", systemImage: "slider.horizontal.3") }
                }

                Section {
                    LabeledContent("Videos", value: "\(library.items.count)")
                    LabeledContent("Library size", value: library.items.reduce(Int64(0)) { $0 + $1.size }.fileSizeText)
                    LabeledContent("Thumbnail cache", value: thumbnails.diskUsage.fileSizeText)
                    Button("Rebuild Thumbnails") { thumbnails.clear() }
                    Button("Clear Watch History", role: .destructive) { confirmClearProgress = true }
                } header: { Text("Library") } footer: {
                    Text("Videos live in Files › On My iPhone › Fuad Player. Copy folders there from a Mac, PC or iCloud Drive.")
                }
            }
            .navigationTitle("Settings")
            .tint(.orange)
            .confirmationDialog("Clear all resume positions and watched marks?", isPresented: $confirmClearProgress, titleVisibility: .visible) {
                Button("Clear", role: .destructive) {
                    for item in library.items { library.resetProgress(for: item) }
                }
            }
        }
    }
}

private struct PlaybackSettings: View {
    @ObservedObject private var s = AppSettings.shared

    var body: some View {
        Form {
            Section {
                Picker("Subtitles", selection: $s.subtitleMode) {
                    ForEach(AppSettings.SubtitleMode.allCases) { Text($0.rawValue).tag($0) }
                }
                Toggle("Gesture Control", isOn: $s.gestures)
                Picker("Skip Mode", selection: $s.skipMode) {
                    ForEach(AppSettings.SkipMode.allCases) { Text($0.rawValue).tag($0) }
                }
                Picker("Forward Skip", selection: $s.forwardSkip) {
                    ForEach(AppSettings.skipChoices, id: \.self) { Text("\($0) seconds").tag($0) }
                }
                Picker("Backward Skip", selection: $s.backwardSkip) {
                    ForEach(AppSettings.skipChoices, id: \.self) { Text("\($0) seconds").tag($0) }
                }
                Picker("Lock Screen Buttons", selection: $s.lockScreenEpisodes) {
                    Text("Previous / Next Episode").tag(true)
                    Text("Skip Seconds").tag(false)
                }
            } footer: {
                Text("Gestures: double-tap left/right to skip, double-tap the middle to change zoom, swipe sideways to seek, swipe up/down on the left for brightness and on the right for volume, pinch to zoom.")
            }

            Section {
                Toggle("Continuous Playback", isOn: $s.continuousPlayback)
                Toggle("Resume Playback", isOn: $s.resumePlayback)
                Toggle("Background Playback", isOn: $s.backgroundPlayback)
                Toggle("Picture in Picture on Home", isOn: $s.autoPiP)
                Toggle("Landscape Lock", isOn: $s.landscapeLock)
                Picker("Playback Speed", selection: $s.defaultSpeed) {
                    ForEach(AppSettings.speedChoices, id: \.self) { v in Text(v == 1 ? "Normal" : String(format: "%gx", v)).tag(v) }
                }
                Picker("Zoom Mode", selection: $s.defaultZoom) {
                    ForEach([ZoomMode.fit, .fill, .stretch]) { Text($0.rawValue).tag($0) }
                }
            }

            Section {
                Picker("Skip Intros", selection: $s.skipIntros) {
                    ForEach(AppSettings.SkipIntroMode.allCases) { Text($0.rawValue).tag($0) }
                }
                Picker("Skip Credits", selection: $s.skipCredits) {
                    ForEach(AppSettings.SkipIntroMode.allCases) { Text($0.rawValue).tag($0) }
                }
                Toggle("Live Previews", isOn: $s.livePreviews)
            } footer: {
                Text("Skip Intro / Recap / Credits use the file's chapters (Intro, Credits…) or, like Infuse, the free community databases TheIntroDB and IntroDB (found by the show info, asked once per episode). Auto (Delay) skips after 5 seconds; the ⏭ button at the top of the player turns auto-skip on or off for both. Live Previews show a picture while you scrub.")
            }
        }
        .navigationTitle("Playback")
    }
}

private struct SubtitleSettings: View {
    @ObservedObject private var s = AppSettings.shared

    var body: some View {
        Form {
            Section {
                ZStack {
                    LinearGradient(colors: [Color(red: 0.25, green: 0.3, blue: 0.4), Color(red: 0.1, green: 0.1, blue: 0.15)], startPoint: .top, endPoint: .bottom)
                    GeometryReader { geo in
                        SubtitlePreview(size: geo.size)
                    }
                }
                .frame(height: 170)
                .listRowInsets(EdgeInsets())
            }
            Section {
                Picker("Font", selection: $s.subFont) { ForEach(SubtitleFont.allCases) { Text($0.rawValue).tag($0) } }
                Picker("Size", selection: $s.subSize) { ForEach(SubtitleSize.allCases) { Text($0.rawValue).tag($0) } }
                Picker("Color", selection: $s.subColor) { ForEach(SubtitleColor.allCases) { Text($0.rawValue).tag($0) } }
                Picker("Style", selection: $s.subStyle) { ForEach(SubtitleStyle.allCases) { Text($0.rawValue).tag($0) } }
                Toggle("Bold", isOn: $s.subBold)
                VStack(alignment: .leading) {
                    Text("Position")
                    Slider(value: $s.subPosition, in: -0.02 ... 0.3)
                }
            }
        }
        .navigationTitle("Subtitles")
    }
}

private struct SubtitlePreview: View {
    let size: CGSize
    @ObservedObject private var s = AppSettings.shared

    var body: some View {
        let fontSize = max(14, min(size.width, size.height * 2.2) * s.subSize.heightFraction)
        VStack {
            Spacer()
            styled(Text("The night is dark and full of terrors.")
                .font(.system(size: fontSize, weight: s.subBold ? .bold : .semibold, design: s.subFont.design))
                .foregroundColor(s.subColor.color))
        }
        .padding(.bottom, 14 + CGFloat(s.subPosition) * 300)
        .frame(width: size.width, height: size.height)
    }

    @ViewBuilder
    private func styled(_ base: some View) -> some View {
        switch s.subStyle {
        case .shadow: base.shadow(color: .black.opacity(0.95), radius: 2, x: 1, y: 1)
        case .outline:
            base.shadow(color: .black, radius: 0, x: 1.2, y: 1.2)
                .shadow(color: .black, radius: 0, x: -1.2, y: -1.2)
        case .box: base.padding(.horizontal, 8).padding(.vertical, 3).background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
        case .none: base
        }
    }
}

private struct AudioSettings: View {
    @ObservedObject private var s = AppSettings.shared

    var body: some View {
        Form {
            Section {
                Picker("Volume Boost", selection: $s.defaultVolumeBoost) {
                    ForEach(AppSettings.boostChoices, id: \.self) { Text($0 == 0 ? "Disabled" : "+\($0)%").tag($0) }
                }
                Toggle("Night Mode", isOn: $s.nightMode)
            } footer: {
                Text("Volume Boost amplifies quiet files. Night Mode softens loud scenes so dialogue stays clear. Both can also be changed during playback from the gear menu.")
            }
            Section {
                Toggle("Dolby to TVs over AirPlay", isOn: $s.airPlayDolby)
            } footer: {
                Text("On: Dolby (AC3) sound goes to the TV as it is — original 5.1 and less work for the phone's battery. Macs always get stereo AAC. If a TV plays without sound, turn this off and start AirPlay again.")
            }
        }
        .navigationTitle("Audio")
    }
}

private struct LanguageSettings: View {
    @ObservedObject private var s = AppSettings.shared

    var body: some View {
        Form {
            Section {
                Picker("Audio", selection: $s.audioLanguage) {
                    ForEach(AppSettings.languages, id: \.code) { Text($0.name).tag($0.code) }
                }
                Picker("Subtitles", selection: $s.subtitleLanguage) {
                    ForEach(AppSettings.languages, id: \.code) { Text($0.name).tag($0.code) }
                }
            } footer: {
                Text("When a file has several audio or subtitle tracks, the one in this language is chosen automatically.")
            }
        }
        .navigationTitle("Language")
    }
}

private struct GeneralSettings: View {
    @ObservedObject private var s = AppSettings.shared

    var body: some View {
        Form {
            Section {
                Toggle("Show Filenames", isOn: $s.showFilenames)
                Toggle("Watched Indicators", isOn: $s.watchedIndicators)
                Toggle("Grid Layout in Files", isOn: $s.gridLayout)
            }
            Section {
                TextField("TMDB API Key", text: $s.tmdbKey)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.body.monospaced())
            } header: {
                Text("Show & Movie Info")
            } footer: {
                Text(s.tmdbKey.isEmpty
                     ? "Names, episode titles and artwork come from TVmaze and iTunes. Paste your TMDB API key (themoviedb.org › Settings › API) for the same info as Infuse: logos, cast, ratings. The key stays on this phone."
                     : "Info comes from TMDB. The key stays on this phone.")
            }
        }
        .navigationTitle("General")
    }
}
