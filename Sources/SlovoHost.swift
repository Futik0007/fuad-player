import SwiftUI
import UIKit

/// Slovo (the vocabulary app and its Home Screen widget) lives inside Fuad Player as its own tab, so the
/// two take one of the three app slots of a free Apple ID. Slovo's code comes from the Futik0007/lingo repo,
/// checked out as `slovo/` when building (see project.yml and the build workflow).
@MainActor
final class SlovoHost: ObservableObject {
    static let shared = SlovoHost()
    static let tab = 4

    /// Set to switch the tab bar to Slovo (widget link, Home Screen quick action, reminder).
    @Published var requestedTab: Int?
    /// Created when Slovo is first shown, not at launch (it loads the word list).
    private(set) var model: AppModel?

    func loadModel() -> AppModel {
        if let model { return model }
        let model = AppModel()
        self.model = model
        SlovoNotifications.shared.model = model
        return model
    }

    func show() { requestedTab = Self.tab }

    /// slovo://word/<id>: show the word in the Slovo tab.
    func open(_ url: URL) {
        show()
        SlovoLifecycle.open(url, model: loadModel())
    }

    /// At launch: reminders, widget speech, quick action.
    static func launched() {
        SlovoNotifications.shared.present = { SlovoHost.shared.show() }
        // While a video is open (playing, in the background or on AirPlay), Slovo's voice uses the player's
        // audio session as it is and the process never quits on its own.
        Speaker.keepsHostSession = { MainActor.assumeIsolated { Library.current?.nowPlaying != nil } }
        SlovoLifecycle.launched(mayEndProcess: { Library.current?.nowPlaying == nil })
    }
}

/// The Slovo tab.
struct SlovoTab: View {
    @ObservedObject private var host = SlovoHost.shared

    var body: some View {
        SlovoRootView(model: host.loadModel(), appliesColorScheme: false)
    }
}

/// Main window scene: handles the Home Screen quick action ("Slovo" on long-press of the app icon).
final class MainSceneDelegate: UIResponder, UIWindowSceneDelegate {
    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        if let item = connectionOptions.shortcutItem { handle(item) }
    }

    func windowScene(_ windowScene: UIWindowScene, performActionFor shortcutItem: UIApplicationShortcutItem,
                     completionHandler: @escaping (Bool) -> Void) {
        completionHandler(handle(shortcutItem))
    }

    @discardableResult
    private func handle(_ item: UIApplicationShortcutItem) -> Bool {
        guard item.type == "slovo" else { return false }
        Task { @MainActor in SlovoHost.shared.show() }
        return true
    }
}
