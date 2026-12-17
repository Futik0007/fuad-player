import Foundation
import SwiftUI

/// Turns release-style file names into readable titles:
/// "GOT.S02E05.BDRip.1080p" → title "GOT", season 2, episode 5
/// "Dune.Part.Two.2024.2160p.WEB-DL.x265" → title "Dune Part Two", year 2024
struct MediaName {
    let title: String
    let season: Int?
    let episode: Int?
    let year: Int?

    /// "S2 • E5", "2024" or nil
    var detail: String? {
        if let season, let episode { return "S\(season) • E\(episode)" }
        if let episode { return "Episode \(episode)" }
        if let year { return String(year) }
        return nil
    }

    /// "GOT · S2 E5"
    var short: String {
        if let season, let episode { return "\(title) · S\(season) E\(episode)" }
        return title
    }

    private static let cache = NSCache<NSString, Box>()
    private final class Box { let value: MediaName; init(_ v: MediaName) { value = v } }

    static func parse(_ raw: String) -> MediaName {
        if let hit = cache.object(forKey: raw as NSString) { return hit.value }
        let value = compute(raw)
        cache.setObject(Box(value), forKey: raw as NSString)
        return value
    }

    private static let tags: Set<String> = [
        "2160p", "1080p", "1080i", "720p", "576p", "480p", "4k", "uhd", "hdr", "hdr10", "dv", "dovi",
        "bluray", "blu-ray", "bdrip", "brrip", "bdremux", "remux", "webrip", "web-dl", "webdl", "web", "hdtv", "dvdrip", "hdrip",
        "x264", "x265", "h264", "h265", "hevc", "avc", "xvid", "divx", "10bit", "8bit",
        "aac", "ac3", "dts", "ddp", "dd5", "atmos", "truehd", "eac3", "5.1", "7.1",
        "proper", "repack", "extended", "unrated", "internal", "limited", "multi", "dual", "subbed", "dubbed",
        "amzn", "nf", "dsnp", "hmax", "atvp",
    ]

    private static func compute(_ raw: String) -> MediaName {
        var name = raw
        // Remove bracketed groups like [YTS] or (1080p)
        name = name.replacingOccurrences(of: "\\[[^\\]]*\\]", with: " ", options: .regularExpression)

        var season: Int?
        var episode: Int?
        var cut = name.endIndex

        if let r = name.range(of: "(?i)\\bS(\\d{1,2})[ ._-]?E(\\d{1,3})", options: .regularExpression) {
            let match = String(name[r])
            let nums = match.components(separatedBy: CharacterSet.decimalDigits.inverted).filter { !$0.isEmpty }
            if nums.count >= 2 { season = Int(nums[0]); episode = Int(nums[1]) }
            cut = r.lowerBound
        } else if let r = name.range(of: "\\b(\\d{1,2})x(\\d{2,3})\\b", options: .regularExpression) {
            let nums = String(name[r]).split(separator: "x").compactMap { Int($0) }
            if nums.count == 2 { season = nums[0]; episode = nums[1] }
            cut = r.lowerBound
        }

        var year: Int?
        let head = String(name[..<cut])
        var words = head.split(whereSeparator: { " ._".contains($0) }).map(String.init)

        // Movie: stop at the year or the first release tag
        var kept: [String] = []
        for (i, w) in words.enumerated() {
            let lw = w.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "()"))
            if i > 0, lw.count == 4, let y = Int(lw), (1920 ... 2035).contains(y) {
                year = y
                break
            }
            if i > 0, tags.contains(lw) { break }
            kept.append(w)
        }
        words = kept
        var title = words.joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " -–()"))
        if title.isEmpty { title = raw }
        return MediaName(title: title, season: season, episode: episode, year: year)
    }
}

extension VideoItem {
    var media: MediaName { MediaName.parse(title) }
}

// MARK: - Liquid Glass with a fallback for older iOS

extension View {
    @ViewBuilder
    func glassCapsule() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.interactive(), in: Capsule())
        } else {
            self.background(.ultraThinMaterial, in: Capsule())
                .overlay(Capsule().stroke(.white.opacity(0.14), lineWidth: 0.5))
        }
    }

    @ViewBuilder
    func glassCircle() -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular.interactive(), in: Circle())
        } else {
            self.background(.ultraThinMaterial, in: Circle())
                .overlay(Circle().stroke(.white.opacity(0.14), lineWidth: 0.5))
        }
    }

    @ViewBuilder
    func glassPanel(cornerRadius: CGFloat = 22) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(.regular, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        } else {
            self.background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous).stroke(.white.opacity(0.12), lineWidth: 0.5))
        }
    }
}
