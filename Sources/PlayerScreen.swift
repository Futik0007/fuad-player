import AVFoundation
import KSPlayer
import MediaPlayer
import SwiftUI

/// Full-screen player built on KSPlayer's SwiftUI player
/// (PiP, fill/fit, subtitles, audio tracks, speed, AirPlay are in its control bar),
/// plus Infuse-style swipe gestures and resume position.
struct PlayerScreen: View {
    let item: VideoItem
    @EnvironmentObject private var library: Library
    @StateObject private var coordinator = KSVideoPlayer.Coordinator()
    @State private var options: KSOptions
    @State private var subtitles: SubtitleDataSouce?
    @State private var lastSaved = Date.distantPast
    @State private var appliedFill = false

    // Gesture state
    @State private var dragMode: DragMode = .none
    @State private var dragStartValue: Double = 0
    @State private var seekTarget: Double = 0
    @State private var hud: HUD?

    private static let fillKey = "player.fill"

    init(item: VideoItem, startTime: Double, subtitleURLs: [URL]) {
        self.item = item
        let opts = KSOptions()
        opts.startPlayTime = startTime
        opts.autoSelectEmbedSubtitle = true
        _options = State(initialValue: opts)
        _subtitles = State(initialValue: subtitleURLs.isEmpty ? nil : URLSubtitleDataSouce(urls: subtitleURLs))
    }

    var body: some View {
        GeometryReader { geo in
            KSVideoPlayerView(coordinator: coordinator, url: item.url, options: options, title: item.title, subtitleDataSouce: subtitles)
                .simultaneousGesture(
                    DragGesture(minimumDistance: 24, coordinateSpace: .local)
                        .onChanged { dragChanged($0, size: geo.size) }
                        .onEnded { _ in dragEnded() }
                )
                .overlay(alignment: .center) {
                    if let hud {
                        HUDView(hud: hud)
                            .allowsHitTesting(false)
                            .transition(.opacity)
                    }
                }
                .background(VolumeViewHost().frame(width: 1, height: 1).opacity(0.01))
        }
        .background(Color.black.ignoresSafeArea())
        .statusBarHidden()
        .onAppear {
            UIApplication.shared.isIdleTimerDisabled = true
        }
        .onDisappear {
            UIApplication.shared.isIdleTimerDisabled = false
            saveNow()
        }
        .onReceive(coordinator.timemodel.$currentTime) { _ in
            applyRememberedFillOnce()
            if Date().timeIntervalSince(lastSaved) > 5 { saveNow() }
        }
        .onReceive(coordinator.$isScaleAspectFill.dropFirst()) { fill in
            if appliedFill { UserDefaults.standard.set(fill, forKey: Self.fillKey) }
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
            saveNow()
        }
    }

    // MARK: - Progress

    private var player: MediaPlayerProtocol? { coordinator.playerLayer?.player }

    private func saveNow() {
        guard let player else { return }
        let duration = player.duration
        let position = player.currentPlaybackTime
        guard duration > 0, position.isFinite else { return }
        library.saveProgress(for: item, position: position, duration: duration)
        lastSaved = Date()
    }

    private func applyRememberedFillOnce() {
        guard !appliedFill, coordinator.playerLayer != nil else { return }
        appliedFill = true
        let fill = UserDefaults.standard.bool(forKey: Self.fillKey)
        if coordinator.isScaleAspectFill != fill {
            coordinator.isScaleAspectFill = fill
        }
    }

    // MARK: - Gestures (Infuse-style)

    private enum DragMode { case none, ignored, seek, brightness, volume }

    private func dragChanged(_ value: DragGesture.Value, size: CGSize) {
        if dragMode == .none {
            let start = value.startLocation
            // Leave the top and bottom control bars alone.
            if start.y < 70 || start.y > size.height - 110 {
                dragMode = .ignored
                return
            }
            let dx = value.translation.width, dy = value.translation.height
            if abs(dx) > abs(dy) {
                guard let player, player.duration > 0 else { dragMode = .ignored; return }
                dragMode = .seek
                dragStartValue = player.currentPlaybackTime
            } else if start.x < size.width / 2 {
                dragMode = .brightness
                dragStartValue = Double(UIScreen.main.brightness)
            } else {
                dragMode = .volume
                dragStartValue = Double(AVAudioSession.sharedInstance().outputVolume)
            }
        }

        switch dragMode {
        case .seek:
            let duration = player?.duration ?? 0
            // ~4 seconds per 16 points; a full swipe across a phone covers ~3-4 minutes.
            let delta = Double(value.translation.width) * 0.25
            seekTarget = min(max(0, dragStartValue + delta), max(0, duration - 1))
            let sign = seekTarget >= dragStartValue ? "+" : "−"
            hud = HUD(icon: seekTarget >= dragStartValue ? "goforward" : "gobackward",
                      title: "\(sign)\(abs(seekTarget - dragStartValue).clockText)",
                      subtitle: "\(seekTarget.clockText) / \(duration.clockText)", level: nil)
        case .brightness:
            let level = clamp(dragStartValue - Double(value.translation.height) / Double(size.height) * 1.4)
            UIScreen.main.brightness = CGFloat(level)
            hud = HUD(icon: "sun.max.fill", title: "Brightness", subtitle: nil, level: level)
        case .volume:
            let level = clamp(dragStartValue - Double(value.translation.height) / Double(size.height) * 1.4)
            SystemVolume.set(Float(level))
            hud = HUD(icon: level == 0 ? "speaker.slash.fill" : "speaker.wave.2.fill", title: "Volume", subtitle: nil, level: level)
        default:
            break
        }
    }

    private func dragEnded() {
        if dragMode == .seek {
            coordinator.seek(time: seekTarget)
        }
        dragMode = .none
        withAnimation(.easeOut(duration: 0.25).delay(0.4)) { hud = nil }
    }

    private func clamp(_ v: Double) -> Double { min(1, max(0, v)) }
}

// MARK: - HUD

private struct HUD: Equatable {
    var icon: String
    var title: String
    var subtitle: String?
    var level: Double?
}

private struct HUDView: View {
    let hud: HUD
    var body: some View {
        VStack(spacing: 8) {
            Image(systemName: hud.icon).font(.system(size: 26, weight: .semibold))
            Text(hud.title).font(.headline.monospacedDigit())
            if let subtitle = hud.subtitle {
                Text(subtitle).font(.subheadline.monospacedDigit()).foregroundStyle(.secondary)
            }
            if let level = hud.level {
                ProgressView(value: level).frame(width: 120).tint(.white)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 22).padding(.vertical, 16)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .environment(\.colorScheme, .dark)
    }
}

// MARK: - System volume (via a hidden MPVolumeView, which also hides the system volume HUD)

private enum SystemVolume {
    static weak var view: MPVolumeView?

    static func set(_ value: Float) {
        guard let slider = view?.subviews.compactMap({ $0 as? UISlider }).first else { return }
        slider.value = value
        slider.sendActions(for: .valueChanged)
    }
}

private struct VolumeViewHost: UIViewRepresentable {
    func makeUIView(context _: Context) -> MPVolumeView {
        let view = MPVolumeView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        view.alpha = 0.01
        SystemVolume.view = view
        return view
    }

    func updateUIView(_: MPVolumeView, context _: Context) {}
}
