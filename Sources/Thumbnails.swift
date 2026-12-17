import AVFoundation
import KSPlayer
import SwiftUI
import UIKit

/// Poster frames for the library, taken from the video itself (works for MKV via FFmpeg)
/// and cached on disk in Caches/Thumbnails.
@MainActor
final class ThumbnailCache: ObservableObject {
    static let shared = ThumbnailCache()

    @Published private(set) var images: [String: UIImage] = [:]
    private var pending: [VideoItem] = []
    private var queued = Set<String>()
    private var running = false
    private let folder: URL

    private init() {
        folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Thumbnails", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    func image(for item: VideoItem) -> UIImage? { images[item.id] }

    func request(_ item: VideoItem) {
        guard images[item.id] == nil, !queued.contains(item.id) else { return }
        let file = fileURL(for: item)
        if let image = UIImage(contentsOfFile: file.path) {
            images[item.id] = image
            return
        }
        queued.insert(item.id)
        pending.append(item)
        pump()
    }

    func clear() {
        try? FileManager.default.removeItem(at: folder)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        images = [:]
        queued = []
    }

    var diskUsage: Int64 {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.reduce(0) { $0 + Int64((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }

    private func fileURL(for item: VideoItem) -> URL {
        let safe = item.id.replacingOccurrences(of: "/", with: "__")
        return folder.appendingPathComponent("\(safe)-\(item.size).jpg")
    }

    private func pump() {
        guard !running, !pending.isEmpty else { return }
        let next = pending.removeFirst()
        running = true
        let url = next.url
        let file = fileURL(for: next)
        Task.detached(priority: .utility) {
            let image = await ThumbnailCache.generate(url: url)
            if let image, let data = image.jpegData(compressionQuality: 0.75) {
                try? data.write(to: file)
            }
            await MainActor.run {
                let cache = ThumbnailCache.shared
                if let image { cache.images[next.id] = image }
                cache.running = false
                cache.pump()
            }
        }
    }

    nonisolated private static func generate(url: URL) async -> UIImage? {
        let ext = url.pathExtension.lowercased()
        if ["mp4", "m4v", "mov"].contains(ext) {
            let asset = AVURLAsset(url: url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.maximumSize = CGSize(width: 480, height: 480)
            let duration = (try? await asset.load(.duration))?.seconds ?? 0
            let time = CMTime(seconds: duration > 0 ? min(duration * 0.15, 300) : 10, preferredTimescale: 600)
            if let cg = try? generator.copyCGImage(at: time, actualTime: nil) {
                return UIImage(cgImage: cg)
            }
        }
        let controller = ThumbnailController(thumbnailCount: 8)
        guard let thumbs = try? await controller.generateThumbnail(for: url, thumbWidth: 400), !thumbs.isEmpty else {
            return nil
        }
        // Skip the very beginning (logos / black frames).
        return thumbs.count > 2 ? thumbs[2].image : thumbs.last?.image
    }
}

/// 16:9 thumbnail with progress bar and watched badge.
struct ThumbnailView: View {
    let item: VideoItem
    var cornerRadius: CGFloat = 10
    @EnvironmentObject private var library: Library
    @ObservedObject private var cache = ThumbnailCache.shared
    @ObservedObject private var settings = AppSettings.shared

    var body: some View {
        Color.clear
            .aspectRatio(16 / 9, contentMode: .fit)
            .overlay {
                if let image = cache.image(for: item) {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    LinearGradient(colors: [Color(red: 0.16, green: 0.2, blue: 0.3), Color(red: 0.08, green: 0.09, blue: 0.13)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing)
                        .overlay(
                            Text(item.ext)
                                .font(.caption.weight(.heavy))
                                .foregroundStyle(.white.opacity(0.35))
                        )
                }
            }
            .overlay(alignment: .bottom) {
                if let p = library.progress[item.id], p.position > 10, !p.isFinished {
                    GeometryReader { geo in
                        ZStack(alignment: .leading) {
                            Capsule().fill(.black.opacity(0.55))
                            Capsule().fill(.orange).frame(width: geo.size.width * p.fraction)
                        }
                    }
                    .frame(height: 4)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 6)
                }
            }
            .overlay(alignment: .topTrailing) {
                if settings.watchedIndicators, library.isWatched(item) {
                    Image(systemName: "checkmark.circle.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.white, .orange)
                        .font(.system(size: 18))
                        .padding(5)
                } else if settings.watchedIndicators, library.progress[item.id] == nil {
                    Circle().fill(.orange).frame(width: 8, height: 8).padding(7)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .onAppear { cache.request(item) }
    }
}
