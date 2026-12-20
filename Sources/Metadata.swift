import Combine
import Foundation
import SwiftUI

/// Online information like Infuse shows it: the real show / movie name, the episode title, an
/// overview and artwork. "GOT.S02E01.BDRip.1080p" → "Game of Thrones", "S2 • E1 - The North Remembers".
/// TV shows come from TVmaze (free, no key), movies from the iTunes Search API. Looked up once per
/// file and kept on disk; a file that wasn't found is tried again after three days.
struct MediaMetadata: Codable, Equatable {
    var title: String
    var episodeTitle: String?
    /// The episode's overview for episodes, otherwise the show / movie overview.
    var overview: String?
    var showOverview: String?
    var posterURL: URL?
    var backdropURL: URL?
    /// Episode picture (16:9).
    var stillURL: URL?
    var year: Int?
    var genres: [String] = []
    var rating: Double?
    var runtime: Int?
    var airDate: String?
    var source: String
    // TMDB only (like Infuse): title logo, age rating ("TV-MA"), cast.
    var logoURL: URL?
    var contentRating: String?
    var cast: [CastMember]?
    // The show's / movie's ids (for Skip Intro / Credits, see SkipMarkers).
    var tvdbID: Int?
    var tmdbID: Int?
    var imdbID: String?

    var skipIDs: SkipMarkers.IDs { SkipMarkers.IDs(tvdb: tvdbID, tmdb: tmdbID, imdb: imdbID) }
}

struct CastMember: Codable, Equatable, Hashable {
    var name: String
    var character: String?
    var photoURL: URL?
}

@MainActor
final class MetadataStore: ObservableObject {
    static let shared = MetadataStore()

    @Published private(set) var byItem: [String: MediaMetadata] = [:]
    private var misses: [String: Date] = [:]
    /// Why the last lookup of a file failed (shown in Playback Info).
    private var problems: [String: String] = [:]
    nonisolated(unsafe) private static var lastProblem: String?
    private var queue: [VideoItem] = []
    private var running = false
    /// Shows already downloaded in this session, by search text (all episodes of a season share one lookup).
    private var showCache: [String: TVShow?] = [:]
    private var tmdbShowCache: [String: TMDBShow?] = [:]
    private var tmdbSeasonCache: [String: [Int: TMDBEpisode]] = [:]
    /// Every file seen, so a new TMDB key can look them all up again.
    private var known: [String: VideoItem] = [:]

    private var tmdbKey: String? {
        let key = AppSettings.shared.tmdbKey
        return key.isEmpty ? nil : key
    }
    private let fileURL: URL

    private struct Saved: Codable {
        var items: [String: MediaMetadata]
        var misses: [String: Date]
    }

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        fileURL = dir.appendingPathComponent("metadata.v1.json")
        if let data = try? Data(contentsOf: fileURL), let saved = try? JSONDecoder().decode(Saved.self, from: data) {
            byItem = saved.items
            misses = saved.misses
        }
    }

    func metadata(for item: VideoItem) -> MediaMetadata? { byItem[item.id] }

    /// "TVmaze · Game of Thrones", "looking up…", "not found (…)".
    func status(for item: VideoItem) -> String {
        if let found = byItem[item.id] {
            return "\(found.source) · \(found.title)" + (found.episodeTitle.map { " · \($0)" } ?? "")
        }
        if queue.contains(where: { $0.id == item.id }) || running { return "looking up…" }
        if misses[item.id] != nil {
            let tried = Self.showQueries(for: item).joined(separator: ", ")
            return "not found (\(problems[item.id] ?? "no match")) · tried: \(tried)"
        }
        return "not looked up yet"
    }

    /// Looks up the files that have no information yet (in the background, one after another).
    func lookUp(_ items: [VideoItem]) {
        let retryAfter: TimeInterval = 3 * 86400
        let waiting = Set(queue.map(\.id))
        let wantTMDB = tmdbKey != nil
        for item in items { known[item.id] = item }
        for item in items where !waiting.contains(item.id) {
            if let found = byItem[item.id], !(wantTMDB && found.source != "TMDB") { continue }
            if let missed = misses[item.id], Date().timeIntervalSince(missed) < retryAfter { continue }
            queue.append(item)
        }
        guard !running, !queue.isEmpty else { return }
        running = true
        Task { await run() }
    }

    /// The TMDB key was added / changed / removed: look everything up again.
    func sourceChanged() {
        misses = [:]
        problems = [:]
        showCache = [:]
        tmdbShowCache = [:]
        tmdbSeasonCache = [:]
        if tmdbKey == nil { byItem = byItem.filter { $0.value.source != "TMDB" } }
        save()
        lookUp(Array(known.values))
    }

    /// Forget and look up again (e.g. after renaming a file).
    func refresh(_ item: VideoItem) {
        byItem[item.id] = nil
        misses[item.id] = nil
        showCache = [:]
        lookUp([item])
    }

    private func run() async {
        while !queue.isEmpty {
            let item = queue.removeFirst()
            Self.lastProblem = nil
            if let found = await fetch(item) {
                byItem[item.id] = found
                misses[item.id] = nil
                problems[item.id] = nil
            } else {
                // Keep older (TVmaze) info if a TMDB lookup failed.
                misses[item.id] = Date()
                problems[item.id] = Self.lastProblem
            }
            save()
        }
        running = false
    }

    private func save() {
        let saved = Saved(items: byItem, misses: misses)
        let url = fileURL
        Task.detached(priority: .utility) {
            if let data = try? JSONEncoder().encode(saved) { try? data.write(to: url, options: .atomic) }
        }
    }

    // MARK: - Looking up one file

    private func fetch(_ item: VideoItem) async -> MediaMetadata? {
        let media = item.media
        if let key = tmdbKey {
            if let season = media.season, let episode = media.episode {
                for query in Self.showQueries(for: item) {
                    guard let show = await tmdbShow(query, key: key) else { continue }
                    let episodes = await tmdbSeason(show.id, season: season, key: key)
                    return show.metadata(episode: episodes[episode])
                }
            } else if media.episode == nil, let movie = await Self.tmdbMovie(title: media.title, year: media.year, key: key) {
                return movie
            }
            // Not on TMDB (or no network): fall back to TVmaze / iTunes below.
        }
        if let season = media.season, let episode = media.episode {
            for query in Self.showQueries(for: item) {
                guard let show = await show(for: query) else { continue }
                return show.metadata(season: season, episode: episode)
            }
            return nil
        }
        if media.episode == nil {
            return await movie(title: media.title, year: media.year)
        }
        return nil
    }

    /// What to search for: well-known short names first ("GOT" → "Game of Thrones"), then the name in
    /// the file, then the folder names (a folder called "Game of Thrones/Season 2" helps a lot).
    static func showQueries(for item: VideoItem) -> [String] {
        var result: [String] = []
        func add(_ text: String) {
            let t = text.trimmingCharacters(in: .whitespaces)
            guard t.count >= 2, !result.contains(where: { $0.caseInsensitiveCompare(t) == .orderedSame }) else { return }
            result.append(t)
        }
        let title = item.media.title
        if let full = aliases[title.lowercased().replacingOccurrences(of: " ", with: "")] { add(full) }
        let isAcronym = title.count <= 5 && !title.contains(" ")
        if !isAcronym { add(title) }
        for folder in item.folder.split(separator: "/").reversed() {
            let name = MediaName.parse(String(folder)).title
            let lower = name.lowercased()
            if genericFolders.contains(lower) { continue }
            if lower.range(of: "^(season|sezon|staffel|saison|s)\\s*\\d+$", options: .regularExpression) != nil { continue }
            if let full = aliases[lower.replacingOccurrences(of: " ", with: "")] { add(full) }
            add(name)
        }
        if isAcronym { add(title) }
        return result
    }

    private static let genericFolders: Set<String> = [
        "tv", "tv shows", "shows", "series", "diziler", "dizi", "movies", "movie", "films", "filmler", "film",
        "downloads", "download", "videos", "video", "inbox", "imported", "new folder",
    ]

    /// Short names people use in file names.
    private static let aliases: [String: String] = [
        "got": "Game of Thrones", "hotd": "House of the Dragon", "twd": "The Walking Dead", "bb": "Breaking Bad",
        "bcs": "Better Call Saul", "himym": "How I Met Your Mother", "tbbt": "The Big Bang Theory",
        "aot": "Attack on Titan", "snk": "Attack on Titan", "rop": "The Rings of Power", "trop": "The Rings of Power",
        "lotr": "The Lord of the Rings", "st": "Stranger Things", "tlou": "The Last of Us", "suits": "Suits",
        "b99": "Brooklyn Nine-Nine", "iasip": "It's Always Sunny in Philadelphia", "wd": "The Walking Dead",
        "ftwd": "Fear the Walking Dead", "tsp": "The Sopranos", "mrrobot": "Mr. Robot", "hoc": "House of Cards",
        "tgw": "The Good Wife", "agot": "Game of Thrones", "pb": "Prison Break", "lcdp": "Money Heist",
    ]

    // MARK: TVmaze

    struct TVShow {
        var name: String
        var summary: String?
        var poster: URL?
        var backdrop: URL?
        var year: Int?
        var genres: [String]
        var rating: Double?
        var episodes: [Int: [Int: Episode]] // season → number → episode
        var tvdb: Int?
        var imdb: String?

        struct Episode {
            var name: String?
            var summary: String?
            var image: URL?
            var airDate: String?
            var runtime: Int?
        }

        func metadata(season: Int, episode: Int) -> MediaMetadata {
            let ep = episodes[season]?[episode]
            return MediaMetadata(
                title: name, episodeTitle: ep?.name, overview: ep?.summary ?? summary, showOverview: summary,
                posterURL: poster, backdropURL: backdrop ?? ep?.image, stillURL: ep?.image, year: year,
                genres: genres, rating: rating, runtime: ep?.runtime, airDate: ep?.airDate, source: "TVmaze",
                tvdbID: tvdb, imdbID: imdb)
        }
    }

    private func show(for query: String) async -> TVShow? {
        let key = query.lowercased()
        if let cached = showCache[key] { return cached }
        let found = await Self.loadShow(query: query)
        showCache[key] = found
        return found
    }

    nonisolated private static func loadShow(query: String) async -> TVShow? {
        guard let q = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://api.tvmaze.com/singlesearch/shows?q=\(q)&embed=episodes"),
              let json = await getJSON(url) as? [String: Any],
              let id = json["id"] as? Int, let name = json["name"] as? String
        else { return nil }
        // singlesearch is fuzzy: make sure the result is really about what we searched for.
        guard similar(name, query) else {
            lastProblem = "TVmaze answered \"\(name)\" for \"\(query)\""
            return nil
        }

        var show = TVShow(
            name: name,
            summary: cleanHTML(json["summary"] as? String),
            poster: imageURL(json["image"]),
            backdrop: nil,
            year: (json["premiered"] as? String).flatMap { Int($0.prefix(4)) },
            genres: json["genres"] as? [String] ?? [],
            rating: (json["rating"] as? [String: Any])?["average"] as? Double,
            episodes: [:],
            tvdb: (json["externals"] as? [String: Any])?["thetvdb"] as? Int,
            imdb: (json["externals"] as? [String: Any])?["imdb"] as? String)
        let episodes = ((json["_embedded"] as? [String: Any])?["episodes"] as? [[String: Any]]) ?? []
        for e in episodes {
            guard let season = e["season"] as? Int, let number = e["number"] as? Int else { continue }
            show.episodes[season, default: [:]][number] = TVShow.Episode(
                name: e["name"] as? String, summary: cleanHTML(e["summary"] as? String),
                image: imageURL(e["image"]), airDate: e["airdate"] as? String, runtime: e["runtime"] as? Int)
        }
        // Landscape background picture (like Infuse's backdrop).
        try? await Task.sleep(nanoseconds: 400_000_000) // TVmaze: max 20 requests / 10 s
        if let imagesURL = URL(string: "https://api.tvmaze.com/shows/\(id)/images"),
           let images = await getJSON(imagesURL) as? [[String: Any]] {
            let backgrounds = images.filter { $0["type"] as? String == "background" }
            let pick = backgrounds.first { $0["main"] as? Bool == true } ?? backgrounds.first
            if let res = pick?["resolutions"] as? [String: Any] {
                show.backdrop = imageURL(res["original"]) ?? imageURL(res["medium"])
            }
        }
        return show
    }

    // MARK: TMDB (with the user's own key)

    struct TMDBShow {
        var id: Int
        var base: MediaMetadata

        func metadata(episode: TMDBEpisode?) -> MediaMetadata {
            var m = base
            if let episode {
                m.episodeTitle = episode.name
                m.overview = episode.overview ?? base.showOverview
                m.stillURL = episode.still
                m.airDate = episode.airDate
                m.runtime = episode.runtime ?? base.runtime
                if let r = episode.rating, r > 0 { m.rating = r }
            }
            return m
        }
    }

    struct TMDBEpisode {
        var name: String?
        var overview: String?
        var still: URL?
        var airDate: String?
        var runtime: Int?
        var rating: Double?
    }

    private func tmdbShow(_ query: String, key: String) async -> TMDBShow? {
        let cacheKey = query.lowercased()
        if let cached = tmdbShowCache[cacheKey] { return cached }
        let found = await Self.loadTMDBShow(query: query, key: key)
        tmdbShowCache[cacheKey] = found
        return found
    }

    private func tmdbSeason(_ id: Int, season: Int, key: String) async -> [Int: TMDBEpisode] {
        let cacheKey = "\(id)-\(season)"
        if let cached = tmdbSeasonCache[cacheKey] { return cached }
        var episodes: [Int: TMDBEpisode] = [:]
        if let json = await Self.tmdbGet("tv/\(id)/season/\(season)", [:], key: key) as? [String: Any] {
            for e in json["episodes"] as? [[String: Any]] ?? [] {
                guard let number = e["episode_number"] as? Int else { continue }
                episodes[number] = TMDBEpisode(
                    name: e["name"] as? String, overview: nonEmpty(e["overview"]),
                    still: Self.tmdbImage(e["still_path"], size: "w780"), airDate: e["air_date"] as? String,
                    runtime: e["runtime"] as? Int, rating: e["vote_average"] as? Double)
            }
        }
        tmdbSeasonCache[cacheKey] = episodes
        return episodes
    }

    private func nonEmpty(_ value: Any?) -> String? {
        guard let text = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return nil }
        return text
    }

    nonisolated private static func loadTMDBShow(query: String, key: String) async -> TMDBShow? {
        guard let search = await tmdbGet("search/tv", ["query": query], key: key) as? [String: Any],
              let results = search["results"] as? [[String: Any]]
        else { return nil }
        let hit = results.first { similar($0["name"] as? String ?? "", query) || similar($0["original_name"] as? String ?? "", query) }
        guard let hit, let id = hit["id"] as? Int else {
            lastProblem = results.isEmpty ? "TMDB: nothing for \"\(query)\"" : "TMDB: no close match for \"\(query)\""
            return nil
        }
        guard let json = await tmdbGet("tv/\(id)", ["append_to_response": "content_ratings,images,credits,external_ids",
                                                     "include_image_language": "en,null"], key: key) as? [String: Any]
        else { return nil }
        let ratings = (json["content_ratings"] as? [String: Any])?["results"] as? [[String: Any]] ?? []
        let rating = (ratings.first { $0["iso_3166_1"] as? String == "US" } ?? ratings.first { $0["iso_3166_1"] as? String == "TR" } ?? ratings.first)?["rating"] as? String
        let base = MediaMetadata(
            title: json["name"] as? String ?? query, episodeTitle: nil,
            overview: (json["overview"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            showOverview: (json["overview"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            posterURL: tmdbImage(json["poster_path"], size: "w780"),
            backdropURL: tmdbImage(json["backdrop_path"], size: "w1280"),
            stillURL: nil,
            year: (json["first_air_date"] as? String).flatMap { Int($0.prefix(4)) },
            genres: (json["genres"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String },
            rating: json["vote_average"] as? Double,
            runtime: (json["episode_run_time"] as? [Int])?.first,
            airDate: nil, source: "TMDB",
            logoURL: logo(json["images"]), contentRating: rating.flatMap { $0.isEmpty ? nil : $0 },
            cast: cast(json["credits"]),
            tvdbID: (json["external_ids"] as? [String: Any])?["tvdb_id"] as? Int, tmdbID: id,
            imdbID: ((json["external_ids"] as? [String: Any])?["imdb_id"] as? String).flatMap { $0.isEmpty ? nil : $0 })
        return TMDBShow(id: id, base: base)
    }

    nonisolated private static func tmdbMovie(title: String, year: Int?, key: String) async -> MediaMetadata? {
        var params = ["query": title]
        if let year { params["year"] = String(year) }
        guard let search = await tmdbGet("search/movie", params, key: key) as? [String: Any],
              let results = search["results"] as? [[String: Any]]
        else { return nil }
        let hit = results.first { similar($0["title"] as? String ?? "", title) || similar($0["original_title"] as? String ?? "", title) }
        guard let hit, let id = hit["id"] as? Int,
              let json = await tmdbGet("movie/\(id)", ["append_to_response": "release_dates,images,credits",
                                                         "include_image_language": "en,null"], key: key) as? [String: Any]
        else { return nil }
        let countries = (json["release_dates"] as? [String: Any])?["results"] as? [[String: Any]] ?? []
        let us = countries.first { $0["iso_3166_1"] as? String == "US" } ?? countries.first
        let certification = (us?["release_dates"] as? [[String: Any]] ?? [])
            .compactMap { $0["certification"] as? String }.first { !$0.isEmpty }
        let overview = (json["overview"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        return MediaMetadata(
            title: json["title"] as? String ?? title, episodeTitle: nil, overview: overview, showOverview: nil,
            posterURL: tmdbImage(json["poster_path"], size: "w780"),
            backdropURL: tmdbImage(json["backdrop_path"], size: "w1280"), stillURL: nil,
            year: (json["release_date"] as? String).flatMap { Int($0.prefix(4)) },
            genres: (json["genres"] as? [[String: Any]] ?? []).compactMap { $0["name"] as? String },
            rating: json["vote_average"] as? Double, runtime: json["runtime"] as? Int, airDate: json["release_date"] as? String,
            source: "TMDB", logoURL: logo(json["images"]), contentRating: certification, cast: cast(json["credits"]),
            tmdbID: id, imdbID: (json["imdb_id"] as? String).flatMap { $0.isEmpty ? nil : $0 })
    }

    nonisolated private static func tmdbGet(_ path: String, _ params: [String: String], key: String) async -> Any? {
        var components = URLComponents(string: "https://api.themoviedb.org/3/\(path)")
        components?.queryItems = [URLQueryItem(name: "api_key", value: key), URLQueryItem(name: "language", value: "en-US")]
            + params.map { URLQueryItem(name: $0.key, value: $0.value) }
        guard let url = components?.url else { return nil }
        let json = await getJSON(url)
        if json == nil, lastProblem?.contains("401") == true { lastProblem = "TMDB: the API key was refused (401)" }
        return json
    }

    nonisolated private static func tmdbImage(_ path: Any?, size: String) -> URL? {
        guard let path = path as? String, !path.isEmpty else { return nil }
        return URL(string: "https://image.tmdb.org/t/p/\(size)\(path)")
    }

    /// The show's title artwork ("GAME OF THRONES" logo), English or language-neutral first.
    nonisolated private static func logo(_ images: Any?) -> URL? {
        let logos = (images as? [String: Any])?["logos"] as? [[String: Any]] ?? []
        let pick = logos.first { $0["iso_639_1"] as? String == "en" } ?? logos.first
        return tmdbImage(pick?["file_path"], size: "w500")
    }

    nonisolated private static func cast(_ credits: Any?) -> [CastMember]? {
        let list = (credits as? [String: Any])?["cast"] as? [[String: Any]] ?? []
        let members = list.prefix(15).compactMap { c -> CastMember? in
            guard let name = c["name"] as? String else { return nil }
            return CastMember(name: name, character: (c["character"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                              photoURL: tmdbImage(c["profile_path"], size: "w185"))
        }
        return members.isEmpty ? nil : members
    }

    // MARK: iTunes (movies)

    nonisolated private func movie(title: String, year: Int?) async -> MediaMetadata? {
        guard let q = title.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
              let url = URL(string: "https://itunes.apple.com/search?term=\(q)&media=movie&entity=movie&limit=15"),
              let json = await Self.getJSON(url) as? [String: Any],
              let results = json["results"] as? [[String: Any]]
        else { return nil }
        func resultYear(_ r: [String: Any]) -> Int? { (r["releaseDate"] as? String).flatMap { Int($0.prefix(4)) } }
        let matching = results.filter { ($0["trackName"] as? String).map { Self.similar($0, title) } ?? false }
        var pick: [String: Any]?
        if let year {
            pick = matching.first(where: { resultYear($0) == year })
                ?? matching.first(where: { resultYear($0).map { abs($0 - year) <= 1 } ?? false })
        } else {
            pick = matching.first
        }
        guard let pick, let name = pick["trackName"] as? String else { return nil }
        let art = (pick["artworkUrl100"] as? String)?.replacingOccurrences(of: "100x100bb", with: "1000x1000bb")
        let minutes = (pick["trackTimeMillis"] as? Double).map { Int($0 / 60000) }
        return MediaMetadata(
            title: name, episodeTitle: nil,
            overview: pick["longDescription"] as? String ?? pick["shortDescription"] as? String, showOverview: nil,
            posterURL: art.flatMap(URL.init(string:)), backdropURL: nil, stillURL: nil, year: resultYear(pick),
            genres: (pick["primaryGenreName"] as? String).map { [$0] } ?? [], rating: nil, runtime: minutes,
            airDate: nil, source: "iTunes")
    }

    // MARK: Helpers

    nonisolated private static func getJSON(_ url: URL) async -> Any? {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("FuadPlayer/1.0", forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200 else {
                if code != 404 { lastProblem = "HTTP \(code) from \(url.host ?? "")" }
                return nil
            }
            return try JSONSerialization.jsonObject(with: data)
        } catch {
            lastProblem = error.localizedDescription
            return nil
        }
    }

    nonisolated private static func imageURL(_ value: Any?) -> URL? {
        guard let dict = value as? [String: Any] else { return nil }
        let text = (dict["original"] as? String) ?? (dict["medium"] as? String) ?? (dict["url"] as? String)
        return text.flatMap { URL(string: $0.replacingOccurrences(of: "http://", with: "https://")) }
    }

    nonisolated static func cleanHTML(_ html: String?) -> String? {
        guard var text = html else { return nil }
        text = text.replacingOccurrences(of: "<br\\s*/?>", with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "</p>\\s*<p>", with: "\n\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        for (entity, char) in [("&amp;", "&"), ("&quot;", "\""), ("&#39;", "'"), ("&apos;", "'"), ("&lt;", "<"), ("&gt;", ">"), ("&nbsp;", " ")] {
            text = text.replacingOccurrences(of: entity, with: char)
        }
        text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }

    /// "Game of Thrones" vs "game.of thrones" / "Dune: Part Two" vs "Dune Part Two".
    /// A show's TVDB / IMDb ids from TVmaze (one small request), for show info saved before ids were kept.
    nonisolated static func externalIDs(queries: [String]) async -> SkipMarkers.IDs? {
        for query in queries.prefix(3) {
            guard let q = query.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed),
                  let url = URL(string: "https://api.tvmaze.com/singlesearch/shows?q=\(q)"),
                  let json = await getJSON(url) as? [String: Any],
                  let name = json["name"] as? String, similar(name, query),
                  let ext = json["externals"] as? [String: Any]
            else { continue }
            let ids = SkipMarkers.IDs(tvdb: ext["thetvdb"] as? Int, tmdb: nil, imdb: ext["imdb"] as? String)
            if !ids.isEmpty { return ids }
        }
        return nil
    }

    nonisolated static func similar(_ a: String, _ b: String) -> Bool {
        func words(_ s: String) -> [String] {
            s.lowercased().folding(options: .diacriticInsensitive, locale: nil)
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty && !["the", "a", "an", "and", "of"].contains($0) }
        }
        let wa = words(a), wb = words(b)
        guard !wa.isEmpty, !wb.isEmpty else { return false }
        if wa.joined() == wb.joined() { return true }
        let common = Set(wa).intersection(wb).count
        return Double(common) / Double(max(wa.count, wb.count)) >= 0.6
    }
}

// MARK: - Names to show

extension VideoItem {
    @MainActor var metadata: MediaMetadata? { MetadataStore.shared.byItem[id] }

    /// "Game of Thrones" (online) or "GOT" (from the file name).
    @MainActor var displayTitle: String { metadata?.title ?? media.title }

    /// "S2 • E1 - The North Remembers", "2024" or nil.
    @MainActor var displayDetail: String? {
        if let detail = media.detail, media.season != nil || media.episode != nil {
            if let name = metadata?.episodeTitle, !name.isEmpty { return "\(detail) - \(name)" }
            return detail
        }
        if let year = metadata?.year ?? media.year { return String(year) }
        return media.detail
    }

    /// "Game of Thrones · S2 E1" for lists.
    @MainActor var displayShort: String {
        if let season = media.season, let episode = media.episode { return "\(displayTitle) · S\(season) E\(episode)" }
        return displayTitle
    }

    /// "E1 · The North Remembers" in an episode row, or `displayShort`.
    @MainActor var episodeLine: String {
        if let episode = media.episode, let name = metadata?.episodeTitle, !name.isEmpty { return "E\(episode) · \(name)" }
        return displayShort
    }
}
