import Combine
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

/// Technical details captured the first time a file is played.
struct MediaInfo: Codable, Equatable {
    var duration: Double
    var width: Int
    var height: Int
    var video: String
    var audio: String
    var audioTracks: Int
    var subtitleTracks: Int
    var frameRate: Double

    var resolutionLabel: String {
        if width >= 3800 || height >= 2100 { return "4K" }
        if width >= 1900 || height >= 1060 { return "1080p" }
        if width >= 1260 || height >= 700 { return "720p" }
        if height > 0 { return "\(height)p" }
        return ""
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
    /// The app's library (for code outside the view tree, e.g. Slovo's background speech).
    static weak var current: Library?

    static let videoExtensions: Set<String> = [
        "mkv", "mp4", "m4v", "mov", "avi", "webm", "ts", "m2ts", "mts", "wmv", "flv", "mpg", "mpeg",
        "3gp", "ogv", "vob", "rmvb", "rm", "asf", "divx", "f4v",
    ]
    static let subtitleExtensions: Set<String> = ["srt", "ass", "ssa", "vtt", "sub", "sup"]

    @Published private(set) var items: [VideoItem] = []
    @Published private(set) var folders: [String] = []
    /// Not @Published: the 10-second saves during playback would redraw the whole library behind the player.
    private(set) var progress: [String: WatchProgress] = [:] {
        willSet { if !quietProgress { objectWillChange.send() } }
    }
    private var quietProgress = false
    @Published private(set) var favorites: Set<String> = []
    @Published private(set) var mediaInfo: [String: MediaInfo] = [:]
    @Published var nowPlaying: VideoItem?
    /// Optional explicit play queue (Play All / Shuffle); otherwise the player uses the video's folder.
    var queue: [VideoItem]?
    @Published var isImporting = false
    @Published var message: String?
    @Published var sort: LibrarySort = .recent {
        didSet { UserDefaults.standard.set(sort.rawValue, forKey: "sort"); applySort() }
    }

    let documents: URL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    private let progressKey = "watchProgress.v1"

    /// Online names / artwork arrive later: redraw library screens when they do.
    private var metadataSink: AnyCancellable?

    init() {
        metadataSink = MetadataStore.shared.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        if let raw = UserDefaults.standard.string(forKey: "sort"), let s = LibrarySort(rawValue: raw) {
            sort = s
        }
        if let data = UserDefaults.standard.data(forKey: progressKey),
           let saved = try? JSONDecoder().decode([String: WatchProgress].self, from: data) {
            progress = saved
        }
        favorites = Set(UserDefaults.standard.stringArray(forKey: "favorites") ?? [])
        if let data = UserDefaults.standard.data(forKey: "mediaInfo.v1"),
           let saved = try? JSONDecoder().decode([String: MediaInfo].self, from: data) {
            mediaInfo = saved
        }
        // Make the Documents folder show up in the Files app even when it's empty.
        let readme = documents.appendingPathComponent("Put videos here.txt")
        if !FileManager.default.fileExists(atPath: readme.path) {
            try? "Copy video (and .srt subtitle) files into this folder. Subfolders are fine.\n"
                .write(to: readme, atomically: true, encoding: .utf8)
        }
        reload()
        startWatching()
        Library.current = self
    }

    // MARK: - Watching the Documents folder (new files copied via the Files app appear by themselves)

    private var watchers: [DispatchSourceFileSystemObject] = []
    private var reloadWork: DispatchWorkItem?

    private func startWatching() {
        watchers.forEach { $0.cancel() }
        watchers = []
        var dirs = [documents]
        dirs += folders.prefix(40).map { documents.appendingPathComponent($0, isDirectory: true) }
        for dir in dirs {
            let fd = Darwin.open(dir.path, O_EVTONLY)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
            source.setEventHandler { [weak self] in Task { @MainActor in self?.scheduleReload() } }
            source.setCancelHandler { Darwin.close(fd) }
            source.resume()
            watchers.append(source)
        }
    }

    private func scheduleReload() {
        reloadWork?.cancel()
        let work = DispatchWorkItem { [weak self] in Task { @MainActor in self?.reload() } }
        reloadWork = work
        // Files are often still being copied: wait until things settle.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5, execute: work)
    }

    // MARK: - Scanning

    func reload() {
        let root = documents
        Task.detached(priority: .userInitiated) {
            let found = Self.scan(root: root)
            let dirs = Self.scanFolders(root: root)
            await MainActor.run {
                let foldersChanged = self.folders != dirs
                self.items = found
                self.folders = dirs
                self.applySort()
                MetadataStore.shared.lookUp(found)
                self.prepareLastPlayed()
                if foldersChanged || self.watchers.isEmpty { self.startWatching() }
            }
        }
    }

    private var preparedLastPlayed = false

    /// When the app opens, quietly get the video at the top of Continue Watching ready for AirPlay
    /// (subtitles read once and kept), so sending it to the TV starts sooner.
    private func prepareLastPlayed() {
        guard !preparedLastPlayed, let item = continueWatching.first else { return }
        preparedLastPlayed = true
        let url = item.url
        guard !["MP4", "MOV", "M4V"].contains(item.ext), AppSettings.shared.usesAirPlayLately else { return }
        let dolby = AppSettings.shared.airPlayDolby
        // Efficiency cores, slowly: nobody waits for this.
        DispatchQueue.global(qos: .background).asyncAfter(deadline: .now() + 5) {
            SubtitleCache.shared.prepare(url, qos: .background)
            _ = try? HLSSession.prepared(source: url, preferredAudio: nil, dolby: dolby)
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

    nonisolated private static func scanFolders(root: URL) -> [String] {
        guard let walker = FileManager.default.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else {
            return []
        }
        var result: [String] = []
        let rootPath = root.standardizedFileURL.path
        for case let url as URL in walker {
            guard (try? url.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true else { continue }
            var rel = url.standardizedFileURL.path
            if rel.hasPrefix(rootPath) { rel.removeFirst(rootPath.count) }
            if rel.hasPrefix("/") { rel.removeFirst() }
            if rel == "Inbox" || rel.hasPrefix("Inbox/") || rel.isEmpty { continue }
            result.append(rel)
        }
        return result
    }

    // MARK: - Folders

    /// Direct subfolders of `path` ("" = root) that exist on disk or contain videos.
    func subfolders(of path: String) -> [String] {
        var names = Set<String>()
        let all = folders + items.map(\.folder).filter { !$0.isEmpty }
        for folder in all {
            let rest: String
            if path.isEmpty {
                rest = folder
            } else if folder.hasPrefix(path + "/") {
                rest = String(folder.dropFirst(path.count + 1))
            } else {
                continue
            }
            if let first = rest.split(separator: "/").first { names.insert(String(first)) }
        }
        return names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    func videos(in path: String) -> [VideoItem] {
        items.filter { $0.folder == path }
    }

    func videos(under path: String) -> [VideoItem] {
        path.isEmpty ? items : items.filter { $0.folder == path || $0.folder.hasPrefix(path + "/") }
    }

    func folderURL(_ path: String) -> URL {
        path.isEmpty ? documents : documents.appendingPathComponent(path, isDirectory: true)
    }

    func createFolder(named name: String, in path: String) {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/", with: "-")
        guard !clean.isEmpty else { return }
        try? FileManager.default.createDirectory(at: folderURL(path).appendingPathComponent(clean), withIntermediateDirectories: true)
        reload()
    }

    func deleteFolder(_ path: String) {
        guard !path.isEmpty else { return }
        for item in videos(under: path) {
            progress[item.id] = nil
            favorites.remove(item.id)
        }
        persistProgress()
        persistFavorites()
        try? FileManager.default.removeItem(at: folderURL(path))
        reload()
    }

    func rename(_ item: VideoItem, to newName: String) {
        let clean = newName.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "/", with: "-")
        guard !clean.isEmpty, clean != item.title else { return }
        let target = Library.uniqueURL(for: clean + (item.url.pathExtension.isEmpty ? "" : "." + item.url.pathExtension),
                                       in: item.url.deletingLastPathComponent())
        guard (try? FileManager.default.moveItem(at: item.url, to: target)) != nil else {
            message = "Couldn't rename the file."
            return
        }
        // Move matching subtitles too
        for sub in externalSubtitles(for: item) where sub.deletingPathExtension().lastPathComponent.hasPrefix(item.title) {
            let suffix = String(sub.lastPathComponent.dropFirst(item.title.count))
            try? FileManager.default.moveItem(at: sub, to: sub.deletingLastPathComponent().appendingPathComponent(clean + suffix))
        }
        let newID = item.folder.isEmpty ? target.lastPathComponent : item.folder + "/" + target.lastPathComponent
        if let p = progress.removeValue(forKey: item.id) { progress[newID] = p; persistProgress() }
        if favorites.remove(item.id) != nil { favorites.insert(newID); persistFavorites() }
        if let info = mediaInfo.removeValue(forKey: item.id) { mediaInfo[newID] = info; persistMediaInfo() }
        reload()
    }

    // MARK: - Favorites

    func isFavorite(_ item: VideoItem) -> Bool { favorites.contains(item.id) }

    func toggleFavorite(_ item: VideoItem) {
        if favorites.contains(item.id) { favorites.remove(item.id) } else { favorites.insert(item.id) }
        persistFavorites()
    }

    private func persistFavorites() {
        UserDefaults.standard.set(Array(favorites), forKey: "favorites")
    }

    var favoriteItems: [VideoItem] { items.filter { favorites.contains($0.id) } }

    var recentlyAdded: [VideoItem] { items.sorted { $0.modified > $1.modified } }

    // MARK: - Media info (remembered from playback)

    func saveMediaInfo(_ info: MediaInfo, for item: VideoItem) {
        guard mediaInfo[item.id] != info else { return }
        mediaInfo[item.id] = info
        persistMediaInfo()
    }

    private func persistMediaInfo() {
        if let data = try? JSONEncoder().encode(mediaInfo) {
            UserDefaults.standard.set(data, forKey: "mediaInfo.v1")
        }
    }

    // MARK: - Playback entry

    func play(_ item: VideoItem, queue: [VideoItem]? = nil) {
        self.queue = queue
        nowPlaying = item
    }

    func playAll(in path: String, shuffled: Bool = false) {
        var list = videos(under: path).sorted { $0.relativePath.localizedStandardCompare($1.relativePath) == .orderedAscending }
        if shuffled { list.shuffle() }
        guard let first = list.first else { return }
        play(first, queue: list)
    }

    private func applySort() {
        switch sort {
        case .recent: items.sort { $0.modified > $1.modified }
        case .name: items.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
        case .size: items.sort { $0.size > $1.size }
        }
    }

    /// In-progress videos plus "up next": the following episode of a folder whose last
    /// watched episode was finished (like Infuse's Up Next).
    var continueWatching: [VideoItem] {
        var entries: [(VideoItem, Date)] = []
        for item in items {
            if let p = progress[item.id], p.position > 10, !p.isFinished { entries.append((item, p.updated)) }
        }
        var byFolder: [String: [VideoItem]] = [:]
        for item in items { byFolder[item.folder, default: []].append(item) }
        for (_, list) in byFolder where list.count > 1 {
            let sorted = list.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            // Most recently finished episode in this folder
            guard let last = sorted.compactMap({ i -> (Int, Date)? in
                guard let idx = sorted.firstIndex(of: i), let p = progress[i.id], p.isFinished else { return nil }
                return (idx, p.updated)
            }).max(by: { $0.1 < $1.1 }) else { continue }
            let nextIndex = last.0 + 1
            guard nextIndex < sorted.count else { continue }
            let next = sorted[nextIndex]
            if progress[next.id] == nil { entries.append((next, last.1)) }
        }
        return entries.sorted { $0.1 > $1.1 }.map(\.0)
    }

    func isUpNext(_ item: VideoItem) -> Bool { progress[item.id] == nil }

    // MARK: - Progress

    func startTime(for item: VideoItem) -> Double {
        guard let p = progress[item.id], p.position > 10, !p.isFinished else { return 0 }
        return max(0, p.position - 3)
    }

    func saveProgress(for item: VideoItem, position: Double, duration: Double, quiet: Bool = false) {
        guard duration > 1, position >= 0 else { return }
        quietProgress = quiet
        progress[item.id] = WatchProgress(position: position, duration: duration, updated: Date())
        quietProgress = false
        persistProgress()
    }

    func resetProgress(for item: VideoItem) {
        progress[item.id] = nil
        persistProgress()
    }

    func isWatched(_ item: VideoItem) -> Bool { progress[item.id]?.isFinished == true }

    func markUnwatched(_ item: VideoItem) { resetProgress(for: item) }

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

    func importFiles(_ urls: [URL], into path: String = "") {
        guard !urls.isEmpty else { return }
        isImporting = true
        let dest = folderURL(path)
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
            var rel = final.standardizedFileURL.path
            let root = documents.standardizedFileURL.path
            if rel.hasPrefix(root) { rel.removeFirst(root.count) }
            if rel.hasPrefix("/") { rel.removeFirst() }
            if rel.isEmpty { rel = final.lastPathComponent }
            nowPlaying = items.first { $0.relativePath == rel } ?? VideoItem(url: final, relativePath: rel,
                                                                             size: Int64(values?.fileSize ?? 0), modified: Date())
        } else {
            message = "Added \(final.lastPathComponent)."
        }
    }

    func delete(_ item: VideoItem) {
        try? FileManager.default.removeItem(at: item.url)
        progress[item.id] = nil
        persistProgress()
        favorites.remove(item.id)
        persistFavorites()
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
