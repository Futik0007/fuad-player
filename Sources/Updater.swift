import Foundation
import SwiftUI
import UIKit

/// Checks GitHub for a newer build and hands the new .ipa to AltStore.
/// CI publishes FuadPlayer.ipa and version.json to the "latest" release of the
/// (public) repo; AltStore downloads and installs it through AltServer, keeping all app data.
/// Installed by Fuad Sign (sideload/), the Mac brings updates by itself and this only tells what is coming.
@MainActor
final class Updater: ObservableObject {
    struct RemoteVersion: Decodable {
        let version: String
        let build: Int
        let commit: String?
    }

    enum State: Equatable {
        case idle
        case checking
        case upToDate
        case available(version: String, build: Int)
        case failed(String)
    }

    static let repo = "Futik0007/fuad-player"
    static let versionURL = URL(string: "https://github.com/\(repo)/releases/latest/download/version.json")!
    static let ipaURL = "https://github.com/\(repo)/releases/latest/download/FuadPlayer.ipa"

    @Published private(set) var state: State = .idle
    static let managedByFuadSign = Bundle.main.object(forInfoDictionaryKey: "FSKeychainGroup") != nil
    private var lastCheck = Date.distantPast

    var currentVersion: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?" }
    var currentBuild: Int { Int(Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "") ?? 0 }

    /// Automatic check: at most every 30 minutes.
    func checkIfDue() {
        guard Date().timeIntervalSince(lastCheck) > 1800 else { return }
        Task { await check() }
    }

    func check() async {
        lastCheck = Date()
        state = .checking
        do {
            var request = URLRequest(url: Self.versionURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
            request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                state = .failed("Couldn't reach the update server.")
                return
            }
            let remote = try JSONDecoder().decode(RemoteVersion.self, from: data)
            state = remote.build > currentBuild ? .available(version: remote.version, build: remote.build) : .upToDate
        } catch {
            state = .failed("No internet connection.")
        }
    }

    /// Opens AltStore, which downloads the new .ipa and installs it over this app.
    func installUpdate() {
        var components = URLComponents()
        components.scheme = "altstore"
        components.host = "install"
        components.queryItems = [URLQueryItem(name: "url", value: Self.ipaURL)]
        guard let url = components.url else { return }
        UIApplication.shared.open(url) { opened in
            if !opened {
                Task { @MainActor in
                    self.state = .failed("AltStore isn't installed on this iPhone.")
                }
            }
        }
    }
}

/// Banner shown at the top of the library when an update is available (or after a manual check).
struct UpdateBanner: View {
    @ObservedObject var updater: Updater

    var body: some View {
        switch updater.state {
        case let .available(version, build):
            VStack(alignment: .leading, spacing: 8) {
                Label("Update available", systemImage: "arrow.down.circle.fill")
                    .font(.headline)
                    .foregroundStyle(.orange)
                Text("Version \(version) (build \(build)) is ready. You have \(updater.currentVersion) (build \(updater.currentBuild)). Your videos and progress are kept.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                if Updater.managedByFuadSign {
                    Text("Fuad Sign on your Mac installs it by itself when this iPhone is on the same Wi-Fi. To get it right away, choose Fuad Player → Refresh Now in its menu.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    Button {
                        updater.installUpdate()
                    } label: {
                        Text("Update").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.orange)
                    Text("AltStore opens and installs it. Your Mac (AltServer) must be on the same Wi-Fi.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)
        case .upToDate:
            Label("You have the latest version.", systemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
        case .checking:
            HStack(spacing: 8) {
                ProgressView()
                Text("Checking for updates…").foregroundStyle(.secondary)
            }
        case let .failed(message):
            Label(message, systemImage: "exclamationmark.triangle")
                .foregroundStyle(.secondary)
        case .idle:
            EmptyView()
        }
    }
}
