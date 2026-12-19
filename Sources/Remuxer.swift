import Foundation
import Libavcodec
import Libavformat
import Libavutil
import Libswresample

/// Copies the video and one audio stream of an MKV (or any FFmpeg-readable file) into an MP4
/// without re-encoding the video, so AVPlayer can open it and send picture + sound over AirPlay
/// (this is what Infuse does). Takes roughly as long as reading the file once.
///
/// Audio: stereo AAC is copied; anything else (AC3, E-AC3, DTS, TrueHD, FLAC, Opus, 5.1 AAC …) is
/// converted to stereo AAC. A Mac receiving AirPlay stays silent with AC3, and TVs / projectors
/// (Samsung, LG …) refuse many formats with "cannot play". The MP4 has its index at the front (faststart).
enum Remuxer {
    enum Failure: LocalizedError {
        case open, noVideo, unsupportedVideo, noAudio, output, cancelled
        var errorDescription: String? {
            switch self {
            case .open: return "Couldn't open the file."
            case .noVideo: return "The file has no video."
            case .unsupportedVideo: return "This video codec can't be sent over AirPlay."
            case .noAudio: return "This audio format can't be sent over AirPlay."
            case .output: return "Couldn't prepare the AirPlay copy."
            case .cancelled: return "Cancelled."
            }
        }
    }

    /// - Parameter preferredAudio: stream index of the audio track the user is listening to.
    /// - Parameter includeSubtitles: false for TVs that refuse an MP4 with text subtitle tracks.
    static func remux(input: URL, output: URL, preferredAudio: Int32?, includeSubtitles: Bool = true,
                      progress: @escaping (Double) -> Void, isCancelled: @escaping () -> Bool) throws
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

        // Audio: the track being listened to, otherwise the default / first one.
        func channels(_ i: Int) -> Int32 { stream(i)?.pointee.codecpar.pointee.ch_layout.nb_channels ?? 0 }
        func copyable(_ i: Int) -> Bool { codec(i) == AV_CODEC_ID_AAC && channels(i) <= 2 }
        let audioStreams = (0 ..< count).filter { type($0) == AVMEDIA_TYPE_AUDIO }
        var audioIndex: Int?
        if let p = preferredAudio.map(Int.init), audioStreams.contains(p) { audioIndex = p }
        if audioIndex == nil {
            audioIndex = audioStreams.first { ((stream($0)?.pointee.disposition ?? 0) & AV_DISPOSITION_DEFAULT) != 0 } ?? audioStreams.first
        }
        // Text subtitles (SRT / ASS / WebVTT …) are converted to MP4's own text format (mov_text) so
        // AVPlayer can show them on the phone and on the Apple TV. Picture subtitles (PGS) can't be.
        let textSubtitleCodecs: [AVCodecID] = [AV_CODEC_ID_SUBRIP, AV_CODEC_ID_SRT, AV_CODEC_ID_ASS, AV_CODEC_ID_SSA,
                                               AV_CODEC_ID_TEXT, AV_CODEC_ID_WEBVTT, AV_CODEC_ID_MOV_TEXT]
        let subtitleIndexes = includeSubtitles
            ? (0 ..< count).filter { type($0) == AVMEDIA_TYPE_SUBTITLE && textSubtitleCodecs.contains(codec($0)) }
            : []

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

        // Convert the audio to AAC when it can't be copied as is.
        var transcoder: AudioTranscoder?
        defer { transcoder?.close() }
        if let index = audioIndex, !copyable(index), let ist = stream(index) {
            let globalHeader = (octx.pointee.oformat.pointee.flags & AVFMT_GLOBALHEADER) != 0
            transcoder = AudioTranscoder(input: ist, globalHeader: globalHeader)
            if transcoder == nil {
                // No decoder for it: fall back to a track that can be copied (or the old behaviour).
                let fallbackCodecs: [AVCodecID] = [AV_CODEC_ID_AAC, AV_CODEC_ID_AC3, AV_CODEC_ID_EAC3, AV_CODEC_ID_MP3]
                if let other = audioStreams.first(where: copyable) {
                    audioIndex = other
                } else if !fallbackCodecs.contains(codec(index)) {
                    throw Failure.noAudio
                }
            }
        }

        var map = [Int32](repeating: -1, count: count)
        // Video first, then audio (copied, or the AAC conversion).
        for index in [videoIndex, audioIndex].compactMap({ $0 }) {
            if index == audioIndex, let transcoder {
                guard let ost = avformat_new_stream(octx, nil),
                      avcodec_parameters_from_context(ost.pointee.codecpar, transcoder.encoder) >= 0
                else { throw Failure.output }
                ost.pointee.time_base = transcoder.encoder.pointee.time_base
                ost.pointee.disposition = AV_DISPOSITION_DEFAULT
                if let ist = stream(index) { av_dict_copy(&ost.pointee.metadata, ist.pointee.metadata, 0) }
                map[index] = ost.pointee.index
                continue
            }
            guard let ist = stream(index), let ost = avformat_new_stream(octx, nil) else { throw Failure.output }
            guard avcodec_parameters_copy(ost.pointee.codecpar, ist.pointee.codecpar) >= 0 else { throw Failure.output }
            // MP4 needs its own tags; "hvc1" makes HEVC playable by AVPlayer / Apple TV.
            ost.pointee.codecpar.pointee.codec_tag = codec(index) == AV_CODEC_ID_HEVC ? 0x3163_7668 : 0
            ost.pointee.time_base = ist.pointee.time_base
            ost.pointee.disposition = AV_DISPOSITION_DEFAULT
            av_dict_copy(&ost.pointee.metadata, ist.pointee.metadata, 0) // language → "English" instead of "Track 2"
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
        // faststart: index (moov) at the front, which TVs need to start AirPlay playback.
        var muxOptions: OpaquePointer?
        av_dict_set(&muxOptions, "movflags", "+faststart", 0)
        defer { av_dict_free(&muxOptions) }
        guard avformat_write_header(octx, &muxOptions) >= 0 else { throw Failure.output }

        func writeAudio(_ packets: [UnsafeMutablePointer<AVPacket>]) {
            for p in packets {
                var owned: UnsafeMutablePointer<AVPacket>? = p
                defer { av_packet_free(&owned) }
                guard let transcoder, let index = audioIndex, map[index] >= 0,
                      let ost = octx.pointee.streams[Int(map[index])] else { continue }
                av_packet_rescale_ts(p, transcoder.encoder.pointee.time_base, ost.pointee.time_base)
                p.pointee.stream_index = map[index]
                _ = av_interleaved_write_frame(octx, p)
            }
        }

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
            if let transcoder, si == audioIndex {
                writeAudio(transcoder.feed(packet))
                continue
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
        if let transcoder { writeAudio(transcoder.feed(nil)) }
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


/// Decodes one audio stream and re-encodes it as 192 kb/s stereo AAC, which every AirPlay
/// receiver plays (Apple TV, Mac, Samsung / LG TVs, projectors).
final class AudioTranscoder {
    let encoder: UnsafeMutablePointer<AVCodecContext>
    private let decoder: UnsafeMutablePointer<AVCodecContext>
    private let inBase: AVRational
    private let sampleRate: Int32
    private var resampler: OpaquePointer?
    private var fifo: OpaquePointer?
    private var decoded: UnsafeMutablePointer<AVFrame>?
    private var converted: UnsafeMutablePointer<AVFrame>?
    private var chunk: UnsafeMutablePointer<AVFrame>?
    /// Next output timestamp in samples (encoder time base); starts at the first decoded frame.
    private var nextPts = Int64.min
    /// HLS segments: samples before this index are dropped, so every segment's AAC frames sit on the
    /// same 1024-sample grid and consecutive segments join without gaps or overlaps.
    private var startSample: Int64?
    /// Sample index of the next converted sample.
    private var position = Int64.min
    var outputSampleRate: Int32 { sampleRate }

    init?(input: UnsafeMutablePointer<AVStream>, globalHeader: Bool, startSample: Int64? = nil) {
        self.startSample = startSample
        guard let params = input.pointee.codecpar,
              let dec = avcodec_find_decoder(params.pointee.codec_id),
              let enc = avcodec_find_encoder(AV_CODEC_ID_AAC)
        else { return nil }
        var dctx: UnsafeMutablePointer<AVCodecContext>? = avcodec_alloc_context3(dec)
        var ectx: UnsafeMutablePointer<AVCodecContext>? = avcodec_alloc_context3(enc)
        func fail() {
            avcodec_free_context(&dctx)
            avcodec_free_context(&ectx)
        }
        guard let d = dctx, let e = ectx, avcodec_parameters_to_context(d, params) >= 0 else {
            fail()
            return nil
        }
        d.pointee.pkt_timebase = input.pointee.time_base
        guard avcodec_open2(d, dec, nil) >= 0 else {
            fail()
            return nil
        }
        let inRate = d.pointee.sample_rate > 0 ? d.pointee.sample_rate : params.pointee.sample_rate
        let rate: Int32 = inRate == 44100 ? 44100 : 48000
        av_channel_layout_default(&e.pointee.ch_layout, 2)
        e.pointee.sample_rate = rate
        e.pointee.sample_fmt = AV_SAMPLE_FMT_FLTP
        e.pointee.bit_rate = 192_000
        e.pointee.time_base = AVRational(num: 1, den: rate)
        if globalHeader { e.pointee.flags |= Int32(AV_CODEC_FLAG_GLOBAL_HEADER) }
        guard avcodec_open2(e, enc, nil) >= 0,
              let swr = swr_alloc(),
              let audioFifo = av_audio_fifo_alloc(AV_SAMPLE_FMT_FLTP, 2, 4096)
        else {
            fail()
            return nil
        }
        decoder = d
        encoder = e
        inBase = input.pointee.time_base
        sampleRate = rate
        resampler = swr
        fifo = audioFifo
        decoded = av_frame_alloc()
        converted = av_frame_alloc()
        chunk = av_frame_alloc()
    }

    /// Feeds one packet (nil = end of stream) and returns the AAC packets it produced.
    /// The caller writes and frees them; their timestamps are in `encoder.time_base`.
    func feed(_ packet: UnsafeMutablePointer<AVPacket>?) -> [UnsafeMutablePointer<AVPacket>] {
        var out: [UnsafeMutablePointer<AVPacket>] = []
        guard let decoded else { return out }
        _ = avcodec_send_packet(decoder, packet) // a broken packet is simply skipped
        while avcodec_receive_frame(decoder, decoded) >= 0 {
            resample(decoded)
            av_frame_unref(decoded)
            encodeChunks(flush: false, into: &out)
        }
        if packet == nil {
            resample(nil) // what the resampler still holds
            encodeChunks(flush: true, into: &out)
            _ = avcodec_send_frame(encoder, nil)
            drainEncoder(into: &out)
        }
        return out
    }

    private func samples(_ frame: UnsafeMutablePointer<AVFrame>) -> UnsafeMutablePointer<UnsafeMutableRawPointer?> {
        UnsafeMutableRawPointer(frame.pointee.extended_data!).assumingMemoryBound(to: UnsafeMutableRawPointer?.self)
    }

    private func resample(_ frame: UnsafeMutablePointer<AVFrame>?) {
        guard let converted, let resampler, let fifo else { return }
        if let frame {
            if position == Int64.min {
                let ts = frame.pointee.best_effort_timestamp != Int64.min ? frame.pointee.best_effort_timestamp : frame.pointee.pts
                position = ts != Int64.min ? av_rescale_q(ts, inBase, encoder.pointee.time_base) : 0
                if let start = startSample, position > start {
                    // First sound starts after the grid point: move to the next 1024-sample boundary.
                    startSample = start + (position - start + 1023) / 1024 * 1024
                }
                if nextPts == Int64.min { nextPts = startSample ?? position }
            }
            if frame.pointee.ch_layout.order == AV_CHANNEL_ORDER_UNSPEC {
                let n = frame.pointee.ch_layout.nb_channels
                av_channel_layout_uninit(&frame.pointee.ch_layout)
                av_channel_layout_default(&frame.pointee.ch_layout, n > 0 ? n : 2)
            }
        } else if swr_is_initialized(resampler) == 0 {
            return
        }
        av_frame_unref(converted)
        av_channel_layout_default(&converted.pointee.ch_layout, 2)
        converted.pointee.format = AV_SAMPLE_FMT_FLTP.rawValue
        converted.pointee.sample_rate = sampleRate
        guard swr_convert_frame(resampler, converted, frame) >= 0, converted.pointee.nb_samples > 0 else { return }
        let count = Int(converted.pointee.nb_samples)
        var skip = 0
        if let startSample, position != Int64.min, position < startSample {
            skip = Int(min(Int64(count), startSample - position))
        }
        if position != Int64.min { position += Int64(count) }
        guard skip < count else { return }
        if skip == 0 {
            _ = av_audio_fifo_write(fifo, samples(converted), Int32(count))
        } else {
            // Planar float: move each of the two channel pointers past the dropped samples.
            let planes = samples(converted)
            var shifted: [UnsafeMutableRawPointer?] = (0 ..< 2).map { planes[$0]?.advanced(by: skip * MemoryLayout<Float>.size) }
            shifted.withUnsafeMutableBufferPointer { buffer in
                _ = av_audio_fifo_write(fifo, buffer.baseAddress, Int32(count - skip))
            }
        }
    }

    private func encodeChunks(flush: Bool, into out: inout [UnsafeMutablePointer<AVPacket>]) {
        guard let chunk, let fifo else { return }
        let size = encoder.pointee.frame_size > 0 ? encoder.pointee.frame_size : 1024
        while true {
            let available = av_audio_fifo_size(fifo)
            if available <= 0 || (available < size && !flush) { break }
            let n = min(size, available)
            av_frame_unref(chunk)
            chunk.pointee.nb_samples = n
            av_channel_layout_default(&chunk.pointee.ch_layout, 2)
            chunk.pointee.format = AV_SAMPLE_FMT_FLTP.rawValue
            chunk.pointee.sample_rate = sampleRate
            guard av_frame_get_buffer(chunk, 0) >= 0 else { break }
            _ = av_audio_fifo_read(fifo, samples(chunk), n)
            if nextPts == Int64.min { nextPts = 0 }
            chunk.pointee.pts = nextPts
            nextPts += Int64(n)
            guard avcodec_send_frame(encoder, chunk) >= 0 else { break }
            drainEncoder(into: &out)
        }
    }

    private func drainEncoder(into out: inout [UnsafeMutablePointer<AVPacket>]) {
        while let packet = av_packet_alloc() {
            guard avcodec_receive_packet(encoder, packet) >= 0 else {
                var unused: UnsafeMutablePointer<AVPacket>? = packet
                av_packet_free(&unused)
                return
            }
            out.append(packet)
        }
    }

    func close() {
        var d: UnsafeMutablePointer<AVCodecContext>? = decoder
        var e: UnsafeMutablePointer<AVCodecContext>? = encoder
        avcodec_free_context(&d)
        avcodec_free_context(&e)
        swr_free(&resampler)
        if let fifo { av_audio_fifo_free(fifo) }
        fifo = nil
        av_frame_free(&decoded)
        av_frame_free(&converted)
        av_frame_free(&chunk)
    }
}
