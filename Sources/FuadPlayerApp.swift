import AVFoundation
import KSPlayer
import SwiftUI

@main
struct FuadPlayerApp: App {
    @StateObject private var library = Library()

    init() {
        // FFmpeg-based engine handles MKV/AVI/… ; AVPlayer is tried first for files it supports natively.
        KSOptions.firstPlayerType = KSAVPlayer.self
        KSOptions.secondPlayerType = KSMEPlayer.self
        KSOptions.isAutoPlay = true
        KSOptions.isSeekedAutoPlay = true
        KSOptions.hardwareDecode = true
        // Keep playing / go to Picture in Picture when the app goes to the background.
        KSOptions.canBackgroundPlay = true
        KSOptions.canStartPictureInPictureAutomaticallyFromInline = true
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
    }

    var body: some Scene {
        WindowGroup {
            LibraryView()
                .environmentObject(library)
                .preferredColorScheme(.dark)
                .onOpenURL { url in
                    library.handleOpened(url: url)
                }
        }
    }
}
