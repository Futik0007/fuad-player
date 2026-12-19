import Foundation

/// The text subtitles of video files, read once (all tracks in one pass) and kept on disk.
/// AirPlay serves them to the TV at once (Samsung gives up on subtitles that come late, and waits
/// for them before starting) and translation doesn't read the file again.
final class SubtitleCache: @unchecked Sendable {
    static let shared = SubtitleCache()

    private let lock = NSLock()
    private var memory: [String: [Int32: [SubtitleCue]]] = [:]
    private var running: [String: DispatchGroup] = [:]
    private let folder: URL = {
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Subtitles", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    private func key(_ url: URL) -> String {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
        let name = String(url.deletingPathExtension().lastPathComponent.prefix(80))
        let size = values?.fileSize ?? 0
        let time = Int(values?.contentModificationDate?.timeIntervalSince1970 ?? 0)
        return "\(name)-\(size)-\(time)".replacingOccurrences(of: "/", with: "_")
    }

    /// All tracks if they were read already (memory or disk), without waiting.
    func tracks(for url: URL) -> [Int32: [SubtitleCue]]? {
        let k = key(url)
        lock.lock()
        if let tracks = memory[k] { lock.unlock(); return tracks }
        lock.unlock()
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(k + ".json")),
              let decoded = try? JSONDecoder().decode([String: [SubtitleCue]].self, from: data) else { return nil }
        var tracks: [Int32: [SubtitleCue]] = [:]
        for (stream, cues) in decoded { if let i = Int32(stream) { tracks[i] = cues } }
        remember(k, tracks)
        return tracks
    }

    private func remember(_ k: String, _ tracks: [Int32: [SubtitleCue]]) {
        lock.lock()
        if memory.count >= 4 { memory.removeAll() }
        memory[k] = tracks
        lock.unlock()
    }


    /// Reads the file's subtitles in the background (once per file; later calls return at once).
    func prepare(_ url: URL, qos: DispatchQoS.QoSClass = .utility) {
        guard tracks(for: url) == nil else { return }
        let k = key(url)
        lock.lock()
        if running[k] != nil { lock.unlock(); return }
        let group = DispatchGroup()
        group.enter()
        running[k] = group
        lock.unlock()
        DispatchQueue.global(qos: qos).async { [self] in
            var tracks: [Int32: [SubtitleCue]] = [:]
            if let found = try? SubtitleExtractor.extractAll(from: url) {
                tracks = found
                var encoded: [String: [SubtitleCue]] = [:]
                for (stream, cues) in found { encoded[String(stream)] = cues }
                if let data = try? JSONEncoder().encode(encoded) {
                    try? data.write(to: folder.appendingPathComponent(k + ".json"), options: .atomic)
                }
            }
            remember(k, tracks)
            lock.lock()
            running[k] = nil
            lock.unlock()
            group.leave()
        }
    }

    /// Cues of one track, waiting up to `timeout` seconds if they are still being read.
    func cues(for url: URL, stream: Int32, timeout: Double) -> [SubtitleCue]? {
        if let tracks = tracks(for: url) { return tracks[stream] ?? [] }
        prepare(url, qos: .userInitiated)
        lock.lock()
        let group = running[key(url)]
        lock.unlock()
        if let group { _ = group.wait(timeout: .now() + timeout) }
        return tracks(for: url).map { $0[stream] ?? [] }
    }
}
