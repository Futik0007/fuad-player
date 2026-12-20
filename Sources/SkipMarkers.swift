import CryptoKit
import Foundation

/// Where an intro, recap or end credits start and stop, like Infuse 8.4+ shows "Skip Intro" / "Skip Credits".
/// Infuse doesn't detect them itself: it asks two free community databases, keyed by the show's id plus
/// season / episode. We do the same:
/// - TheIntroDB (api.theintrodb.org/v4/media): TVDB / TMDB / IMDb id, picks the release version by duration.
/// - IntroDB (api.introdb.app/segments): IMDb id.
/// Asked once when an episode starts playing (two small requests), then kept on disk for 30 days;
/// "nothing found" is asked again after a day. Chapters named Intro / Credits in the file still win.
struct SkipMarker: Codable, Equatable, Sendable {
    enum Kind: String, Codable, Sendable { case intro, recap, credits }
    let kind: Kind
    let start: Double
    let end: Double
}

enum SkipMarkers {
    struct IDs: Sendable {
        var tvdb: Int?
        var tmdb: Int?
        var imdb: String?
        var isEmpty: Bool { tvdb == nil && tmdb == nil && imdb == nil }
    }

    struct Result: Sendable {
        var markers: [SkipMarker]
        var source: String
    }

    private struct Saved: Codable {
        var markers: [SkipMarker]
        var source: String
        var date: Date
    }

    private static let folder: URL = {
        let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("SkipMarkers", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }()

    private static func file(_ key: String) -> URL {
        let hash = Insecure.MD5.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined()
        return folder.appendingPathComponent(hash + ".json")
    }

    /// The markers for one file. `ids` come from the show info (TVmaze / TMDB); `resolve` finds them when
    /// the saved show info is older than this feature.
    static func markers(key: String, ids known: IDs, season: Int?, episode: Int?, duration: Double,
                        resolve: @Sendable () async -> IDs?) async -> Result {
        let url = file(key)
        if let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            let age = Date().timeIntervalSince(saved.date)
            if !saved.markers.isEmpty, age < 30 * 86400 { return Result(markers: saved.markers, source: saved.source + " (saved)") }
            if saved.markers.isEmpty, age < 86400 { return Result(markers: [], source: saved.source) }
        }
        var ids = known
        if ids.isEmpty || (ids.imdb == nil && ids.tvdb == nil), let found = await resolve() {
            ids.tvdb = ids.tvdb ?? found.tvdb
            ids.tmdb = ids.tmdb ?? found.tmdb
            ids.imdb = ids.imdb ?? found.imdb
        }
        guard !ids.isEmpty, (season == nil) == (episode == nil) else {
            return Result(markers: [], source: "show not identified")
        }
        async let a = theIntroDB(ids, season: season, episode: episode, duration: duration)
        async let b = introDB(ids, season: season, episode: episode, duration: duration)
        let (tidb, idb) = await (a, b)
        if tidb == nil, idb == nil { return Result(markers: [], source: "no connection") } // not saved: try next time
        // Per kind: TheIntroDB first (bigger, matched to this release's length), IntroDB fills the gaps.
        var markers: [SkipMarker] = []
        var sources: [String] = []
        for kind in [SkipMarker.Kind.recap, .intro, .credits] {
            if let found = tidb?.filter({ $0.kind == kind }), !found.isEmpty {
                markers += found
                if !sources.contains("TheIntroDB") { sources.append("TheIntroDB") }
            } else if let found = idb?.filter({ $0.kind == kind }), !found.isEmpty {
                markers += found
                if !sources.contains("IntroDB") { sources.append("IntroDB") }
            }
        }
        markers.sort { $0.start < $1.start }
        let source = markers.isEmpty ? "not in the databases yet"
            : sources.joined(separator: " + ") + " · " + markers.map(\.kind.rawValue).joined(separator: ", ")
        if let data = try? JSONEncoder().encode(Saved(markers: markers, source: source, date: Date())) {
            try? data.write(to: url, options: .atomic)
        }
        return Result(markers: markers, source: source)
    }

    // MARK: - The two databases

    /// nil = no answer (network); [] = answered, nothing there.
    private static func theIntroDB(_ ids: IDs, season: Int?, episode: Int?, duration: Double) async -> [SkipMarker]? {
        var c = URLComponents(string: "https://api.theintrodb.org/v4/media")!
        var q: [URLQueryItem] = []
        if let tvdb = ids.tvdb { q.append(.init(name: "tvdb_id", value: String(tvdb))) }
        else if let tmdb = ids.tmdb { q.append(.init(name: "tmdb_id", value: String(tmdb))) }
        else if let imdb = ids.imdb { q.append(.init(name: "imdb_id", value: imdb)) }
        if let season, let episode {
            q.append(.init(name: "season", value: String(season)))
            q.append(.init(name: "episode", value: String(episode)))
        }
        q.append(.init(name: "duration_ms", value: String(Int(duration * 1000))))
        c.queryItems = q
        guard let url = c.url else { return nil }
        let (code, json) = await get(url)
        if code == 404 || code == 400 || code == 422 { return [] }
        guard let json = json as? [String: Any] else { return nil }
        var out: [SkipMarker] = []
        func read(_ name: String, as kind: SkipMarker.Kind, opensAtStart: Bool) {
            for s in json[name] as? [[String: Any]] ?? [] {
                let startMs = s["start_ms"] as? Double
                let endMs = s["end_ms"] as? Double
                if endMs == 0 { continue } // "none"
                let start = startMs.map { $0 / 1000 } ?? (opensAtStart ? 0 : -1)
                let end = endMs.map { $0 / 1000 } ?? (opensAtStart ? -1 : duration)
                if let m = valid(kind, start, end, duration) { out.append(m) }
            }
        }
        read("recap", as: .recap, opensAtStart: true)
        read("intro", as: .intro, opensAtStart: true)
        read("credits", as: .credits, opensAtStart: false)
        read("preview", as: .credits, opensAtStart: false) // "next time on…" after the credits
        return joinCredits(out)
    }

    private static func introDB(_ ids: IDs, season: Int?, episode: Int?, duration: Double) async -> [SkipMarker]? {
        guard let imdb = ids.imdb else { return [] }
        var c = URLComponents(string: "https://api.introdb.app/segments")!
        var q = [URLQueryItem(name: "imdb_id", value: imdb)]
        if let season, let episode {
            q.append(.init(name: "season", value: String(season)))
            q.append(.init(name: "episode", value: String(episode)))
        } else {
            q.append(.init(name: "is_movie", value: "true"))
        }
        c.queryItems = q
        guard let url = c.url else { return nil }
        let (code, json) = await get(url)
        if code == 404 || code == 400 { return [] }
        guard let json = json as? [String: Any] else { return nil }
        var out: [SkipMarker] = []
        func read(_ name: String, as kind: SkipMarker.Kind, opensAtStart: Bool) {
            guard let s = json[name] as? [String: Any] else { return }
            let start = (s["start_sec"] as? Double) ?? (opensAtStart ? 0 : -1)
            let end = (s["end_sec"] as? Double) ?? (opensAtStart ? -1 : duration)
            if let m = valid(kind, start, end, duration) { out.append(m) }
        }
        read("recap", as: .recap, opensAtStart: true)
        read("intro", as: .intro, opensAtStart: true)
        read("outro", as: .credits, opensAtStart: false)
        return out
    }

    /// Drops what can't be right for this file: backwards, a few seconds long, past the end.
    private static func valid(_ kind: SkipMarker.Kind, _ start: Double, _ end: Double, _ duration: Double) -> SkipMarker? {
        guard start >= 0, end > 0 else { return nil }
        let e = min(end, duration)
        guard e - start >= 3, start < duration - 2 else { return nil }
        // An intro or recap that takes half the episode is another release's numbers.
        if kind != .credits, e - start > max(240, duration * 0.3) { return nil }
        return SkipMarker(kind: kind, start: start, end: e)
    }

    /// Credits followed (within a few seconds) by a preview become one "Skip Credits".
    private static func joinCredits(_ list: [SkipMarker]) -> [SkipMarker] {
        let others = list.filter { $0.kind != .credits }
        var credits = list.filter { $0.kind == .credits }.sorted { $0.start < $1.start }
        var joined: [SkipMarker] = []
        while let first = credits.first {
            credits.removeFirst()
            var m = first
            while let next = credits.first, next.start <= m.end + 5 {
                m = SkipMarker(kind: .credits, start: m.start, end: max(m.end, next.end))
                credits.removeFirst()
            }
            joined.append(m)
        }
        return others + joined
    }

    private static func get(_ url: URL) async -> (Int, Any?) {
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("FuadPlayer/2 (iOS)", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request) else { return (0, nil) }
        let code = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else { return (code, nil) }
        return (code, try? JSONSerialization.jsonObject(with: data))
    }
}
