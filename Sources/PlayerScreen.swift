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
    @State private var suppressTap = false
    @State private var volumeFlash = false
    /// While the volume buttons control the Mac: the phone's AirPlay volume is held here and every
    /// button press becomes a step of the Mac's volume.
    @State private var pinnedVolume: Float = 0.5
    @State private var volumeFlashWork: DispatchWorkItem?
    @State private var skipStreak = 0
    @State private var lastSkipSide = 0
    @State private var lastSkipTime = Date.distantPast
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

            if model.onExternalDisplay {
                // The picture is on the TV; the phone keeps the controls.
                VStack(spacing: 10) {
                    Image(systemName: "tv").font(.system(size: 44, weight: .light))
                    Text("Playing on TV").font(.headline)
                }
                .foregroundStyle(.white.opacity(0.7))
                .allowsHitTesting(false)
            } else if model.showsAirPlayScreen || model.soundOnPhone || model.castConnecting {
                // AirPlay video: picture and subtitles are on the TV / Mac. Like Infuse, the phone shows
                // the show's artwork (dimmed) and where it is playing.
                GeometryReader { geo in
                    ZStack {
                        Color.black
                        if let url = model.item.metadata?.backdropURL ?? model.item.metadata?.stillURL {
                            AsyncImage(url: url) { phase in
                                if let image = phase.image { image.resizable().scaledToFill().opacity(0.35) }
                            }
                            .frame(width: geo.size.width, height: geo.size.height)
                            .clipped()
                        }
                        VStack(spacing: 10) {
                            Image(systemName: "airplayvideo").font(.system(size: 44, weight: .light))
                            if model.soundOnPhone || model.castConnecting {
                                Text("Picture on \(model.castTVName) · sound here").font(.headline)
                                Text(model.castStatus ?? " ").font(.subheadline)
                            } else {
                                Text("Playing on \(model.airPlayDeviceName)").font(.headline)
                            }
                        }
                        .foregroundStyle(.white.opacity(0.75))
                    }
                    .frame(width: geo.size.width, height: geo.size.height)
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
            } else {
                // Subtitles stay where they are when the controls appear (like Infuse).
                GeometryReader { geo in
                    SubtitleOverlay(subtitles: model.coordinator.subtitleModel, settings: settings, size: geo.size, lift: 0)
                }
                .ignoresSafeArea()
            }

            GeometryReader { geo in
                gestureLayer(size: geo.size)
            }
            .ignoresSafeArea()

            if model.controlsVisible {
                if model.isLocked {
                    LockedOverlay(model: model).transition(.opacity)
                } else {
                    ZStack {
                        Color.black.opacity(0.28)
                        LinearGradient(colors: [.black.opacity(0.25), .clear, .clear, .black.opacity(0.35)], startPoint: .top, endPoint: .bottom)
                    }
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .transition(.opacity)
                    PlayerControls(model: model, volume: volume)
                        .transition(.opacity)
                }
            }

            if let toast = model.toast {
                VStack {
                    Text(toast)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16).padding(.vertical, 9)
                        .glassCapsule()
                        .padding(.top, 60)
                    Spacer()
                }
                .allowsHitTesting(false)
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

            if model.showStats {
                StatsOverlay(model: model)
                    .transition(.opacity)
            }

            if model.airPlayProgress != nil || model.airPlaySoundOnly {
                VStack {
                    AirPlayPill(model: model)
                        .padding(.top, 70)
                    Spacer()
                }
                .transition(.opacity)
            }

            // Hardware volume buttons while the controls are hidden: show the volume pill briefly.
            if volumeFlash, !model.controlsVisible || model.isLocked {
                VStack {
                    HStack {
                        Spacer()
                        VolumePill(volume: volume, boost: model.volumeBoost, remoteMac: model.remoteMac)
                    }
                    Spacer()
                }
                .padding(.horizontal, 28)
                .padding(.top, 22)
                .allowsHitTesting(false)
                .transition(.opacity)
            }

            if model.holdBoost {
                VStack {
                    HStack(spacing: 6) {
                        Text("2×").font(.subheadline.weight(.bold))
                        Image(systemName: "forward.fill").font(.caption.weight(.bold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14).padding(.vertical, 7)
                    .glassCapsule()
                    .padding(.top, 18)
                    Spacer()
                }
                .allowsHitTesting(false)
                .transition(.opacity.combined(with: .move(edge: .top)))
            }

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
        .background(TranslationHost(model: model))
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
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            model.redrawPausedFrame()
        }
        .onChange(of: model.remoteMac) { mac in
            guard let mac else { return }
            // Mac receiving AirPlay with Fuad Mac Remote: hold the phone's volume where it is (away from
            // the ends, so both buttons still register) and send the presses to the Mac.
            MacRemote.shared.refresh(mac)
            var level = volume.level
            if level > 0.94 { level = 0.9375 } else if level < 0.06 { level = 0.0625 }
            pinnedVolume = level
            if level != volume.level { SystemVolume.set(level) }
            model.showToast("Buttons and swipes now control \(mac)")
        }
        .onReceive(volume.$level.dropFirst()) { level in
            if let mac = model.remoteMac, dragMode != .volume {
                let delta = level - pinnedVolume
                guard abs(delta) > 0.01 else { return } // our own reset back to the pinned level
                let steps = Int((delta / 0.0625).rounded())
                MacRemote.shared.stepVolume(steps != 0 ? steps : (delta > 0 ? 1 : -1), on: mac)
                SystemVolume.set(pinnedVolume)
            }
            guard dragMode != .volume else { return }
            withAnimation(.easeOut(duration: 0.15)) { volumeFlash = true }
            volumeFlashWork?.cancel()
            let work = DispatchWorkItem { withAnimation(.easeOut(duration: 0.3)) { volumeFlash = false } }
            volumeFlashWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.6, execute: work)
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
        return KSVideoPlayer(coordinator: model.coordinator, url: model.currentURL, options: model.options)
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
                    .exclusively(before: SpatialTapGesture(count: 1).onEnded { _ in
                        if suppressTap { suppressTap = false } else { model.toggleControls() }
                    })
            )
            .simultaneousGesture(
                // Press and hold: play at 2× until released.
                LongPressGesture(minimumDuration: 0.3, maximumDistance: 25)
                    .sequenced(before: DragGesture(minimumDistance: 0))
                    .onChanged { value in
                        if case .second(true, _) = value, !model.holdBoost, !model.isLocked, dragMode == .none, settings.gestures {
                            withAnimation(.easeOut(duration: 0.15)) { model.beginHoldBoost() }
                        }
                    }
                    .onEnded { _ in
                        if model.holdBoost {
                            suppressTap = true
                            withAnimation(.easeOut(duration: 0.15)) { model.endHoldBoost() }
                            DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { suppressTap = false }
                        }
                    }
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
        guard settings.gestures, !model.isLocked else { return model.toggleControls() }
        let third = size.width / 3
        // Repeated double taps on the same side add up (+10, +20, +30 …) like YouTube.
        let side = point.x < third ? -1 : (point.x > third * 2 ? 1 : 0)
        if side != 0, side == lastSkipSide, Date().timeIntervalSince(lastSkipTime) < 1.2 {
            skipStreak += 1
        } else {
            skipStreak = 1
        }
        lastSkipSide = side
        lastSkipTime = Date()
        if side < 0 {
            model.skipBackward()
            let total = settings.backwardSkip * skipStreak
            flash(HUD(icon: model.backwardIcon, title: settings.skipMode == .time ? "−\(total) s" : "Previous"))
        } else if side > 0 {
            model.skipForward()
            let total = settings.forwardSkip * skipStreak
            flash(HUD(icon: model.forwardIcon, title: settings.skipMode == .time ? "+\(total) s" : "Next"))
        } else {
            model.cycleZoom()
            flash(HUD(icon: model.zoomMode.icon, title: model.zoomMode.rawValue))
        }
    }

    private func dragChanged(_ value: DragGesture.Value, size: CGSize) {
        guard settings.gestures, model.panel == nil, !model.holdBoost, !model.isLocked else { return }
        if dragMode == .none {
            let dx = value.translation.width, dy = value.translation.height
            if abs(dx) > abs(dy) {
                guard model.duration > 0 else { dragMode = .ignored; return }
                dragMode = .seek
                dragStartValue = model.now
                model.isScrubbing = true
                model.beginScrubbing()
            } else if value.startLocation.x < size.width / 2 {
                dragMode = .brightness
                dragStartValue = model.remoteMac != nil ? (MacRemote.shared.brightness ?? 0.5) : Double(UIScreen.main.brightness)
            } else {
                dragMode = .volume
                dragStartValue = model.remoteMac != nil ? (MacRemote.shared.volume ?? 0.5) : Double(AVAudioSession.sharedInstance().outputVolume)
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
            if let mac = model.remoteMac {
                MacRemote.shared.setBrightness(level, on: mac)
                hud = HUD(icon: "sun.max.fill", title: "Mac Brightness", level: level)
            } else {
                model.brightness = level
                hud = HUD(icon: "sun.max.fill", title: "Brightness", level: level)
            }
        case .volume:
            let level = clamp(dragStartValue - Double(value.translation.height) / Double(size.height) * 1.3)
            if let mac = model.remoteMac {
                MacRemote.shared.setVolume(level, on: mac)
                hud = HUD(icon: level == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill", title: "Mac Volume", level: level)
            } else {
                SystemVolume.set(Float(level))
                hud = HUD(icon: level == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill", title: "Volume", level: level)
            }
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
        guard settings.gestures, !model.isLocked else { return }
        if model.zoomMode != .zoom {
            pinchBase = model.zoomMode == .fill ? 1.25 : 1
            model.zoomMode = .zoom
        }
        model.customZoom = min(3, max(1, pinchBase * scale))
        hud = HUD(icon: "plus.magnifyingglass", title: "\(Int(model.customZoom * 100))%")
    }

    private func pinchEnded(_: CGFloat) {
        guard model.zoomMode == .zoom else { return }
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

// MARK: - Controls overlay (Infuse layout: lots of breathing room, thin glyphs)

private struct PlayerControls: View {
    @ObservedObject var model: PlayerModel
    @ObservedObject var volume: VolumeObserver
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        GeometryReader { geo in
            let landscape = geo.size.width > geo.size.height
            let side: CGFloat = landscape ? 28 : 18
            VStack(spacing: 0) {
                topBar
                Spacer(minLength: 0)
                bottomBar
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, side)
            .padding(.top, landscape ? 22 : 8)
            .padding(.bottom, landscape ? 10 : 6)
            // Play / skip buttons centred on the whole screen (an overlay doesn't change the layout).
            .overlay {
                centerControls(compact: !landscape)
                    .offset(x: (geo.safeAreaInsets.trailing - geo.safeAreaInsets.leading) / 2,
                            y: (geo.safeAreaInsets.bottom - geo.safeAreaInsets.top) / 2)
            }
            // Panels open on the right, just above the gear / AirPlay / episodes group (like Infuse).
            .overlayPreferenceValue(ButtonGroupBoundsKey.self) { anchor in
                GeometryReader { proxy in
                    if let panel = model.panel {
                        let group = anchor.map { proxy[$0] }
                        let bottomGap = group.map { proxy.size.height - $0.minY + 10 } ?? 110
                        let trailingGap = group.map { proxy.size.width - $0.maxX } ?? side
                        // An opened list may grow over the top bar, like Infuse.
                        let topLimit: CGFloat = landscape ? 14 : 8
                        let available = max(200, proxy.size.height - bottomGap - topLimit)
                        let width = landscape
                            ? min(330, max(260, proxy.size.width * 0.29))
                            : min(340, proxy.size.width - 2 * side)
                        Group {
                            switch panel {
                            case .quickMenu: QuickMenu(model: model, width: width, maxHeight: available)
                            case .episodes: EpisodesPanel(model: model)
                            }
                        }
                        .padding(.trailing, trailingGap)
                        .padding(.bottom, bottomGap)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                        .transition(.scale(scale: 0.92, anchor: .bottomTrailing).combined(with: .opacity))
                    }
                }
            }
        }
    }

    private var topBar: some View {
        HStack(alignment: .center, spacing: 10) {
            CircleButton(icon: "xmark") { model.close() }
            GlassGroup {
                IconButton(icon: model.zoomMode.icon) { model.cycleZoom() }
                IconButton(icon: "pip.enter") { model.togglePiP() }
                // Auto skip intro + credits (filled = on).
                IconButton(icon: model.autoSkip ? "forward.end.circle.fill" : "forward.end.circle") { model.toggleAutoSkip() }
                IconButton(icon: "lock.open") {
                    withAnimation(.easeOut(duration: 0.2)) { model.isLocked = true }
                    model.showToast("Screen locked")
                    model.scheduleHide()
                }
            }
            Spacer(minLength: 10)
            if model.sleepDeadline != nil || model.sleepAtEnd {
                Label(model.sleepText, systemImage: "moon.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.85))
                    .padding(.horizontal, 10)
                    .frame(height: 40)
                    .glassCapsule()
            }
            VolumePill(volume: volume, boost: model.volumeBoost, remoteMac: model.remoteMac)
        }
    }

    private func centerControls(compact: Bool) -> some View {
        HStack(spacing: compact ? 30 : 46) {
            Button { model.skipBackward() } label: {
                Image(systemName: model.backwardIcon)
                    .font(.system(size: 28, weight: .light))
                    .frame(width: 56, height: 56)
                    .contentShape(Rectangle())
            }
            Button { model.togglePlay() } label: {
                Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 42, weight: .regular))
                    .frame(width: 70, height: 70)
                    .contentShape(Rectangle())
            }
            Button { model.skipForward() } label: {
                Image(systemName: model.forwardIcon)
                    .font(.system(size: 28, weight: .light))
                    .frame(width: 56, height: 56)
                    .contentShape(Rectangle())
            }
        }
        .foregroundStyle(.white)
        .shadow(color: .black.opacity(0.35), radius: 6)
    }

    private var bottomBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .bottom, spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    if let sub = subtitleLine {
                        Text(sub)
                            .font(.footnote.weight(.medium))
                            .foregroundStyle(.white.opacity(0.75))
                            .lineLimit(1)
                    }
                    Text(model.item.displayTitle)
                        .font(.system(size: 22, weight: .bold))
                        .lineLimit(1)
                }
                .foregroundStyle(.white)
                .shadow(color: .black.opacity(0.3), radius: 4)
                Spacer(minLength: 12)
                if model.airPlayActive || model.soundOnPhone || model.castChoice != nil { soundPlaceMenu }
                GlassGroup {
                    IconButton(icon: "gearshape.fill") { togglePanel(.quickMenu) }
                    AirPlayButton(didClose: { model.airPlayListClosed() }).frame(width: 44, height: 40)
                    if model.playlist.count > 1 {
                        IconButton(icon: "list.and.film") { togglePanel(.episodes) }
                    }
                }
                .anchorPreference(key: ButtonGroupBoundsKey.self, value: .bounds) { $0 }
            }
            Scrubber(model: model)
        }
    }

    /// TV: where the picture and the sound go.
    private var soundPlaceMenu: some View {
        Menu {
            if model.soundOnPhone {
                Section("Picture on \(model.castTVName), sound here") {
                    Button { model.putSoundOnTV() } label: { Label("Sound on the TV too (AirPlay)", systemImage: "tv") }
                    Button { model.stopCast() } label: { Label("Everything back on the iPhone", systemImage: "iphone") }
                }
            } else if let tv = model.castChoice {
                Button { model.putSoundOnPhone() } label: { Label("Picture on \(tv), sound here", systemImage: "tv") }
            } else {
                Button {} label: { Label("Sound on the TV", systemImage: "checkmark") }
                Button { model.putSoundOnPhone() } label: { Label("Sound on iPhone / AirPods", systemImage: "iphone") }
            }
        } label: {
            Group {
                if model.castChoice != nil {
                    Image(systemName: "tv").font(.system(size: 16, weight: .semibold))
                } else {
                    Label(model.soundOnPhone ? "iPhone" : "TV", systemImage: "speaker.wave.2.fill").font(.caption.weight(.semibold))
                }
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .frame(height: 40)
            .glassCapsule()
        }
    }

    private var subtitleLine: String? {
        var parts: [String] = []
        if let detail = model.item.displayDetail {
            parts.append(detail)
        } else {
            if !model.item.folder.isEmpty { parts.append((model.item.folder as NSString).lastPathComponent) }
            if model.playlist.count > 1, let i = model.playlist.firstIndex(of: model.item) {
                parts.append("\(i + 1) of \(model.playlist.count)")
            }
        }
        if let i = model.currentChapterIndex, model.chapters.count > 1 {
            let title = model.chapters[i].title
            parts.append(title.isEmpty ? "Chapter \(i + 1)" : title)
        }
        if model.speed != 1 { parts.append(String(format: "%gx", model.speed)) }
        return parts.isEmpty ? nil : parts.joined(separator: " • ")
    }

    private func togglePanel(_ panel: PlayerModel.Panel) {
        withAnimation(.spring(response: 0.3, dampingFraction: 0.85)) {
            model.panel = model.panel == panel ? nil : panel
        }
        if model.panel == nil { model.scheduleHide() } else { model.showControls(autoHide: false) }
    }
}

/// Shown instead of the controls while the screen is locked.
private struct LockedOverlay: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        VStack {
            Spacer()
            Button {
                withAnimation(.easeOut(duration: 0.2)) { model.isLocked = false }
                model.showControls()
            } label: {
                VStack(spacing: 6) {
                    Image(systemName: "lock.fill").font(.system(size: 22, weight: .semibold))
                    Text("Tap to unlock").font(.caption.weight(.semibold))
                }
                .foregroundStyle(.white)
                .frame(width: 120, height: 72)
                .glassPanel(cornerRadius: 20)
            }
            .padding(.bottom, 40)
        }
    }
}

// MARK: - Scrubber with live preview (thin like Infuse; knob only while dragging)

private struct Scrubber: View {
    @ObservedObject var model: PlayerModel
    @State private var dragging = false

    var body: some View {
        VStack(spacing: 5) {
            GeometryReader { geo in
                let width = geo.size.width
                let shown = model.isScrubbing ? model.scrubTime : model.currentTime
                let fraction = model.duration > 0 ? min(1, CGFloat(shown / model.duration)) : 0
                let barHeight: CGFloat = dragging ? 7 : 3.5
                ZStack(alignment: .leading) {
                    Capsule().fill(.white.opacity(0.28)).frame(height: barHeight)
                    if let a = model.abStart, model.duration > 0 {
                        let b = model.abEnd ?? a
                        Capsule().fill(.orange.opacity(0.7))
                            .frame(width: max(3, width * CGFloat((b - a) / model.duration)), height: barHeight)
                            .offset(x: width * CGFloat(a / model.duration))
                    }
                    ForEach(Array(model.chapters.enumerated()), id: \.offset) { _, chapter in
                        if model.duration > 0, chapter.start > 1 {
                            Rectangle().fill(.black.opacity(0.55))
                                .frame(width: 2, height: barHeight)
                                .offset(x: width * CGFloat(chapter.start / model.duration) - 1)
                        }
                    }
                    Capsule().fill(.white).frame(width: max(0, width * fraction), height: barHeight)
                    if dragging {
                        Circle().fill(.white).frame(width: 18, height: 18)
                            .offset(x: width * fraction - 9)
                            .shadow(radius: 2)
                    }
                }
                .frame(height: 26)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            if !dragging {
                                withAnimation(.easeOut(duration: 0.12)) { dragging = true }
                                model.isScrubbing = true
                                model.beginScrubbing()
                                model.showControls(autoHide: false)
                            }
                            let f = min(1, max(0, value.location.x / max(width, 1)))
                            model.scrubTime = Double(f) * model.duration
                        }
                        .onEnded { _ in
                            withAnimation(.easeOut(duration: 0.12)) { dragging = false }
                            model.seek(to: model.scrubTime)
                            model.isScrubbing = false
                            model.scheduleHide()
                        }
                )
                .overlay(alignment: .bottomLeading) {
                    if dragging {
                        let x = min(max(width * fraction - 80, 0), max(0, width - 160))
                        ScrubPreview(image: model.thumbnail(at: model.scrubTime), time: model.scrubTime)
                            .offset(x: x, y: -30)
                            .allowsHitTesting(false)
                    }
                }
            }
            .frame(height: 26)
            HStack {
                Text((model.isScrubbing ? model.scrubTime : model.currentTime).clockText)
                Spacer()
                Text("−" + max(0, model.duration - (model.isScrubbing ? model.scrubTime : model.currentTime)).clockText)
            }
            .font(.caption2.monospacedDigit().weight(.medium))
            .foregroundStyle(.white.opacity(0.7))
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
        .glassPanel(cornerRadius: 22)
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
            .font(.system(size: fontSize, weight: settings.subBold ? .bold : .medium, design: settings.subFont.design))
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

/// Where the bottom button group sits, so panels can open right above it.
private struct ButtonGroupBoundsKey: PreferenceKey {
    static var defaultValue: Anchor<CGRect>? = nil
    static func reduce(value: inout Anchor<CGRect>?, nextValue: () -> Anchor<CGRect>?) {
        value = value ?? nextValue()
    }
}

struct GlassGroup<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        HStack(spacing: 0) { content }
            .padding(.horizontal, 5)
            .glassCapsule()
    }
}

struct IconButton: View {
    let icon: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 18, weight: .regular))
                .foregroundStyle(.white)
                .frame(width: 44, height: 40)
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
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .glassCircle()
        }
    }
}

struct VolumePill: View {
    @ObservedObject var volume: VolumeObserver
    let boost: Int
    /// The Mac receiving AirPlay (Fuad Mac Remote): show and set its volume instead.
    var remoteMac: String?
    @ObservedObject private var remote = MacRemote.shared

    var body: some View {
        let onMac = remoteMac != nil
        let level = onMac ? (remote.volume ?? 0.5) : Double(volume.level)
        let silent = level == 0 || (onMac && remote.muted)
        HStack(spacing: 12) {
            if onMac {
                Image(systemName: "laptopcomputer").font(.system(size: 15, weight: .medium))
            }
            Text("\(Int((level * 100).rounded()))%" + (boost > 0 && !onMac ? "+" : ""))
                .font(.system(size: 16, weight: .medium).monospacedDigit())
                .frame(minWidth: 44, alignment: .leading)
            ThinSlider(value: level) { value in
                if let remoteMac { MacRemote.shared.setVolume(value, on: remoteMac) } else { SystemVolume.set(Float(value)) }
            }
            .frame(width: 120, height: 30)
            Image(systemName: silent ? "speaker.slash.fill" : "speaker.wave.2.fill")
                .font(.system(size: 15, weight: .medium))
                .frame(width: 22)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16)
        .frame(height: 40)
        .glassCapsule()
    }
}

/// Infuse-style thin slider: 4 pt track and a small knob.
struct ThinSlider: View {
    let value: Double
    let onChange: (Double) -> Void

    var body: some View {
        GeometryReader { geo in
            let w = geo.size.width
            let x = w * CGFloat(min(1, max(0, value)))
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.25)).frame(height: 4)
                Capsule().fill(.white).frame(width: x, height: 4)
                Circle().fill(.white)
                    .frame(width: 14, height: 14)
                    .shadow(color: .black.opacity(0.25), radius: 2)
                    .offset(x: x - 7)
            }
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in onChange(Double(min(1, max(0, g.location.x / max(w, 1))))) }
            )
        }
    }
}

struct AirPlayButton: UIViewRepresentable {
    var didClose: () -> Void = {}

    /// The one on screen.
    private static weak var current: AVRoutePickerView?

    /// Opens Apple's list as if the button was tapped (there is no official call for it).
    static func open() -> Bool {
        func button(in view: UIView) -> UIButton? {
            for sub in view.subviews {
                if let found = (sub as? UIButton) ?? button(in: sub) { return found }
            }
            return nil
        }
        guard let view = current, view.window != nil, let found = button(in: view) else { return false }
        found.sendActions(for: .touchUpInside)
        return true
    }

    final class Coordinator: NSObject, AVRoutePickerViewDelegate {
        var didClose: () -> Void = {}
        func routePickerViewDidEndPresentingRoutes(_: AVRoutePickerView) { didClose() }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> AVRoutePickerView {
        let view = AVRoutePickerView()
        context.coordinator.didClose = didClose
        view.delegate = context.coordinator
        Self.current = view
        view.tintColor = .white
        view.activeTintColor = .systemOrange
        view.prioritizesVideoDevices = true
        return view
    }

    func updateUIView(_: AVRoutePickerView, context: Context) { context.coordinator.didClose = didClose }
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
        .glassPanel(cornerRadius: 20)
    }
}

// MARK: - System volume

@MainActor
final class VolumeObserver: ObservableObject {
    @Published var level: Float = AVAudioSession.sharedInstance().outputVolume
    private var observation: NSKeyValueObservation?

    init() {
        try? AVAudioSession.sharedInstance().setActive(true)
        observation = Self.observe { [weak self] value in
            Task { @MainActor in self?.level = value }
        }
    }

    /// KVO may call back on any thread, so the handler is created outside the main actor.
    nonisolated private static func observe(_ handler: @escaping @Sendable (Float) -> Void) -> NSKeyValueObservation {
        AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) { _, change in
            handler(change.newValue ?? 0)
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


// MARK: - Playback info overlay

private struct StatsOverlay: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        VStack {
            HStack {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    let rows = model.statsLines
                    VStack(alignment: .leading, spacing: 3) {
                        ForEach(rows.indices, id: \.self) { i in
                            HStack(alignment: .top, spacing: 8) {
                                Text(rows[i].0).foregroundStyle(.white.opacity(0.6)).frame(width: 92, alignment: .leading)
                                Text(rows[i].1).foregroundStyle(.white).lineLimit(5)
                            }
                        }
                    }
                    .font(.caption2.monospaced())
                    .padding(12)
                    .frame(maxWidth: 360, alignment: .leading)
                    .glassPanel(cornerRadius: 16)
                }
                Spacer()
            }
            Spacer()
        }
        .padding(.leading, 28)
        .padding(.top, 74)
        .allowsHitTesting(false)
    }
}


// MARK: - AirPlay pill (MKV: sound only until the user asks for the picture)

private struct AirPlayPill: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "airplayvideo")
            if let p = model.airPlayProgress {
                Text("Preparing AirPlay… \(Int(p * 100))%")
                    .font(.subheadline.weight(.semibold).monospacedDigit())
                ProgressView(value: p).frame(width: 70).tint(.white)
                Button { model.cancelAirPlayPicture() } label: {
                    Image(systemName: "xmark.circle.fill").font(.title3)
                }
            } else {
                Text("AirPlay: sound only").font(.subheadline.weight(.semibold))
                Button { model.sendPictureToAirPlay() } label: {
                    Text("Send Picture")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 12).padding(.vertical, 6)
                        .background(.white, in: Capsule())
                }
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16).padding(.vertical, 8)
        .glassCapsule()
    }
}
