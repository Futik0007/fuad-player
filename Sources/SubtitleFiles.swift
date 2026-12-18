import Foundation

/// Many Turkish (and Russian, Arabic…) .srt files are not UTF-8 but Windows code pages.
/// KSPlayer only tries UTF-8 / Big5 / GB18030 / UTF-16, which turns "ş, ğ, ı" into garbage.
/// This detects the real encoding and hands KSPlayer a UTF-8 copy.
@MainActor
enum SubtitleFiles {
    static func utf8Version(of url: URL) -> URL {
        guard let data = try? Data(contentsOf: url), !data.isEmpty else { return url }
        // Already fine: UTF-8 (with or without BOM) or UTF-16 with BOM
        if String(data: data, encoding: .utf8) != nil { return url }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) { return url }

        func cf(_ e: CFStringEncodings) -> UInt {
            CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(e.rawValue))
        }
        let suggestions: [NSNumber] = [
            String.Encoding.windowsCP1254.rawValue, // Turkish
            String.Encoding.windowsCP1251.rawValue, // Cyrillic
            cf(.windowsArabic), // 1256
            String.Encoding.windowsCP1252.rawValue, // Western
            String.Encoding.windowsCP1250.rawValue, // Central European
            String.Encoding.windowsCP1253.rawValue, // Greek
            cf(.isoLatin5), // ISO-8859-9 Turkish
        ].map { NSNumber(value: $0) }

        var language = AppSettings.shared.subtitleLanguage
        if language.isEmpty { language = String((Locale.preferredLanguages.first ?? "tr").prefix(2)) }

        var converted: NSString?
        var lossy: ObjCBool = false
        let found = NSString.stringEncoding(
            for: data,
            encodingOptions: [
                .suggestedEncodingsKey: suggestions,
                .useOnlySuggestedEncodingsKey: true,
                .likelyLanguageKey: language,
            ],
            convertedString: &converted,
            usedLossyConversion: &lossy
        )
        guard found != 0, let text = converted as String? else { return url }

        let folder = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Subtitles", isDirectory: true)
            .appendingPathComponent(String(UInt(bitPattern: url.path.hashValue), radix: 36), isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Keep the original file name: it's what the subtitle menu shows.
        let target = folder.appendingPathComponent(url.lastPathComponent)
        do {
            try text.write(to: target, atomically: true, encoding: .utf8)
            return target
        } catch {
            return url
        }
    }
}
