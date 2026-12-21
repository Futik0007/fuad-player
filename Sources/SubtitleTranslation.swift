import Foundation
import KSPlayer
import Libavcodec
import Libavformat
import Libavutil
import SwiftUI
#if canImport(Translation)
import Translation
#endif

// Subtitles translated on the phone into any language (German, Turkish …) with Apple's on-device
// Translation framework (iOS 18+). The whole subtitle track is read once with FFmpeg, translated
// in batches and shown like any other subtitle. Results are kept on disk, so the next time the
// same translation is instant.

struct SubtitleCue: Codable {
    var start: Double
    var end: Double
    var text: String
}

/// A translated subtitle track (or any list of cues) for KSPlayer's subtitle overlay.
final class CueSubtitle: SubtitleInfo {
    let subtitleID: String
    let name: String
    var delay: TimeInterval = 0
    var isEnabled = false
    private let parts: [SubtitlePart]
    let cues: [SubtitleCue]

    init(id: String, name: String, cues: [SubtitleCue]) {
        self.cues = cues
        subtitleID = id
        self.name = name
        parts = cues.sorted { $0.start < $1.start }.map { SubtitlePart($0.start, $0.end, $0.text) }
    }

    func search(for time: TimeInterval) -> [SubtitlePart] {
        // Last cue that starts at or before `time`, then look back a little for overlapping ones.
        var lo = 0, hi = parts.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if parts[mid].start <= time { lo = mid + 1 } else { hi = mid }
        }
        var result: [SubtitlePart] = []
        var i = lo - 1
        while i >= 0, result.count < 3, time - parts[i].start < 30 {
            if parts[i].end > time { result.insert(parts[i], at: 0) }
            i -= 1
        }
        return result
    }
}

enum SubtitleExtractor {
    enum Failure: LocalizedError {
        case open, noTextTrack
        var errorDescription: String? {
            switch self {
            case .open: return "The subtitles couldn't be read."
            case .noTextTrack: return "This subtitle is a picture (e.g. PGS), it can't be translated."
            }
        }
    }

    /// All cues of one text subtitle stream (`stream` = FFmpeg stream index; nil = the first text
    /// subtitle). Works for video files and for .srt / .ass / .vtt files.
    static func extract(from url: URL, stream wanted: Int32?) throws -> [SubtitleCue] {
        var context: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_open_input(&context, url.path, nil, nil) == 0, let ictx = context else { throw Failure.open }
        defer { avformat_close_input(&context) }
        guard avformat_find_stream_info(ictx, nil) >= 0 else { throw Failure.open }

        let textCodecs: [AVCodecID] = [AV_CODEC_ID_SUBRIP, AV_CODEC_ID_SRT, AV_CODEC_ID_ASS, AV_CODEC_ID_SSA,
                                       AV_CODEC_ID_TEXT, AV_CODEC_ID_WEBVTT, AV_CODEC_ID_MOV_TEXT]
        let count = Int(ictx.pointee.nb_streams)
        func codec(_ i: Int) -> AVCodecID { ictx.pointee.streams[i]?.pointee.codecpar.pointee.codec_id ?? AV_CODEC_ID_NONE }
        func isSubtitle(_ i: Int) -> Bool { ictx.pointee.streams[i]?.pointee.codecpar.pointee.codec_type == AVMEDIA_TYPE_SUBTITLE }
        var index: Int?
        if let wanted, Int(wanted) < count, isSubtitle(Int(wanted)) { index = Int(wanted) }
        if index == nil { index = (0 ..< count).first { isSubtitle($0) && textCodecs.contains(codec($0)) } }
        guard let si = index, textCodecs.contains(codec(si)), let stream = ictx.pointee.streams[si] else { throw Failure.noTextTrack }
        // Skip the picture and sound: only the subtitle packets are needed.
        for i in 0 ..< count where i != si { ictx.pointee.streams[i]?.pointee.discard = AVDISCARD_ALL }

        let id = codec(si)
        let timeBase = Double(stream.pointee.time_base.num) / Double(max(1, stream.pointee.time_base.den))
        guard let packet = av_packet_alloc() else { throw Failure.open }
        defer {
            var p: UnsafeMutablePointer<AVPacket>? = packet
            av_packet_free(&p)
        }
        var cues: [SubtitleCue] = []
        while av_read_frame(ictx, packet) >= 0 {
            defer { av_packet_unref(packet) }
            guard packet.pointee.stream_index == Int32(si), let data = packet.pointee.data, packet.pointee.size > 0 else { continue }
            let pts = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
            guard pts != Int64.min else { continue }
            var bytes = UnsafeBufferPointer(start: data, count: Int(packet.pointee.size))
            if id == AV_CODEC_ID_MOV_TEXT, bytes.count >= 2 {
                // mov_text: 16-bit length, then the text
                let length = Int(bytes[0]) << 8 | Int(bytes[1])
                bytes = UnsafeBufferPointer(rebasing: bytes[2 ..< min(bytes.count, 2 + length)])
            }
            let text = clean(String(decoding: bytes, as: UTF8.self), ass: id == AV_CODEC_ID_ASS || id == AV_CODEC_ID_SSA)
            guard !text.isEmpty else { continue }
            let start = Double(pts) * timeBase
            let duration = packet.pointee.duration > 0 ? Double(packet.pointee.duration) * timeBase : 0
            cues.append(SubtitleCue(start: start, end: duration > 0 ? start + duration : start + 4, text: text))
        }
        cues.sort { $0.start < $1.start }
        return cues
    }

    /// Every text subtitle track of a video in one read of the file (FFmpeg stream index → cues).
    static func extractAll(from url: URL) throws -> [Int32: [SubtitleCue]] {
        var context: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_open_input(&context, url.path, nil, nil) == 0, let ictx = context else { throw Failure.open }
        defer { avformat_close_input(&context) }
        guard avformat_find_stream_info(ictx, nil) >= 0 else { throw Failure.open }
        let textCodecs: [AVCodecID] = [AV_CODEC_ID_SUBRIP, AV_CODEC_ID_SRT, AV_CODEC_ID_ASS, AV_CODEC_ID_SSA,
                                       AV_CODEC_ID_TEXT, AV_CODEC_ID_WEBVTT, AV_CODEC_ID_MOV_TEXT]
        let count = Int(ictx.pointee.nb_streams)
        var wanted: [Int32: (codec: AVCodecID, timeBase: Double)] = [:]
        for i in 0 ..< count {
            guard let stream = ictx.pointee.streams[i] else { continue }
            let par = stream.pointee.codecpar.pointee
            if par.codec_type == AVMEDIA_TYPE_SUBTITLE, textCodecs.contains(par.codec_id) {
                wanted[Int32(i)] = (par.codec_id, Double(stream.pointee.time_base.num) / Double(max(1, stream.pointee.time_base.den)))
            } else {
                stream.pointee.discard = AVDISCARD_ALL
            }
        }
        guard !wanted.isEmpty else { return [:] }
        guard let packet = av_packet_alloc() else { throw Failure.open }
        defer {
            var p: UnsafeMutablePointer<AVPacket>? = packet
            av_packet_free(&p)
        }
        var result: [Int32: [SubtitleCue]] = [:]
        while av_read_frame(ictx, packet) >= 0 {
            defer { av_packet_unref(packet) }
            let si = packet.pointee.stream_index
            guard let info = wanted[si], let data = packet.pointee.data, packet.pointee.size > 0 else { continue }
            let pts = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
            guard pts != Int64.min else { continue }
            var bytes = UnsafeBufferPointer(start: data, count: Int(packet.pointee.size))
            if info.codec == AV_CODEC_ID_MOV_TEXT, bytes.count >= 2 {
                let length = Int(bytes[0]) << 8 | Int(bytes[1])
                bytes = UnsafeBufferPointer(rebasing: bytes[2 ..< min(bytes.count, 2 + length)])
            }
            let text = clean(String(decoding: bytes, as: UTF8.self), ass: info.codec == AV_CODEC_ID_ASS || info.codec == AV_CODEC_ID_SSA)
            guard !text.isEmpty else { continue }
            let start = Double(pts) * info.timeBase
            let duration = packet.pointee.duration > 0 ? Double(packet.pointee.duration) * info.timeBase : 0
            result[si, default: []].append(SubtitleCue(start: start, end: duration > 0 ? start + duration : start + 4, text: text))
        }
        for key in wanted.keys { result[key] = (result[key] ?? []).sorted { $0.start < $1.start } }
        return result
    }

    /// Plain text: ASS fields and {\override} tags, <i> tags and \N line breaks removed.
    static func clean(_ raw: String, ass: Bool) -> String {
        var text = raw
        if ass {
            // "ReadOrder,Layer,Style,Name,MarginL,MarginR,MarginV,Effect,Text" (or "Dialogue: …")
            let fields = text.split(separator: ",", maxSplits: 8, omittingEmptySubsequences: false)
            if fields.count == 9 { text = String(fields[8]) }
        }
        text = text.replacingOccurrences(of: "\\{[^}]*\\}", with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        text = text.replacingOccurrences(of: "\\N", with: "\n").replacingOccurrences(of: "\\n", with: "\n")
        return text.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// Runs the translation that PlayerModel asks for (the Translation framework needs a SwiftUI view
/// to hand out a session and to show its language-download prompt).
struct TranslationHost: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        #if canImport(Translation)
        if #available(iOS 18.0, *) {
            TranslationRunner(model: model)
        }
        #endif
    }
}

#if canImport(Translation)
@available(iOS 18.0, *)
private struct TranslationRunner: View {
    @ObservedObject var model: PlayerModel
    @State private var configuration: TranslationSession.Configuration?

    var body: some View {
        Color.clear
            .frame(width: 1, height: 1)
            .translationTask(configuration) { session in
                await model.runTranslation(session)
            }
            .onChange(of: model.translationJob?.id) { _ in
                guard let job = model.translationJob else { return }
                let source = job.source.map { Locale.Language(identifier: $0) }
                let target = Locale.Language(identifier: job.target)
                if configuration?.source == source, configuration?.target == target {
                    configuration?.invalidate() // same languages: run again
                } else {
                    configuration = TranslationSession.Configuration(source: source, target: target)
                }
            }
    }
}
#endif
