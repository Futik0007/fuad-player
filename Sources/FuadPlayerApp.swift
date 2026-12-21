import AVFoundation
import KSPlayer
import SwiftUI

@main
struct FuadPlayerApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var library = Library()
    @Environment(\.scenePhase) private var scenePhase

    init() {
        // FFmpeg-based engine for everything (MKV, AVI, MP4, …): it supports volume boost, audio delay,
        // chapters and embedded subtitles. AVPlayer is the fallback.
        KSOptions.firstPlayerType = KSMEPlayer.self
        KSOptions.secondPlayerType = KSAVPlayer.self
        KSOptions.isAutoPlay = true
        KSOptions.isSeekedAutoPlay = true
        KSOptions.hardwareDecode = true
        // Keep playing in the background. Picture in Picture only opens from the mini player button
        // (or the "Picture in Picture on Home" setting).
        KSOptions.canBackgroundPlay = true
        KSOptions.canStartPictureInPictureAutomaticallyFromInline = false
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback, policy: .default)
    }

    var body: some Scene {
        WindowGroup {
            LibraryView()
                .environmentObject(library)
                .preferredColorScheme(.dark)
                .onOpenURL { url in
                    if url.scheme == "slovo" {
                        SlovoHost.shared.open(url)
                    } else if url.isFileURL {
                        library.handleOpened(url: url)
                    }
                    // Anything else only opens the app: AltStore's "Open" button uses its own
                    // altstore-<bundle id>:// link, which is not a file.
                }
                .onChange(of: scenePhase) { phase in
                    if phase == .active {
                        SlovoLifecycle.becameActive(SlovoHost.shared.model)
                    } else if phase == .background {
                        SlovoLifecycle.enteredBackground()
                    }
                }
        }
    }
}
