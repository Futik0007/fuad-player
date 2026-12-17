import AVFoundation
import AVKit
import KSPlayer
import MediaPlayer
import SwiftUI
import UniformTypeIdentifiers

/// Full-screen player with an Infuse-style interface on top of KSPlayer.
struct PlayerScreen: View {
    @StateObject private var model: PlayerModel
    @ObservedObject private var settings = AppSettings.shared
    @StateObject private var volume = VolumeObserver()
    @Environment(\.dismiss) private var dismiss

    // Gestures
    @State private var dragMode: DragMode = .none
    @State private var dragStartValue: Double = 0
    @State private var seekTarget: Double = 0
    @State private var hud: HUD?
    @State private var pinchBase: CGFloat = 1
    @State private var originalBrightness: CGFloat = UIScreen.main.brightness

    init(item: VideoItem, library: Library) {
        _model = StateObject(wrappedValue: PlayerModel(item: item, library: library))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            GeometryReader { geo in
                videoLayer(size: geo.size)
            }
            .ignoresSafeArea()

            GeometryReader { geo in
                SubtitleOverlay(subtitles: model.coordinator.subtitleModel, settings: settings, size: geo.size,
                                lift: model.controlsVisible ? geo.size.height * 0.12 : 0)
            }
            .ignoresSafeArea()
            .animation(.easeOut(duration: 0.2), value: model.controlsVisible)

            GeometryReader { geo in
                gestureLayer(size: geo.size)
            }
            .ignoresSafeArea()

            if model.controlsVisible {
                LinearGradient(colors: [.black.opacity(0.55), .clear, .clear, .black.opacity(0.65)], startPoint: .top, endPoint: .bottom)
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .transition(.opacity)
                PlayerControls(model: model, volume: volume)
                    .transition(.opacity)
            }

            if model.isBuffering, model.errorText == nil, !model.isScrubbing {
                ProgressView()
                    .controlSize(.large)
                    .tint(.white)
                    .allowsHitTesting(false)
                    .opacity(model.controlsVisible && !model.isPlaying ? 0 : 1)
            }

            if let error = model.errorText {
                VStack(spacing: 12) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.largeTitle)
                    Text(error).multilineTextAlignment(.center)
                }
                .foregroundStyle(.white)
                .padding(24)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
            }

            SkipAndUpNextOverlay(model: model)

            if let hud {
                HUDView(hud: hud, preview: hud.previewTime.flatMap { model.thumbnail(at: $0) })
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .environment(\.colorScheme, .dark)
        .tint(.white)
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .background(VolumeViewHost().frame(width: 1, height: 1).opacity(0.01))
        .sheet(isPresented: $model.showAdvanced, onDismiss: { model.scheduleHide() }) {
            AdvancedOptionsView(model: model)
        }
        .fileImporter(isPresented: $model.showSubtitleImporter, allowedContentTypes: Self.subtitleTypes, allowsMultipleSelection: true) { result in
            if case let .success(urls) = result { model.addSubtitleFiles(urls) }
        }
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
            originalBrightness = UIScreen.main.brightness
            model.onClose = { dismiss() }
            if settings.landscapeLock { Orientation.lock(.landscape) }
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            model.saveProgress()
            UIScreen.main.brightness = originalBrightness
            if settings.landscapeLock {
                Orientation.lock(.portrait)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) {
                    AppDelegate.orientationMask = .allButUpsideDown
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            model.saveProgress()
        }
    }

    static let subtitleTypes: [UTType] = {
        var types: [UTType] = []
        for ext in Library.subtitleExtensions {
            if let t = UTType(filenameExtension: ext) { types.append(t) }
        }
        types.append(.plainText)
        return types
    }()

    // MARK: - Video

    private func videoLayer(size: CGSize) -> some View {
        let frame = model.videoFrame(in: size)
        return KSVideoPlayer(coordinator: model.coordinator, url: model.item.url, options: model.options)
            .onStateChanged { layer, state in
                model.stateChanged(layer, state)
            }
            .onFinish { _, error in
                model.finished(error: error)
            }
            .frame(width: frame.width, height: frame.height)
            .scaleEffect(model.zoomMode == .zoom ? model.customZoom : 1)
            .frame(width: size.width, height: size.height)
            .clipped()
            .allowsHitTesting(false)
    }

    // MARK: - Gestures

    private enum DragMode { case none, ignored, seek, brightness, volume }

    private func gestureLayer(size: CGSize) -> some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(
                SpatialTapGesture(count: 2)
                    .onEnded { value in doubleTap(at: value.location, size: size) }
                    .exclusively(before: SpatialTapGesture(count: 1).onEnded { _ in model.toggleControls() })
            )
            .simultaneousGesture(
                DragGesture(minimumDistance: 18, coordinateSpace: .local)
                    .onChanged { dragChanged($0, size: size) }
                    .onEnded { _ in dragEnded() }
            )
            .simultaneousGesture(
                MagnificationGesture()
                    .onChanged { scale in pinchChanged(scale) }
                    .onEnded { scale in pinchEnded(scale) }
            )
    }

    private func doubleTap(at point: CGPoint, size: CGSize) {
        guard settings.gestures else { return model.toggleControls() }
        let third = size.width / 3
        if point.x < third {
            model.skipBackward()
            flash(HUD(icon: model.backwardIcon, title: settings.skipMode == .time ? "−\(settings.backwardSkip) s" : "Previous"))
        } else if point.x > third * 2 {
            model.skipForward()
            flash(HUD(icon: model.forwardIcon, title: settings.skipMode == .time ? "+\(settings.forwardSkip) s" : "Next"))
        } else {
            model.cycleZoom()
            flash(HUD(icon: model.zoomMode.icon, title: model.zoomMode.rawValue))
        }
    }

    private func dragChanged(_ value: DragGesture.Value, size: CGSize) {
        guard settings.gestures, model.panel == nil else { return }
        if dragMode == .none {
            let dx = value.translation.width, dy = value.translation.height
            if abs(dx) > abs(dy) {
                guard model.duration > 0 else { dragMode = .ignored; return }
                dragMode = .seek
                dragStartValue = model.currentTime
                model.isScrubbing = true
            } else if value.startLocation.x < size.width / 2 {
                dragMode = .brightness
                dragStartValue = Double(UIScreen.main.brightness)
            } else {
                dragMode = .volume
                dragStartValue = Double(AVAudioSession.sharedInstance().outputVolume)
            }
        }
        switch dragMode {
        case .seek:
            // A full swipe across the screen covers ~3 minutes, with finer control near the start.
            let fraction = Double(value.translation.width / max(size.width, 1))
            let delta = fraction * 180 * (abs(fraction) < 0.15 ? 0.5 : 1)
            seekTarget = min(max(0, dragStartValue + delta), max(0, model.duration - 1))
            model.scrubTime = seekTarget
            let sign = seekTarget >= dragStartValue ? "+" : "−"
            hud = HUD(icon: seekTarget >= dragStartValue ? "goforward" : "gobackward",
                      title: "\(seekTarget.clockText) / \(model.duration.clockText)",
                      subtitle: "\(sign)\(abs(seekTarget - dragStartValue).clockText)",
                      previewTime: seekTarget)
        case .brightness:
            let level = clamp(dragStartValue - Double(value.translation.height) / Double(size.height) * 1.3)
            model.brightness = level
            hud = HUD(icon: "sun.max.fill", title: "Brightness", level: level)
        case .volume:
            let level = clamp(dragStartValue - Double(value.translation.height) / Double(size.height) * 1.3)
            SystemVolume.set(Float(level))
            hud = HUD(icon: level == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill", title: "Volume", level: level)
        default:
            break
        }
    }

    private func dragEnded() {
        if dragMode == .seek {
            model.seek(to: seekTarget)
            model.isScrubbing = false
        }
        dragMode = .none
        withAnimation(.easeOut(duration: 0.25).delay(0.35)) { hud = nil }
    }

    private func pinchChanged(_ scale: CGFloat) {
        guard settings.gestures else { return }
        if model.zoomMode != .zoom {
            pinchBase = model.zoomMode == .fill ? 1.25 : 1
            model.zoomMode = .zoom
        }
        model.customZoom = min(3, max(1, pinchBase * scale))
        hud = HUD(icon: "plus.magnifyingglass", title: "\(Int(model.customZoom * 100))%")
    }

    private func pinchEnded(_: CGFloat) {
        if model.customZoom < 1.05 {
            model.zoomMode = .fit
            model.customZoom = 1
        }
        pinchBase = model.customZoom
        withAnimation(.easeOut(duration: 0.25).delay(0.35)) { hud = nil }
    }

    private func flash(_ value: HUD) {
        hud = value
        let shown = value
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) {
            if hud == shown { withAnimation(.easeOut(duration: 0.25)) { hud = nil } }
        }
    }

    private func clamp(_ v: Double) -> Double { min(1, max(0, v)) }
}

// MARK: - Controls overlay

private struct PlayerControls: View {
    @ObservedObject var model: PlayerModel
    @ObservedObject var volume: VolumeObserver
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        VStack(spacing: 0) {
            topBar
            Spacer(minLength: 0)
            centerControls
            Spacer(minLength: 0)
            bottomBar
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .overlay(alignment: .bottomTrailing) {
            if let panel = model.panel {
                Group {
                    switch panel {
                    case .quickMenu: QuickMenu(model: model)
                    case .episodes: EpisodesPanel(model: model)
                    }
                }
                .padding(.trailing, 16)
                .padding(.bottom, 96)
                .transition(.scale(scale: 0.9, anchor: .bottomTrailing).combined(with: .opacity))
            }
        }
    }

    private var topBar: some View {
        HStack(alignment: .top, spacing: 10) {
            CircleButton(icon: "xmark") { model.close() }
            GlassGroup {
                IconButton(icon: model.zoomMode.icon) { model.cycleZoom() }
                IconButton(icon: "pip.enter") { model.togglePiP() }
            }
            Spacer()
            VolumePill(volume: volume, boost: model.volumeBoost)
        }
    }

    private var centerControls: some View {
        HStack(spacing: 56) {
            Button { model.skipBackward() } label: {
                Image(systemName: model.backwardIcon).font(.system(size: 30, weight: .medium))
            }
            Button { model.togglePlay() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 44, weight: .bold))
                    .frame(width: 64, height: 64)
            }
            Button { model.skipForward() } label: {
                Image(systemName: model.forwardIcon).font(.system(size: 30, weight: .medium))
            }
        }
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.4), radius: 4)
    }

    private var bottomBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .bottom) {
                VStack(alignment: .leading, spacing: 2) {
                    if let sub = subtitleLine {
                        Text(sub).font(.caption.weight(.semibold)).foregroundStyle(.white.opacity(0.8))
                    }
                    Text(model.item.title)
                        .font(.title3.weight(.bold))
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
                Spacer(minLength: 12)
                GlassGroup {
                    IconButton(icon: "gearshape.fill") { togglePanel(.quickMenu) }
                    AirPlayButton().frame(width: 40, height: 36)
                    if model.playlist.count > 1 {
                        IconButton(icon: "list.bullet.rectangle") { togglePanel(.episodes) }
                    }
                }
            }
            Scrubber(model: model)
        }
    }

    private var subtitleLine: String? {
        var parts: [String] = []
        if model.playlist.count > 1, let i = model.playlist.firstIndex(of: model.item) {
            parts.append("\(i + 1) of \(model.playlist.count)")
        }
        if let i = model.currentChapterIndex, model.chapters.count > 1 {
            let title = model.chapters[i].title
            parts.append(title.isEmpty ? "Chapter \(i + 1)" : title)
        }
        if !model.item.folder.isEmpty { parts.insert(model.item.folder, at: 0) }
        return parts.isEmpty ? nil : parts.joined(separator: " • ")
    }

    private func togglePanel(_ panel: PlayerModel.Panel) {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
            model.panel = model.panel == panel ? nil : panel
        }
        if model.panel == nil { model.scheduleHide() } else { model.showControls(autoHide: false) }
    }
}

// MARK: - Scrubber with live preview

private struct Scrubber: View {
    @ObservedObject var model: PlayerModel
    @State private var dragging = false

    var body: some View {
        VStack(spacing: 4) {
            GeometryReader { geo in
                let width = geo.size.width
                let shown = model.isScrubbing ? model.scrubTime : model.currentTime
                let fraction = model.duration > 0 ? CGFloat(shown / model.duration) : 0
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.25)).frame(height: dragging ? 8 : 5)
                    // Chapter ticks
                    ForEach(Array(model.chapters.enumerated()), id: \.offset) { _, chapter in
                        if model.duration > 0, chapter.start > 1 {
                            Rectangle().fill(.black.opacity(0.6))
                                .frame(width: 2, height: dragging ? 8 : 5)
                                .offset(x: width * CGFloat(chapter.start / model.duration) - 1)
                        }
                    }
                    Capsule().fill(.white).frame(width: max(0, width * fraction), height: dragging ? 8 : 5)
                    Circle().fill(.white).frame(width: dragging ? 20 : 13, height: dragging ? 20 : 13)
                        .offset(x: width * fraction - (dragging ? 10 : 6.5))
                        .shadow(radius: 2)
                }
                .frame(height: 24)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            if !dragging {
                                dragging = true
                                model.isScrubbing = true
                                model.showControls(autoHide: false)
                            }
                            let f = min(1, max(0, value.location.x / max(width, 1)))
                            model.scrubTime = Double(f) * model.duration
                        }
                        .onEnded { _ in
                            dragging = false
                            model.seek(to: model.scrubTime)
                            model.isScrubbing = false
                            model.scheduleHide()
                        }
                )
                .overlay(alignment: .bottomLeading) {
                    if dragging {
                        let x = min(max(width * fraction - 80, 0), max(0, width - 160))
                        ScrubPreview(image: model.thumbnail(at: model.scrubTime), time: model.scrubTime)
                            .offset(x: x, y: -34)
                            .allowsHitTesting(false)
                    }
                }
            }
            .frame(height: 24)
            HStack {
                Text((model.isScrubbing ? model.scrubTime : model.currentTime).clockText)
                Spacer()
                Text("−" + max(0, model.duration - (model.isScrubbing ? model.scrubTime : model.currentTime)).clockText)
            }
            .font(.caption.monospacedDigit().weight(.medium))
            .foregroundStyle(.white.opacity(0.85))
        }
    }
}

private struct ScrubPreview: View {
    let image: UIImage?
    let time: Double

    var body: some View {
        VStack(spacing: 4) {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 160, height: 90)
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(.white.opacity(0.8), lineWidth: 1.5))
            }
            Text(time.clockText)
                .font(.caption.monospacedDigit().weight(.semibold))
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(.black.opacity(0.6), in: Capsule())
        }
        .frame(width: 160)
        .alignmentGuide(.bottom) { $0[.bottom] }
    }
}

// MARK: - Skip intro / Up next

private struct SkipAndUpNextOverlay: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        VStack {
            Spacer()
            HStack {
                Spacer()
                if let countdown = model.upNextCountdown, let next = model.nextItem {
                    UpNextCard(title: next.title, countdown: countdown,
                               play: { model.play(next) }, cancel: { model.cancelUpNext() })
                } else if let segment = model.skipSegment {
                    Button { model.performSkip() } label: {
                        HStack(spacing: 8) {
                            Text(segment.title).font(.headline)
                            if let remaining = model.autoSkipRemaining {
                                Text("\(remaining)").font(.headline.monospacedDigit()).foregroundStyle(.black.opacity(0.6))
                            } else {
                                Image(systemName: "forward.end.fill")
                            }
                        }
                        .foregroundStyle(.black)
                        .padding(.horizontal, 18).padding(.vertical, 12)
                        .background(.white, in: Capsule())
                        .shadow(radius: 8)
                    }
                }
            }
            .padding(.trailing, 24)
            .padding(.bottom, model.controlsVisible ? 110 : 40)
        }
        .animation(.easeInOut(duration: 0.25), value: model.skipSegment)
        .animation(.easeInOut(duration: 0.25), value: model.upNextCountdown == nil)
    }
}

private struct UpNextCard: View {
    let title: String
    let countdown: Int
    let play: () -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("UP NEXT").font(.caption.weight(.bold)).foregroundStyle(.orange)
            Text(title).font(.headline).lineLimit(2)
            HStack(spacing: 10) {
                Button(action: play) {
                    Label(countdown > 0 ? "Play in \(countdown)" : "Play", systemImage: "play.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 14).padding(.vertical, 8)
                        .background(.white, in: Capsule())
                }
                Button("Cancel", action: cancel)
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 14).padding(.vertical, 8)
                    .background(.white.opacity(0.2), in: Capsule())
            }
        }
        .foregroundStyle(.white)
        .padding(16)
        .frame(width: 280, alignment: .leading)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

// MARK: - Subtitles

struct SubtitleOverlay: View {
    @ObservedObject var subtitles: SubtitleModel
    @ObservedObject var settings: AppSettings
    let size: CGSize
    let lift: CGFloat

    var body: some View {
        VStack(spacing: 4) {
            Spacer(minLength: 0)
            ForEach(subtitles.parts) { part in
                if let image = part.image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: size.width * 0.9, maxHeight: size.height * 0.4)
                } else if let text = part.text?.string.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                    styled(text)
                }
            }
        }
        .padding(.horizontal, size.width * 0.06)
        .padding(.bottom, max(8, size.height * 0.06 + lift + CGFloat(settings.subPosition) * size.height))
        .frame(width: size.width, height: size.height)
        .allowsHitTesting(false)
    }

    @ViewBuilder
    private func styled(_ text: String) -> some View {
        let fontSize = max(14, min(size.width, size.height) * settings.subSize.heightFraction)
        let base = Text(text)
            .font(.system(size: fontSize, weight: settings.subBold ? .bold : .semibold, design: settings.subFont.design))
            .foregroundColor(settings.subColor.color)
            .multilineTextAlignment(.center)
            .lineSpacing(2)
        switch settings.subStyle {
        case .shadow:
            base.shadow(color: .black.opacity(0.95), radius: 2, x: 1, y: 1)
                .shadow(color: .black.opacity(0.6), radius: 4)
        case .outline:
            base.shadow(color: .black, radius: 0, x: 1.2, y: 1.2)
                .shadow(color: .black, radius: 0, x: -1.2, y: -1.2)
                .shadow(color: .black, radius: 0, x: 1.2, y: -1.2)
                .shadow(color: .black, radius: 0, x: -1.2, y: 1.2)
        case .box:
            base.padding(.horizontal, 8).padding(.vertical, 3)
                .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 6))
        case .none:
            base
        }
    }
}

// MARK: - Small building blocks

struct GlassGroup<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        HStack(spacing: 2) { content }
            .padding(.horizontal, 4)
            .background(.ultraThinMaterial, in: Capsule())
            .overlay(Capsule().stroke(.white.opacity(0.12), lineWidth: 0.5))
    }
}

struct IconButton: View {
    let icon: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 40, height: 36)
                .contentShape(Rectangle())
        }
    }
}

struct CircleButton: View {
    let icon: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .bold))
                .foregroundStyle(.white)
                .frame(width: 38, height: 38)
                .background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().stroke(.white.opacity(0.12), lineWidth: 0.5))
        }
    }
}

private struct VolumePill: View {
    @ObservedObject var volume: VolumeObserver
    let boost: Int

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: volume.level == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.system(size: 13, weight: .semibold))
            Slider(value: Binding(get: { Double(volume.level) }, set: { SystemVolume.set(Float($0)) }), in: 0 ... 1)
                .frame(width: 110)
            Text("\(Int((volume.level * 100).rounded()))%" + (boost > 0 ? " +\(boost)" : ""))
                .font(.caption.monospacedDigit().weight(.semibold))
                .frame(minWidth: 38, alignment: .trailing)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 12)
        .frame(height: 38)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(.white.opacity(0.12), lineWidth: 0.5))
    }
}

struct AirPlayButton: UIViewRepresentable {
    func makeUIView(context _: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        view.tintColor = .white
        view.activeTintColor = .systemOrange
        view.prioritizesVideoDevices = true
        return view
    }

    func updateUIView(_: AVRoutePickerView, context _: Context) {}
}

// MARK: - HUD

struct HUD: Equatable {
    var icon: String
    var title: String
    var subtitle: String?
    var level: Double?
    var previewTime: Double?
}

private struct HUDView: View {
    let hud: HUD
    let preview: UIImage?

    var body: some View {
        VStack(spacing: 8) {
            if let preview {
                Image(uiImage: preview)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 192, height: 108)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            } else {
                Image(systemName: hud.icon).font(.system(size: 26, weight: .semibold))
            }
            Text(hud.title).font(.headline.monospacedDigit())
            if let subtitle = hud.subtitle {
                Text(subtitle).font(.subheadline.monospacedDigit()).foregroundStyle(.white.opacity(0.75))
            }
            if let level = hud.level {
                ProgressView(value: level).frame(width: 120).tint(.white)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 20).padding(.vertical, 14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }
}

// MARK: - System volume

@MainActor
final class VolumeObserver: ObservableObject {
    @Published var level: Float = AVAudioSession.sharedInstance().outputVolume
    private var observation: NSKeyValueObservation?

    init() {
        try? AVAudioSession.sharedInstance().setActive(true)
        observation = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) { [weak self] _, change in
            let value = change.newValue ?? 0
            Task { @MainActor in self?.level = value }
        }
    }
}

enum SystemVolume {
    static weak var view: MPVolumeView?

    static func set(_ value: Float) {
        guard let slider = view?.subviews.compactMap({ $0 as? UISlider }).first else { return }
        slider.value = min(1, max(0, value))
        slider.sendActions(for: .valueChanged)
    }
}

/// A hidden MPVolumeView: lets us change the system volume and hides the system volume HUD.
struct VolumeViewHost: UIViewRepresentable {
    func makeUIView(context _: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: CGRect(x: -100, y: -100, width: 1, height: 1))
        view.alpha = 0.01
        SystemVolume.view = view
        return view
    }

    func updateUIView(_: MPVolumeView, context _: Context) {}
}
