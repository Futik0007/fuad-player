import Foundation
import Libavcodec
import Libavformat
import Libavutil

/// AirPlay that starts at once, like Infuse: an HLS stream (MPEG-TS segments + WebVTT subtitles)
/// cut from the video file only when the TV asks for a piece, instead of copying the whole file to
/// MP4 first (15–20 s and a lot of battery for a 4 GB episode).
///
/// - Segments start at keyframes (from the file's index, e.g. MKV Cues) and are about 4 s long.
/// - Video is copied (H.264 only: Apple devices don't take HEVC in MPEG-TS; those files keep the MP4 copy).
/// - Audio: stereo AAC is copied. Dolby (AC3 / E-AC3) is copied too when the receiver takes it (TVs; not the Mac):
///   no converting on the phone, and the TV gets the original 5.1. Anything else becomes stereo AAC; every
///   segment's AAC frames sit on one 1024-sample grid, so segments join without gaps.
/// - This FFmpeg build has no ADTS muxer, so the ADTS headers MPEG-TS needs are written here.
final class HLSSession: @unchecked Sendable {
    enum Failure: LocalizedError {
        case open, unsupported, segment
        var errorDescription: String? {
            switch self {
            case .open: return "The video couldn't be opened for AirPlay."
            case .unsupported: return "This video can't be streamed (not H.264)."
            case .segment: return "A piece of the video couldn't be prepared."
            }
        }
    }

    struct Segment {
        let start: Double
        let end: Double
    }

    struct Subtitle {
        let stream: Int32
        let language: String?
        let name: String
    }

    let source: URL
    let duration: Double
    let segments: [Segment]
    let videoStream: Int32
    let audioStream: Int32?
    let copyAudio: Bool
    /// Dolby audio copied as it is (no ADTS, no converting).
    let passAudio: Bool
    let subtitles: [Subtitle]
    private let codecs: String
    private let bandwidth: Int
    private let resolution: String?

    /// MPEG-TS timestamps are shifted by this (seconds) so nothing is negative; WebVTT maps to it.
    static let offset: Double = 10

    private let lock = NSLock()
    private var cache: [String: Data] = [:]
    private var cacheOrder: [String] = []
    /// What the receiver asked for (Playback Info): playlists, segments, subtitle pieces.
    private(set) var requestLog: (master: Int, video: Int, segments: Int, subPlaylists: Int, subPieces: Int, lastName: String) = (0, 0, 0, 0, 0, "")
    private func log(_ name: String) {
        lock.lock()
        defer { lock.unlock() }
        requestLog.lastName = name
        if name.hasPrefix("master") { requestLog.master += 1 } else if name == "video.m3u8" { requestLog.video += 1 }
        else if name.hasPrefix("seg") { requestLog.segments += 1 } else if name.hasSuffix(".m3u8") { requestLog.subPlaylists += 1 }
        else if name.hasSuffix(".vtt") { requestLog.subPieces += 1 }
    }

    var requestSummary: String {
        lock.lock()
        defer { lock.unlock() }
        let r = requestLog
        return "master \(r.master) · video \(r.video) · seg \(r.segments) · subs \(r.subPlaylists)/\(r.subPieces)"
    }

    /// Prepared ahead (while the video plays on the phone) so AirPlay doesn't wait for it.
    private static let preparedLock = NSLock()
    nonisolated(unsafe) private static var prepared: [String: HLSSession] = [:]

    static func prepared(source: URL, preferredAudio: Int32?, dolby: Bool = false) throws -> HLSSession {
        let key = source.path + "|\(preferredAudio ?? -1)|\(dolby)"
        preparedLock.lock()
        if let session = prepared[key] { preparedLock.unlock(); return session }
        preparedLock.unlock()
        let session = try make(source: source, preferredAudio: preferredAudio, dolby: dolby)
        preparedLock.lock()
        if prepared.count >= 2 { prepared.removeAll() }
        prepared[key] = session
        preparedLock.unlock()
        return session
    }

    /// Frees the cached video pieces (the session itself stays prepared).
    func releasePieces() {
        lock.lock()
        cache.removeAll()
        cacheOrder.removeAll()
        lock.unlock()
    }

    private init(source: URL, duration: Double, segments: [Segment], videoStream: Int32, audioStream: Int32?,
                 copyAudio: Bool, passAudio: Bool, subtitles: [Subtitle], codecs: String, bandwidth: Int, resolution: String?)
    {
        self.passAudio = passAudio
        self.source = source
        self.duration = duration
        self.segments = segments
        self.videoStream = videoStream
        self.audioStream = audioStream
        self.copyAudio = copyAudio
        self.subtitles = subtitles
        self.codecs = codecs
        self.bandwidth = bandwidth
        self.resolution = resolution
    }

    // MARK: - Reading the file once

    static func make(source: URL, preferredAudio: Int32?, dolby: Bool = false) throws -> HLSSession {
        var context: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_open_input(&context, source.path, nil, nil) == 0, let ictx = context else { throw Failure.open }
        defer { avformat_close_input(&context) }
        guard avformat_find_stream_info(ictx, nil) >= 0 else { throw Failure.open }

        let count = Int(ictx.pointee.nb_streams)
        func stream(_ i: Int) -> UnsafeMutablePointer<AVStream>? { ictx.pointee.streams[i] }
        func params(_ i: Int) -> UnsafeMutablePointer<AVCodecParameters>? { stream(i)?.pointee.codecpar }
        func type(_ i: Int) -> AVMediaType { params(i)?.pointee.codec_type ?? AVMEDIA_TYPE_UNKNOWN }
        func codec(_ i: Int) -> AVCodecID { params(i)?.pointee.codec_id ?? AV_CODEC_ID_NONE }

        guard let vi = (0 ..< count).first(where: {
            type($0) == AVMEDIA_TYPE_VIDEO && codec($0) == AV_CODEC_ID_H264
                && ((stream($0)?.pointee.disposition ?? 0) & AV_DISPOSITION_ATTACHED_PIC) == 0
        }), let vst = stream(vi), let vpar = params(vi) else { throw Failure.unsupported }

        let audios = (0 ..< count).filter { type($0) == AVMEDIA_TYPE_AUDIO }
        var ai: Int?
        if let p = preferredAudio.map(Int.init), audios.contains(p) { ai = p }
        if ai == nil {
            ai = audios.first { ((stream($0)?.pointee.disposition ?? 0) & AV_DISPOSITION_DEFAULT) != 0 } ?? audios.first
        }
        let copyAudio = ai.map { codec($0) == AV_CODEC_ID_AAC && (params($0)?.pointee.ch_layout.nb_channels ?? 0) <= 2 } ?? false
        let audioCodec = ai.map(codec) ?? AV_CODEC_ID_NONE
        let passAudio = dolby && !copyAudio && (audioCodec == AV_CODEC_ID_AC3 || audioCodec == AV_CODEC_ID_EAC3)

        let textCodecs: [AVCodecID] = [AV_CODEC_ID_SUBRIP, AV_CODEC_ID_SRT, AV_CODEC_ID_ASS, AV_CODEC_ID_SSA,
                                       AV_CODEC_ID_TEXT, AV_CODEC_ID_WEBVTT, AV_CODEC_ID_MOV_TEXT]
        var subtitles: [Subtitle] = []
        for i in 0 ..< count where type(i) == AVMEDIA_TYPE_SUBTITLE && textCodecs.contains(codec(i)) {
            let metadata = stream(i)?.pointee.metadata
            let language = av_dict_get(metadata, "language", nil, 0).flatMap { String(cString: $0.pointee.value) }
            let title = av_dict_get(metadata, "title", nil, 0).flatMap { String(cString: $0.pointee.value) }
            let languageName = language.flatMap { Locale(identifier: "en").localizedString(forLanguageCode: $0) }
            let name = [languageName, title].compactMap { $0 }.joined(separator: " · ")
            subtitles.append(Subtitle(stream: Int32(i), language: language, name: name.isEmpty ? "Subtitle \(subtitles.count + 1)" : name))
        }

        var duration = ictx.pointee.duration > 0 ? Double(ictx.pointee.duration) / Double(AV_TIME_BASE) : 0
        let vtb = Double(vst.pointee.time_base.num) / Double(max(1, vst.pointee.time_base.den))
        if duration <= 0, vst.pointee.duration > 0 { duration = Double(vst.pointee.duration) * vtb }
        guard duration > 1 else { throw Failure.open }

        // Keyframes from the index (MKV reads its Cues on the first seek).
        _ = av_seek_frame(ictx, Int32(vi), 0, AVSEEK_FLAG_BACKWARD)
        var keyframes: [Double] = []
        let entries = avformat_index_get_entries_count(vst)
        for i in 0 ..< entries {
            guard let entry = avformat_index_get_entry(vst, i) else { continue }
            if (Int32(entry.pointee.flags) & AVINDEX_KEYFRAME) != 0, entry.pointee.timestamp != Int64.min {
                keyframes.append(Double(entry.pointee.timestamp) * vtb)
            }
        }
        if keyframes.count < 2 {
            // No index: read the video packets once (the other streams are skipped).
            keyframes = []
            for i in 0 ..< count where i != vi { stream(i)?.pointee.discard = AVDISCARD_ALL }
            _ = av_seek_frame(ictx, Int32(vi), 0, AVSEEK_FLAG_BACKWARD)
            if let packet = av_packet_alloc() {
                var p: UnsafeMutablePointer<AVPacket>? = packet
                while av_read_frame(ictx, packet) >= 0 {
                    if packet.pointee.stream_index == Int32(vi), (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0,
                       packet.pointee.pts != Int64.min {
                        keyframes.append(Double(packet.pointee.pts) * vtb)
                    }
                    av_packet_unref(packet)
                }
                av_packet_free(&p)
            }
        }
        keyframes = Array(Set(keyframes.map { ($0 * 1000).rounded() / 1000 })).filter { $0 >= 0 && $0 < duration }.sorted()
        guard let first = keyframes.first else { throw Failure.unsupported }

        var segments: [Segment] = []
        var start = first
        for t in keyframes.dropFirst() where t - start >= 3.5 {
            segments.append(Segment(start: start, end: t))
            start = t
        }
        segments.append(Segment(start: start, end: max(duration, start + 0.5)))

        // avcC → "avc1.PPCCLL"
        var codecs = "avc1.640028"
        if let extra = vpar.pointee.extradata, vpar.pointee.extradata_size >= 4, extra[0] == 1 {
            codecs = String(format: "avc1.%02X%02X%02X", extra[1], extra[2], extra[3])
        }
        if ai != nil {
            codecs += passAudio ? (audioCodec == AV_CODEC_ID_EAC3 ? ",ec-3" : ",ac-3") : ",mp4a.40.2"
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: source.path)[.size] as? Int64) ?? 0
        let bandwidth = max(1_000_000, Int(Double(size * 8) / duration * 1.3))
        let resolution = vpar.pointee.width > 0 ? "\(vpar.pointee.width)x\(vpar.pointee.height)" : nil

        return HLSSession(source: source, duration: duration, segments: segments, videoStream: Int32(vi),
                          audioStream: ai.map(Int32.init), copyAudio: copyAudio, passAudio: passAudio, subtitles: subtitles,
                          codecs: codecs, bandwidth: bandwidth, resolution: resolution)
    }

    // MARK: - HTTP answers

    /// (body, content type) for a file name in the session's folder, or nil.
    func response(for fullName: String) -> (Data, String)? {
        // "v-…": the stream without sound (for the TV), "a-…": only its sound (for the phone).
        let part = Part(name: fullName)
        let name = String(fullName.dropFirst(part.rawValue.count))
        if part != .audio { log(name) }
        if part == .audio, audioStream == nil { return nil }
        let playlist = "application/vnd.apple.mpegurl"
        switch name {
        case "master.m3u8": return (Data(masterPlaylist(subtitle: nil, part: part).utf8), playlist)
        case "video.m3u8": return (Data(mediaPlaylist(part: part).utf8), playlist)
        default: break
        }
        // master_s<i>.m3u8: the same stream with subtitle i as its only (default) subtitle.
        if name.hasPrefix("master_s"), name.hasSuffix(".m3u8"), let i = Int(name.dropFirst(8).dropLast(5)), i >= 0, i < subtitles.count {
            return (Data(masterPlaylist(subtitle: i, part: part).utf8), playlist)
        }
        if name.hasPrefix("seg"), name.hasSuffix(".ts"), let n = Int(name.dropFirst(3).dropLast(3)), n >= 0, n < segments.count {
            return (try? segment(n, part: part)).map { ($0, "video/mp2t") }
        }
        // sub<i>.m3u8, sub<i>_<n>.vtt (subtitle pieces line up with the video segments)
        if name.hasPrefix("sub"), let dot = name.firstIndex(of: ".") {
            let parts = name[name.index(name.startIndex, offsetBy: 3) ..< dot].split(separator: "_")
            if let i = parts.first.flatMap({ Int($0) }), i >= 0, i < subtitles.count {
                if name.hasSuffix(".m3u8") { return (Data(subtitlePlaylist(i).utf8), playlist) }
                if name.hasSuffix(".vtt"), parts.count == 2, let n = Int(parts[1]), n >= 0, n < subtitlePieceCount {
                    return (vtt(i, segment: n), "text/vtt")
                }
            }
        }
        return nil
    }

    /// Playlist name for a stream with this subtitle on (nil: no subtitles).
    static func masterName(subtitle: Int?, part: Part = .all) -> String {
        part.rawValue + (subtitle.map { "master_s\($0).m3u8" } ?? "master.m3u8")
    }

    /// Which of the file's streams a playlist / segment carries (the name's prefix).
    enum Part: String {
        case all = "", video = "v-", audio = "a-"
        init(name: String) {
            self = name.hasPrefix("v-") ? .video : name.hasPrefix("a-") ? .audio : .all
        }
    }

    var hasAudio: Bool { audioStream != nil }

    /// TVs and the Mac ignore subtitle changes sent while playing and often never turn on a
    /// non-default one, so the chosen subtitle is the stream's only one, marked default.
    private func masterPlaylist(subtitle: Int?, part: Part) -> String {
        var lines = ["#EXTM3U", "#EXT-X-VERSION:4", "#EXT-X-INDEPENDENT-SEGMENTS"]
        if let i = subtitle {
            let sub = subtitles[i]
            var attributes = "TYPE=SUBTITLES,GROUP-ID=\"subs\",NAME=\"\(sub.name.replacingOccurrences(of: "\"", with: "'"))\""
            if let language = sub.language {
                // HLS wants "ru" / "en", MKV has "rus" / "eng".
                let code = Locale.LanguageCode(language).identifier(.alpha2) ?? language
                attributes += ",LANGUAGE=\"\(code)\""
            }
            attributes += ",DEFAULT=YES,AUTOSELECT=YES,FORCED=NO,URI=\"sub\(i).m3u8\""
            lines.append("#EXT-X-MEDIA:" + attributes)
        }
        // codecs = "avc1.…" or "avc1.…,<audio>"
        let list = codecs.split(separator: ",").map(String.init)
        let used = part == .video ? list[0] : part == .audio ? (list.last ?? "mp4a.40.2") : codecs
        var info = "#EXT-X-STREAM-INF:BANDWIDTH=\(part == .audio ? 800_000 : bandwidth),CODECS=\"\(used)\""
        if part != .audio, let resolution { info += ",RESOLUTION=\(resolution)" }
        if subtitle != nil { info += ",SUBTITLES=\"subs\"" }
        lines.append(info)
        lines.append(part.rawValue + "video.m3u8")
        return lines.joined(separator: "\n") + "\n"
    }

    private func mediaPlaylist(part: Part) -> String {
        let target = Int((segments.map { $0.end - $0.start }.max() ?? 4).rounded(.up))
        var lines = ["#EXTM3U", "#EXT-X-VERSION:4", "#EXT-X-TARGETDURATION:\(target)", "#EXT-X-MEDIA-SEQUENCE:0",
                     "#EXT-X-PLAYLIST-TYPE:VOD", "#EXT-X-INDEPENDENT-SEGMENTS"]
        for (n, segment) in segments.enumerated() {
            lines.append(String(format: "#EXTINF:%.3f,", segment.end - segment.start))
            lines.append("\(part.rawValue)seg\(n).ts")
        }
        lines.append("#EXT-X-ENDLIST")
        return lines.joined(separator: "\n") + "\n"
    }

    /// Subtitle pieces of a minute each: Samsung downloads every piece of the list from the start,
    /// so ~50 requests instead of ~800 (faster start, less work on the phone).
    private static let subtitlePieceLength: Double = 60
    private var subtitlePieceCount: Int { max(1, Int((duration / Self.subtitlePieceLength).rounded(.up))) }

    private func subtitlePlaylist(_ i: Int) -> String {
        var lines = ["#EXTM3U", "#EXT-X-VERSION:4", "#EXT-X-TARGETDURATION:\(Int(Self.subtitlePieceLength))",
                     "#EXT-X-MEDIA-SEQUENCE:0", "#EXT-X-PLAYLIST-TYPE:VOD"]
        for n in 0 ..< subtitlePieceCount {
            let start = Double(n) * Self.subtitlePieceLength
            lines.append(String(format: "#EXTINF:%.3f,", min(Self.subtitlePieceLength, max(0.1, duration - start))))
            lines.append("sub\(i)_\(n).vtt")
        }
        lines.append("#EXT-X-ENDLIST")
        return lines.joined(separator: "\n") + "\n"
    }

    /// The cues shown during one subtitle piece, as WebVTT mapped onto the shifted MPEG-TS timestamps.
    private func vtt(_ i: Int, segment n: Int) -> Data {
        let cues = SubtitleCache.shared.cues(for: source, stream: subtitles[i].stream, timeout: 4)
        func clock(_ t: Double) -> String {
            let ms = Int((max(0, t) * 1000).rounded())
            return String(format: "%02d:%02d:%02d.%03d", ms / 3_600_000, ms / 60000 % 60, ms / 1000 % 60, ms % 1000)
        }
        let segment = Segment(start: Double(n) * Self.subtitlePieceLength, end: Double(n + 1) * Self.subtitlePieceLength)
        var text = "WEBVTT\nX-TIMESTAMP-MAP=MPEGTS:\(Int(Self.offset * 90000)),LOCAL:00:00:00.000\n\n"
        for cue in cues ?? [] where cue.start >= segment.start && cue.start < segment.end {
            let body = cue.text.replacingOccurrences(of: "-->", with: "→").replacingOccurrences(of: "\n\n", with: "\n")
            // Centred explicitly: Samsung TVs otherwise put AirPlay subtitles on the left.
            text += "\(clock(cue.start)) --> \(clock(cue.end)) position:50% align:center\n\(body)\n\n"
        }
        return Data(text.utf8)
    }

    // MARK: - One segment

    func segment(_ n: Int, part: Part = .all) throws -> Data {
        let key = "\(part.rawValue)\(n)"
        lock.lock()
        if let cached = cache[key] { lock.unlock(); return cached }
        lock.unlock()
        let data = try makeSegment(n, part: part)
        lock.lock()
        if cache[key] == nil { cacheOrder.append(key) }
        cache[key] = data
        if cacheOrder.count > 10 { cache[cacheOrder.removeFirst()] = nil }
        lock.unlock()
        return data
    }

    private func makeSegment(_ n: Int, part: Part) throws -> Data {
        let segment = segments[n]
        let last = n == segments.count - 1
        var context: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_open_input(&context, source.path, nil, nil) == 0, let ictx = context else { throw Failure.open }
        defer { avformat_close_input(&context) }
        ictx.pointee.max_analyze_duration = 500_000
        guard avformat_find_stream_info(ictx, nil) >= 0 else { throw Failure.open }

        let vi = Int(videoStream)
        let count = Int(ictx.pointee.nb_streams)
        guard vi < count, let ist = ictx.pointee.streams[vi] else { throw Failure.segment }
        let ai = part == .video ? nil : audioStream.map(Int.init).flatMap { $0 < count ? $0 : nil }
        if part == .audio, ai == nil { throw Failure.segment }
        for i in 0 ..< count where (i != vi || part == .audio) && i != ai { ictx.pointee.streams[i]?.pointee.discard = AVDISCARD_ALL }
        let vtb = ist.pointee.time_base
        let vtbSeconds = Double(vtb.num) / Double(max(1, vtb.den))

        // Start a little early: the audio for the first moments can sit before the keyframe in the
        // file, and the demuxer needs a few packets to know the decode times again.
        let seekTarget = Int64(max(0, segment.start - 2.5) / vtbSeconds)
        _ = av_seek_frame(ictx, Int32(vi), seekTarget, AVSEEK_FLAG_BACKWARD)

        let path = NSTemporaryDirectory() + "hls-\(UUID().uuidString).ts"
        defer { try? FileManager.default.removeItem(atPath: path) }
        var outputContext: UnsafeMutablePointer<AVFormatContext>?
        guard avformat_alloc_output_context2(&outputContext, nil, "mpegts", path) >= 0, let octx = outputContext else { throw Failure.segment }
        var opened = false
        defer {
            if opened { avio_closep(&octx.pointee.pb) }
            avformat_free_context(octx)
        }

        var vost: UnsafeMutablePointer<AVStream>?
        if part != .audio {
            guard let s = avformat_new_stream(octx, nil), avcodec_parameters_copy(s.pointee.codecpar, ist.pointee.codecpar) >= 0 else {
                throw Failure.segment
            }
            s.pointee.codecpar.pointee.codec_tag = 0
            s.pointee.time_base = AVRational(num: 1, den: 90000)
            vost = s
        }

        // Audio: copied AAC or AAC made from the source, both written as ADTS.
        var transcoder: AudioTranscoder?
        defer { transcoder?.close() }
        var aost: UnsafeMutablePointer<AVStream>?
        var ainTB = AVRational(num: 1, den: 1000)
        var adts: ADTSHeader?
        var keepFrom: Int64 = 0, keepTo = Int64.max // AAC frame pts window (encoder time base)
        var feedFrom = 0.0
        if let ai, let ainput = ictx.pointee.streams[ai] {
            ainTB = ainput.pointee.time_base
            if copyAudio || passAudio {
                guard let s = avformat_new_stream(octx, nil), avcodec_parameters_copy(s.pointee.codecpar, ainput.pointee.codecpar) >= 0 else {
                    throw Failure.segment
                }
                if copyAudio { adts = ADTSHeader(audioSpecificConfig: ainput.pointee.codecpar) }
                aost = s
            } else {
                let rate = 48000.0 // AudioTranscoder picks 48 kHz (44.1 kHz only for 44.1 kHz sources)
                var startFrame = Int64((segment.start * rate / 1024).rounded(.up))
                var preroll = max(0, startFrame - 3) * 1024
                transcoder = AudioTranscoder(input: ainput, globalHeader: false, startSample: preroll)
                guard let transcoder, let s = avformat_new_stream(octx, nil),
                      avcodec_parameters_from_context(s.pointee.codecpar, transcoder.encoder) >= 0 else { throw Failure.segment }
                let actual = Double(transcoder.outputSampleRate)
                if actual != rate {
                    startFrame = Int64((segment.start * actual / 1024).rounded(.up))
                    preroll = max(0, startFrame - 3) * 1024
                }
                keepFrom = startFrame * 1024
                keepTo = last ? Int64.max : Int64((segment.end * actual / 1024).rounded(.up)) * 1024
                feedFrom = Double(preroll) / actual - 0.1
                adts = ADTSHeader(sampleRate: transcoder.outputSampleRate, channels: 2)
                aost = s
            }
            if let aost {
                // MPEG-TS would need the (missing) ADTS muxer for AAC with extradata; headers are added below.
                av_freep(&aost.pointee.codecpar.pointee.extradata)
                aost.pointee.codecpar.pointee.extradata_size = 0
                aost.pointee.codecpar.pointee.codec_tag = 0
                aost.pointee.time_base = AVRational(num: 1, den: 90000)
            }
        }

        guard avio_open(&octx.pointee.pb, path, AVIO_FLAG_WRITE) >= 0 else { throw Failure.segment }
        opened = true
        var options: OpaquePointer?
        av_dict_set(&options, "mpegts_copyts", "1", 0)
        av_dict_set(&options, "avoid_negative_ts", "disabled", 0)
        defer { av_dict_free(&options) }
        guard avformat_write_header(octx, &options) >= 0 else { throw Failure.segment }

        func write(_ packet: UnsafeMutablePointer<AVPacket>, from tb: AVRational, to ost: UnsafeMutablePointer<AVStream>) {
            av_packet_rescale_ts(packet, tb, ost.pointee.time_base)
            let offset = Int64(Self.offset * Double(ost.pointee.time_base.den) / Double(ost.pointee.time_base.num))
            if packet.pointee.pts != Int64.min { packet.pointee.pts += offset }
            if packet.pointee.dts != Int64.min { packet.pointee.dts += offset }
            packet.pointee.stream_index = ost.pointee.index
            packet.pointee.pos = -1
            _ = av_interleaved_write_frame(octx, packet)
        }
        func writeAudio(_ packet: UnsafeMutablePointer<AVPacket>, from tb: AVRational) {
            guard let aost else { return }
            if passAudio {
                write(packet, from: tb, to: aost)
                return
            }
            guard let adts, let framed = adts.wrap(packet) else { return }
            var owned: UnsafeMutablePointer<AVPacket>? = framed
            defer { av_packet_free(&owned) }
            write(framed, from: tb, to: aost)
        }
        func writeEncoded(_ packets: [UnsafeMutablePointer<AVPacket>]) {
            guard let transcoder else { return }
            for p in packets {
                var owned: UnsafeMutablePointer<AVPacket>? = p
                defer { av_packet_free(&owned) }
                guard p.pointee.pts != Int64.min, p.pointee.pts >= keepFrom, p.pointee.pts < keepTo else { continue }
                writeAudio(p, from: transcoder.encoder.pointee.time_base)
            }
        }

        guard let packet = av_packet_alloc() else { throw Failure.segment }
        defer {
            var p: UnsafeMutablePointer<AVPacket>? = packet
            av_packet_free(&p)
        }
        let ainTBSeconds = Double(ainTB.num) / Double(max(1, ainTB.den))
        var videoStarted = vost == nil, videoDone = vost == nil
        var audioDone = ai == nil
        var reachedEnd = false
        while !(videoDone && audioDone) {
            if av_read_frame(ictx, packet) < 0 { reachedEnd = true; break }
            defer { av_packet_unref(packet) }
            let si = Int(packet.pointee.stream_index)
            if si == vi {
                guard !videoDone, let vost else { continue }
                let pts = packet.pointee.pts != Int64.min ? Double(packet.pointee.pts) * vtbSeconds : nil
                let key = (packet.pointee.flags & AV_PKT_FLAG_KEY) != 0
                if !videoStarted {
                    guard key, let pts, pts >= segment.start - 0.002 else { continue }
                    videoStarted = true
                } else if !last, key, let pts, pts >= segment.end - 0.002 {
                    videoDone = true
                    continue
                }
                write(packet, from: vtb, to: vost)
            } else if let ai, si == ai, !audioDone {
                guard packet.pointee.pts != Int64.min else { continue }
                let pts = Double(packet.pointee.pts) * ainTBSeconds
                if !last, pts >= segment.end + 0.4 { audioDone = true }
                if let transcoder {
                    guard pts >= feedFrom else { continue }
                    writeEncoded(transcoder.feed(packet))
                } else if pts >= segment.start - 0.0005, last || pts < segment.end - 0.0005 {
                    writeAudio(packet, from: ainTB)
                }
            }
        }
        if let transcoder, reachedEnd || last { writeEncoded(transcoder.feed(nil)) }
        guard videoStarted, av_write_trailer(octx) >= 0 else { throw Failure.segment }
        avio_closep(&octx.pointee.pb)
        opened = false
        guard let data = FileManager.default.contents(atPath: path), !data.isEmpty else { throw Failure.segment }
        return data
    }
}

/// 7-byte ADTS header in front of each raw AAC frame (what MPEG-TS carries).
struct ADTSHeader {
    let profile: UInt8 // AAC object type - 1 (LC = 1)
    let frequencyIndex: UInt8
    let channels: UInt8

    init?(sampleRate: Int32, channels: Int32) {
        guard let index = Self.rates.firstIndex(of: sampleRate) else { return nil }
        profile = 1
        frequencyIndex = UInt8(index)
        self.channels = UInt8(max(1, min(7, channels)))
    }

    /// From the stream's AudioSpecificConfig (copied AAC).
    init?(audioSpecificConfig params: UnsafeMutablePointer<AVCodecParameters>) {
        if let extra = params.pointee.extradata, params.pointee.extradata_size >= 2 {
            let objectType = extra[0] >> 3
            profile = max(1, objectType) - 1
            frequencyIndex = ((extra[0] & 0x07) << 1) | (extra[1] >> 7)
            channels = (extra[1] >> 3) & 0x0F
        } else {
            guard let index = Self.rates.firstIndex(of: params.pointee.sample_rate) else { return nil }
            profile = 1
            frequencyIndex = UInt8(index)
            channels = UInt8(max(1, min(7, params.pointee.ch_layout.nb_channels)))
        }
    }

    private static let rates: [Int32] = [96000, 88200, 64000, 48000, 44100, 32000, 24000, 22050, 16000, 12000, 11025, 8000, 7350]

    /// A new packet: header + frame (same timestamps). Packets that already are ADTS are copied as is.
    func wrap(_ packet: UnsafeMutablePointer<AVPacket>) -> UnsafeMutablePointer<AVPacket>? {
        guard let data = packet.pointee.data, packet.pointee.size > 0, let out = av_packet_alloc() else { return nil }
        let size = Int(packet.pointee.size)
        let alreadyADTS = size >= 2 && data[0] == 0xFF && (data[1] & 0xF0) == 0xF0
        let total = alreadyADTS ? size : size + 7
        guard av_new_packet(out, Int32(total)) >= 0, let dst = out.pointee.data else {
            var p: UnsafeMutablePointer<AVPacket>? = out
            av_packet_free(&p)
            return nil
        }
        if alreadyADTS {
            dst.update(from: data, count: size)
        } else {
            let length = total
            dst[0] = 0xFF
            dst[1] = 0xF1
            dst[2] = (profile << 6) | (frequencyIndex << 2) | (channels >> 2)
            dst[3] = ((channels & 3) << 6) | UInt8((length >> 11) & 0x03)
            dst[4] = UInt8((length >> 3) & 0xFF)
            dst[5] = UInt8((length & 7) << 5) | 0x1F
            dst[6] = 0xFC
            (dst + 7).update(from: data, count: size)
        }
        out.pointee.pts = packet.pointee.pts
        out.pointee.dts = packet.pointee.dts
        out.pointee.duration = packet.pointee.duration
        out.pointee.flags = packet.pointee.flags
        return out
    }
}
