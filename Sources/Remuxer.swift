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
            av_packet_rescale_ts(packet, ist.pointee.time_base, ost.pointee.time_base)
            packet.pointee.stream_index = map[si]
            packet.pointee.pos = -1
            if av_interleaved_write_frame(octx, packet) < 0 { continue }
        }
        guard av_write_trailer(octx) >= 0 else { throw Failure.output }
        progress(1)
    }
}
