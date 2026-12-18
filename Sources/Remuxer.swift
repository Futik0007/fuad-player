import Foundation
import Libavcodec
import Libavformat
import Libavutil

/// Copies the video and one audio stream of an MKV (or any FFmpeg-readable file) into an MP4
/// without re-encoding, so AVPlayer can open it and send picture + sound over AirPlay
/// (this is what Infuse does). Takes roughly as long as reading the file once.
enum Remuxer {
    enum Failure: LocalizedError {
        case open, noVideo, unsupportedVideo, noAudio, output, cancelled
        var errorDescription: String? {
            switch self {
            case .open: return "Couldn't open the file."
            case .noVideo: return "The file has no video."
            case .unsupportedVideo: return "This video codec can't be sent over AirPlay."
            case .noAudio: return "This audio format (e.g. DTS / TrueHD) can't be sent over AirPlay."
            case .output: return "Couldn't prepare the AirPlay copy."
            case .cancelled: return "Cancelled."
            }
        }
    }

    /// - Parameter preferredAudio: stream index of the audio track the user is listening to.
    static func remux(input: URL, output: URL, preferredAudio: Int32?, progress: @escaping (Double) -> Void,
                      isCancelled: @escaping () -> Bool) throws
    {
        var inputContext: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_open_input(&inputContext, input.path, nil, nil) == 0, let ictx = inputContext else {
            throw Failure.open
        }
        defer { avformat_close_input(&inputContext) }
        guard avformat_find_stream_info(ictx, nil) >= 0 else { throw Failure.open }

        let count = Int(ictx.pointee.nb_streams)
        func stream(_ i: Int) -> UnsafeMutablePointer<AVStream>? { ictx.pointee.streams[i] }
        func codec(_ i: Int) -> AVCodecID { stream(i)?.pointee.codecpar.pointee.codec_id ?? AV_CODEC_ID_NONE }
        func type(_ i: Int) -> AVMediaType { stream(i)?.pointee.codecpar.pointee.codec_type ?? AVMEDIA_TYPE_UNKNOWN }

        // Video: the main (non-cover-art) H.264 / HEVC stream
        let videoCodecs: [AVCodecID] = [AV_CODEC_ID_H264, AV_CODEC_ID_HEVC, AV_CODEC_ID_MPEG4]
        var videoIndex: Int?
        for i in 0 ..< count where type(i) == AVMEDIA_TYPE_VIDEO {
            let attached = (stream(i)?.pointee.disposition ?? 0) & AV_DISPOSITION_ATTACHED_PIC != 0
            if !attached { videoIndex = i; break }
        }
        guard let videoIndex else { throw Failure.noVideo }
        guard videoCodecs.contains(codec(videoIndex)) else { throw Failure.unsupportedVideo }

        // Audio: the track being listened to if AVPlayer supports it, otherwise the first supported one
        let audioCodecs: [AVCodecID] = [AV_CODEC_ID_AAC, AV_CODEC_ID_AC3, AV_CODEC_ID_EAC3, AV_CODEC_ID_MP3, AV_CODEC_ID_ALAC, AV_CODEC_ID_FLAC, AV_CODEC_ID_OPUS]
        let audioCandidates = (0 ..< count).filter { type($0) == AVMEDIA_TYPE_AUDIO && audioCodecs.contains(codec($0)) }
        var audioIndex: Int?
        if let p = preferredAudio.map(Int.init), audioCandidates.contains(p) { audioIndex = p }
        if audioIndex == nil {
            audioIndex = audioCandidates.first { ((stream($0)?.pointee.disposition ?? 0) & AV_DISPOSITION_DEFAULT) != 0 } ?? audioCandidates.first
        }
        let hasAnyAudio = (0 ..< count).contains { type($0) == AVMEDIA_TYPE_AUDIO }
        if hasAnyAudio, audioIndex == nil { throw Failure.noAudio }

        // Text subtitles (SRT / ASS / WebVTT …) are converted to MP4's own text format (mov_text) so
        // AVPlayer can show them on the phone and on the Apple TV. Picture subtitles (PGS) can't be.
        let textSubtitleCodecs: [AVCodecID] = [AV_CODEC_ID_SUBRIP, AV_CODEC_ID_SRT, AV_CODEC_ID_ASS, AV_CODEC_ID_SSA,
                                               AV_CODEC_ID_TEXT, AV_CODEC_ID_WEBVTT, AV_CODEC_ID_MOV_TEXT]
        let subtitleIndexes = (0 ..< count).filter { type($0) == AVMEDIA_TYPE_SUBTITLE && textSubtitleCodecs.contains(codec($0)) }

        try? FileManager.default.removeItem(at: output)
        var outputContext: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_alloc_output_context2(&outputContext, nil, "mp4", output.path) >= 0, let octx = outputContext else {
            throw Failure.output
        }
        var opened = false
        defer {
            if opened { avio_closep(&octx.pointee.pb) }
            avformat_free_context(octx)
        }

        var map = [Int32](repeating: -1, count: count)
        for index in [videoIndex, audioIndex].compactMap({ $0 }) {
            guard let ist = stream(index), let ost = avformat_new_stream(octx, nil) else { throw Failure.output }
            guard avcodec_parameters_copy(ost.pointee.codecpar, ist.pointee.codecpar) >= 0 else { throw Failure.output }
            // MP4 needs its own tags; "hvc1" makes HEVC playable by AVPlayer / Apple TV.
            ost.pointee.codecpar.pointee.codec_tag = codec(index) == AV_CODEC_ID_HEVC ? 0x3163_7668 : 0
            ost.pointee.time_base = ist.pointee.time_base
            ost.pointee.disposition = AV_DISPOSITION_DEFAULT
            map[index] = ost.pointee.index
        }

        var converters: [Int: SubtitleConverter] = [:]
        defer { converters.values.forEach { $0.close() } }
        for index in subtitleIndexes {
            guard let ist = stream(index), let converter = SubtitleConverter(input: ist),
                  let ost = avformat_new_stream(octx, nil) else { continue }
            guard avcodec_parameters_from_context(ost.pointee.codecpar, converter.encoder) >= 0 else {
                converter.close()
                continue
            }
            ost.pointee.time_base = converter.encoder.pointee.time_base
            av_dict_copy(&ost.pointee.metadata, ist.pointee.metadata, 0)
            map[index] = ost.pointee.index
            converters[index] = converter
        }

        guard avio_open(&octx.pointee.pb, output.path, AVIO_FLAG_WRITE) >= 0 else { throw Failure.output }
        opened = true
        guard avformat_write_header(octx, nil) >= 0 else { throw Failure.output }

        var packetStorage: UnsafeMutablePointer<AVPacket>? = av_packet_alloc()
        guard let packet = packetStorage else { throw Failure.output }
        defer { av_packet_free(&packetStorage) }
        let total = max(1, Double(ictx.pointee.duration) / Double(AV_TIME_BASE))
        var lastReport = 0.0

        while av_read_frame(ictx, packet) >= 0 {
            defer { av_packet_unref(packet) }
            if isCancelled() { throw Failure.cancelled }
            let si = Int(packet.pointee.stream_index)
            guard si < count, map[si] >= 0, let ist = stream(si), let ost = octx.pointee.streams[Int(map[si])] else { continue }
            if si == videoIndex, packet.pointee.pts != Int64.min {
                let seconds = Double(packet.pointee.pts) * av_q2d(ist.pointee.time_base)
                let fraction = min(1, max(0, seconds / total))
                if fraction - lastReport >= 0.01 {
                    lastReport = fraction
                    progress(fraction)
                }
            }
            if let converter = converters[si] {
                if let out = converter.convert(packet, from: ist.pointee.time_base, to: ost.pointee.time_base) {
                    var outPacket: UnsafeMutablePointer<AVPacket>? = out
                    out.pointee.stream_index = map[si]
                    _ = av_interleaved_write_frame(octx, out)
                    av_packet_free(&outPacket)
                }
                continue
            }
            av_packet_rescale_ts(packet, ist.pointee.time_base, ost.pointee.time_base)
            packet.pointee.stream_index = map[si]
            packet.pointee.pos = -1
            if av_interleaved_write_frame(octx, packet) < 0 { continue }
        }
        guard av_write_trailer(octx) >= 0 else { throw Failure.output }
        progress(1)
    }
}


/// Decodes one text subtitle stream and re-encodes it as mov_text (3GPP timed text) for MP4.
private final class SubtitleConverter {
    let decoder: UnsafeMutablePointer<AVCodecContext>
    let encoder: UnsafeMutablePointer<AVCodecContext>
    private var buffer = [UInt8](repeating: 0, count: 64 * 1024)

    init?(input: UnsafeMutablePointer<AVStream>) {
        let params = input.pointee.codecpar!
        guard let dec = avcodec_find_decoder(params.pointee.codec_id),
              let enc = avcodec_find_encoder(AV_CODEC_ID_MOV_TEXT),
              let dctx = avcodec_alloc_context3(dec)
        else { return nil }
        guard avcodec_parameters_to_context(dctx, params) >= 0 else {
            var d: UnsafeMutablePointer<AVCodecContext>? = dctx
            avcodec_free_context(&d)
            return nil
        }
        dctx.pointee.pkt_timebase = input.pointee.time_base
        guard avcodec_open2(dctx, dec, nil) >= 0, let ectx = avcodec_alloc_context3(enc) else {
            var d: UnsafeMutablePointer<AVCodecContext>? = dctx
            avcodec_free_context(&d)
            return nil
        }
        ectx.pointee.time_base = AVRational(num: 1, den: 1000)
        // mov_text needs the ASS header that the decoder produced.
        if let header = dctx.pointee.subtitle_header, dctx.pointee.subtitle_header_size > 0 {
            let size = Int(dctx.pointee.subtitle_header_size)
            if let copy = av_mallocz(size + 1)?.assumingMemoryBound(to: UInt8.self) {
                copy.update(from: header, count: size)
                ectx.pointee.subtitle_header = copy
                ectx.pointee.subtitle_header_size = Int32(size)
            }
        }
        guard avcodec_open2(ectx, enc, nil) >= 0 else {
            var d: UnsafeMutablePointer<AVCodecContext>? = dctx
            var e: UnsafeMutablePointer<AVCodecContext>? = ectx
            avcodec_free_context(&d)
            avcodec_free_context(&e)
            return nil
        }
        decoder = dctx
        encoder = ectx
    }

    /// Returns a new packet (caller frees it) or nil when this packet has no displayable text.
    func convert(_ packet: UnsafeMutablePointer<AVPacket>, from inBase: AVRational, to outBase: AVRational) -> UnsafeMutablePointer<AVPacket>? {
        var subtitle = AVSubtitle()
        var got: Int32 = 0
        guard avcodec_decode_subtitle2(decoder, &subtitle, &got, packet) >= 0, got != 0 else { return nil }
        defer { avsubtitle_free(&subtitle) }
        let size = buffer.withUnsafeMutableBufferPointer { ptr in
            avcodec_encode_subtitle(encoder, ptr.baseAddress, Int32(ptr.count), &subtitle)
        }
        guard size > 0, let out = av_packet_alloc() else { return nil }
        guard av_new_packet(out, size) >= 0 else {
            var p: UnsafeMutablePointer<AVPacket>? = out
            av_packet_free(&p)
            return nil
        }
        buffer.withUnsafeBufferPointer { src in
            out.pointee.data.update(from: src.baseAddress!, count: Int(size))
        }
        let pts = packet.pointee.pts != Int64.min ? packet.pointee.pts : packet.pointee.dts
        out.pointee.pts = av_rescale_q(pts, inBase, outBase)
        out.pointee.dts = out.pointee.pts
        var duration = packet.pointee.duration
        if duration <= 0 {
            duration = av_rescale_q(Int64(subtitle.end_display_time), AVRational(num: 1, den: 1000), inBase)
        }
        out.pointee.duration = av_rescale_q(duration, inBase, outBase)
        return out
    }

    func close() {
        var d: UnsafeMutablePointer<AVCodecContext>? = decoder
        var e: UnsafeMutablePointer<AVCodecContext>? = encoder
        avcodec_free_context(&d)
        avcodec_free_context(&e)
    }
}
