import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// A video file stored in the app's Documents folder
/// (visible in the Files app under "On My iPhone › Fuad Player").
struct VideoItem: Identifiable, Hashable {
    let url: URL
    let relativePath: String
    let size: Int64
    let modified: Date

    var id: String { relativePath }
    var title: String { url.deletingPathExtension().lastPathComponent }
    var ext: String { url.pathExtension.uppercased() }
    var folder: String {
        let parent = (relativePath as NSString).deletingLastPathComponent
        return parent.isEmpty ? "" : parent
    }
}

struct WatchProgress: Codable, Equatable {
    var position: Double
    var duration: Double
    var updated: Date

    var fraction: Double { duration > 0 ? min(1, max(0, position / duration)) : 0 }
    var isFinished: Bool { duration > 0 && position >= duration - 30 }
}

enum LibrarySort: String, CaseIterable, Identifiable {
    case recent = "Recently added"
    case name = "Name"
    case size = "Size"
    var id: String { rawValue }
}

@MainActor
final class Library: ObservableObject {
    static let videoExtensions: Set<String> = [
        "mkv", "mp4", "m4v", "mov", "avi", "webm", "ts", "m2ts", "mts", "wmv", "flv", "mpg", "mpeg",
        "3gp", "ogv", "vob", "rmvb", "rm", "asf", "divx", "f4v",
    ]
    static let subtitleExtensions: Set<String> = ["srt", "ass", "ssa", "vtt", "sub", "sup"]

    @Published private(set) var items: [VideoItem] = []
    @Published private(set) var progress: [String: WatchProgress] = [:]
    @Published var nowPlaying: VideoItem?
    @Published var isImporting = false
    @Published var message: String?
    @Published var sort: LibrarySort = .recent {
        didSet { UserDefaults.standard.set(sort.rawValue, forKey: "sort"); applySort() }
    }

    let documents: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    private let progressKey = "watchProgress.v1"

    init() {
        if let raw = UserDefaults.standard.string(forKey: "sort"), let s = LibrarySort(rawValue: raw) {
            sort = s
        }
        if let data = UserDefaults.standard.data(forKey: progressKey),
           let saved = try? JSONDecoder().decode([String: WatchProgress].self, from: data) {
            progress = saved
        }
        // Make the Documents folder show up in the Files app even when it's empty.
        let readme = documents.appendingPathComponent("Put videos here.txt")
        if !FileManager.default.fileExists(atPath: readme.path) {
            try? "Copy video (and .srt subtitle) files into this folder. Subfolders are fine.\n"
                .write(to: readme, atomically: true, encoding: .utf8)
        }
        reload()
    }

    // MARK: - Scanning

    func reload() {
        let root = documents
        Task.detached(priority: .userInitiated) {
            let found = Self.scan(root: root)
            await MainActor.run {
                self.items = found
                self.applySort()
            }
        }
    }

    nonisolated private static func scan(root: URL) -> [VideoItem] {
        let keys: [URLResourceKey] = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .creationDateKey]
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles]) else {
            return []
        }
        var result: [VideoItem] = []
        let rootPath = root.standardizedFileURL.path
        for case let url as URL in walker {
            guard videoExtensions.contains(url.pathExtension.lowercased()) else { continue }
            let values = try? url.resourceValues(forKeys: Set(keys))
            guard values?.isRegularFile == true else { continue }
            var rel = url.standardizedFileURL.path
            if rel.hasPrefix(rootPath) { rel.removeFirst(rootPath.count) }
            if rel.hasPrefix("/") { rel.removeFirst() }
            result.append(VideoItem(
                url: url,
                relativePath: rel,
                size: Int64(values?.fileSize ?? 0),
                modified: values?.creationDate ?? values?.contentModificationDate ?? .distantPast
            ))
        }
        return result
    }

    private func applySort() {
        switch sort {
        case .recent: items.sort { $0.modified > $1.modified }
        case .name: items.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .size: items.sort { $0.size > $1.size }
        }
    }

    var continueWatching: [VideoItem] {
        items
            .filter { item in
                guard let p = progress[item.id] else { return false }
                return p.position > 10 && !p.isFinished
            }
            .sorted { (progress[$0.id]?.updated ?? .distantPast) > (progress[$1.id]?.updated ?? .distantPast) }
    }

    // MARK: - Progress

    func startTime(for item: VideoItem) -> Double {
        guard let p = progress[item.id], p.position > 10, !p.isFinished else { return 0 }
        return max(0, p.position - 3)
    }

    func saveProgress(for item: VideoItem, position: Double, duration: Double) {
        guard duration > 1, position >= 0 else { return }
        progress[item.id] = WatchProgress(position: position, duration: duration, updated: Date())
        persistProgress()
    }

    func resetProgress(for item: VideoItem) {
        progress[item.id] = nil
        persistProgress()
    }

    func markWatched(_ item: VideoItem) {
        let d = progress[item.id]?.duration ?? 1
        progress[item.id] = WatchProgress(position: d, duration: d, updated: Date())
        persistProgress()
    }

    private func persistProgress() {
        if let data = try? JSONEncoder().encode(progress) {
            UserDefaults.standard.set(data, forKey: progressKey)
        }
    }

    // MARK: - Subtitles next to the video

    /// External subtitle files in the same folder whose name starts with the video's name
    /// (e.g. "Movie.srt", "Movie.tr.srt", "Movie.en.ass"). Falls back to every subtitle in the folder.
    func externalSubtitles(for item: VideoItem) -> [URL] {
        let folder = item.url.deletingLastPathComponent()
        let all = ((try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? [])
            .filter { Self.subtitleExtensions.contains($0.pathExtension.lowercased()) }
        let base = item.title.lowercased()
        let matching = all.filter { $0.deletingPathExtension().lastPathComponent.lowercased().hasPrefix(base) }
        return (matching.isEmpty ? all : matching).sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    // MARK: - Import / open / delete

    func importFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        isImporting = true
        let dest = documents
        Task.detached(priority: .userInitiated) {
            var imported: [URL] = []
            var failed = 0
            for src in urls {
                let scoped = src.startAccessingSecurityScopedResource()
                defer { if scoped { src.stopAccessingSecurityScopedResource() } }
                let target = Self.uniqueURL(for: src.lastPathComponent, in: dest)
                do {
                    try FileManager.default.copyItem(at: src, to: target)
                    imported.append(target)
                } catch {
                    failed += 1
                }
            }
            let ok = imported.count
            await MainActor.run {
                self.isImporting = false
                self.message = failed == 0 ? "Imported \(ok) file\(ok == 1 ? "" : "s")." : "Imported \(ok), \(failed) failed."
                self.reload()
            }
        }
    }

    /// Files opened from another app ("Open in Fuad Player") arrive in Documents/Inbox.
    func handleOpened(url: URL) {
        let fm = FileManager.default
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        var final = url
        if !url.standardizedFileURL.path.hasPrefix(documents.standardizedFileURL.path) || url.path.contains("/Inbox/") {
            let target = Self.uniqueURL(for: url.lastPathComponent, in: documents)
            do {
                if url.path.contains("/Inbox/") {
                    try fm.moveItem(at: url, to: target)
                } else {
                    try fm.copyItem(at: url, to: target)
                }
                final = target
            } catch {
                message = "Couldn't open \(url.lastPathComponent)."
                return
            }
        }
        try? fm.removeItem(at: documents.appendingPathComponent("Inbox"))
        reload()
        if Self.videoExtensions.contains(final.pathExtension.lowercased()) {
            let values = try? final.resourceValues(forKeys: [.fileSizeKey])
            nowPlaying = VideoItem(url: final, relativePath: final.lastPathComponent,
                                   size: Int64(values?.fileSize ?? 0), modified: Date())
        } else {
            message = "Added \(final.lastPathComponent)."
        }
    }

    func delete(_ item: VideoItem) {
        try? FileManager.default.removeItem(at: item.url)
        progress[item.id] = nil
        persistProgress()
        items.removeAll { $0.id == item.id }
    }

    nonisolated static func uniqueURL(for name: String, in folder: URL) -> URL {
        var candidate = folder.appendingPathComponent(name)
        let base = (name as NSString).deletingPathExtension
        let ext = (name as NSString).pathExtension
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        return candidate
    }
}

extension Int64 {
    var fileSizeText: String {
        ByteCountFormatter.string(fromByteCount: self, countStyle: .file)
    }
}

extension Double {
    var clockText: String {
        let t = Int(self.rounded())
        let h = t / 3600, m = (t % 3600) / 60, s = t % 60
        return h > 0 ? String(format: "%d:%02d:%02d", h, m, s) : String(format: "%d:%02d", m, s)
    }
}
