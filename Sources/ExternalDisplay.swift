import KSPlayer
import SwiftUI
import UIKit

/// Screen Mirroring / external display support (like Infuse): while a video plays, the TV shows
/// only the picture (and subtitles) full screen and the phone keeps the controls.
/// When nothing is playing the external window stays hidden, so iOS mirrors the phone as usual.
@MainActor
final class ExternalDisplay: ObservableObject {
    static let shared = ExternalDisplay()

    @Published private(set) var isConnected = false
    private(set) var window: UIWindow?
    private var hosting: UIHostingController<AnyView>?

    var root: UIView? { window?.rootViewController?.view }

    func connect(scene: UIWindowScene) {
        let window = UIWindow(windowScene: scene)
        let controller = UIViewController()
        controller.view.backgroundColor = .black
        window.rootViewController = controller
        window.isHidden = true
        self.window = window
        isConnected = true
    }

    func disconnect() {
        window?.isHidden = true
        window = nil
        hosting = nil
        isConnected = false
    }

    /// Show `content` (subtitles) above the video on the TV.
    func setOverlay(_ content: AnyView?) {
        hosting?.view.removeFromSuperview()
        hosting = nil
        guard let content, let root else { return }
        let host = UIHostingController(rootView: content)
        host.view.backgroundColor = .clear
        host.view.frame = root.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.view.isUserInteractionEnabled = false
        root.addSubview(host.view)
        hosting = host
    }

    func show(_ visible: Bool) {
        window?.isHidden = !visible
    }

    /// Brings the subtitle overlay back above the video after the video view was moved in.
    func bringOverlayToFront() {
        if let view = hosting?.view { root?.bringSubviewToFront(view) }
    }
}

@MainActor
final class ExternalSceneDelegate: NSObject, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo _: UISceneSession, options _: UIScene.ConnectionOptions) {
        guard let windowScene = scene as? UIWindowScene else { return }
        ExternalDisplay.shared.connect(scene: windowScene)
    }

    func sceneDidDisconnect(_: UIScene) {
        ExternalDisplay.shared.disconnect()
    }
}

/// Subtitles drawn on the TV during Screen Mirroring.
struct ExternalSubtitles: View {
    @ObservedObject var subtitles: SubtitleModel

    var body: some View {
        GeometryReader { geo in
            SubtitleOverlay(subtitles: subtitles, settings: AppSettings.shared, size: geo.size, lift: 0)
        }
        .ignoresSafeArea()
    }
}
