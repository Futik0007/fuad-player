import Foundation

/// A TV that plays an address it is given (DLNA / UPnP MediaRenderer; Samsung: port 9197, /dmr).
/// Used for "picture on the TV, sound on the iPhone" (TVCast): iOS drops the AirPlay picture when the
/// sound leaves the TV, DLNA has nothing to do with iOS' audio route.
/// Every call blocks for up to a few seconds: use them away from the main thread.
struct DLNARenderer: Sendable {
    let ip: String
    let port: Int
    let name: String
    fileprivate let transport: String // AVTransport control path
    fileprivate let rendering: String? // RenderingControl control path (mute, volume)
    /// What the TV calls an MKV file.
    let mkvType: String
    let formats: [String]
    let model: String?
    let place: String

    struct Reply: Sendable {
        var ok: Bool
        var body: String
        /// "" or e.g. "716 Resource not found".
        var problem: String {
            if ok { return "" }
            if body.isEmpty { return "no answer" }
            return [UPnP.value("errorCode", in: body), UPnP.value("errorDescription", in: body)].compactMap { $0 }.joined(separator: " ")
        }
    }

    /// Looks for the renderer at one address (only reads its description).
    static func find(ip: String) -> DLNARenderer? {
        // It is asked where it describes itself (SSDP, to this address only), then Samsung's usual place.
        var places: [(Int, String)] = []
        for location in LAN.ssdp(ip) {
            guard let url = URL(string: location), url.host == ip else { continue }
            places.append((url.port ?? 80, url.path.isEmpty ? "/" : url.path))
        }
        places.append((9197, "/dmr"))
        for (port, path) in places {
            guard let reply = LAN.http(ip, port, "GET", path), reply.status == 200,
                  let transport = UPnP.controlPath(of: "AVTransport", in: reply.body) else { continue }
            var types = ""
            if let manager = UPnP.controlPath(of: "ConnectionManager", in: reply.body) {
                types = UPnP.call(ip, port, manager, "ConnectionManager", "GetProtocolInfo", []).body.lowercased()
            }
            let known = [("matroska", "mkv"), ("x-mkv", "mkv"), ("video/mp4", "mp4"), ("mp2t", "ts"), ("mpeg-tts", "ts")]
            var formats: [String] = []
            for (key, format) in known where types.contains(key) && !formats.contains(format) { formats.append(format) }
            var model: String?
            if let info = LAN.http(ip, 8001, "GET", "/api/v2/")?.body.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: info) as? [String: Any] {
                model = (json["device"] as? [String: Any])?["modelName"] as? String
            }
            return DLNARenderer(ip: ip, port: port, name: UPnP.value("friendlyName", in: reply.body) ?? "TV",
                                transport: transport, rendering: UPnP.controlPath(of: "RenderingControl", in: reply.body),
                                mkvType: types.contains("video/x-matroska") || !types.contains("video/x-mkv") ? "video/x-matroska" : "video/x-mkv",
                                formats: formats, model: model, place: ":\(port)\(path)")
        }
        return nil
    }

    /// For Playback Stats.
    static func report(ip: String) -> String {
        guard let tv = find(ip: ip) else { return "DLNA no answer" }
        return [tv.model, "DLNA yes \(tv.place)", tv.formats.joined(separator: "+")].compactMap { $0 }.joined(separator: " · ")
    }

    // MARK: - Playing

    private func transport(_ action: String, _ arguments: [(String, String)] = []) -> Reply {
        UPnP.call(ip, port, transport, "AVTransport", action, [("InstanceID", "0")] + arguments)
    }

    func open(_ url: URL, type: String, title: String, duration: Double, size: Int64, captions: URL?) -> Reply {
        let t = UPnP.escape(title), address = UPnP.escape(url.absoluteString)
        var item = "<DIDL-Lite xmlns=\"urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" xmlns:upnp=\"urn:schemas-upnp-org:metadata-1-0/upnp/\" xmlns:dlna=\"urn:schemas-dlna-org:metadata-1-0/\" xmlns:sec=\"http://www.sec.co.kr/\">"
        item += "<item id=\"0\" parentID=\"-1\" restricted=\"1\"><dc:title>\(t)</dc:title><upnp:class>object.item.videoItem.movie</upnp:class>"
        item += "<res protocolInfo=\"http-get:*:\(type):\(Self.features)\" size=\"\(size)\" duration=\"\(Self.clock(duration)).000\">\(address)</res>"
        if let captions {
            let c = UPnP.escape(captions.absoluteString)
            item += "<sec:CaptionInfo sec:type=\"srt\">\(c)</sec:CaptionInfo><sec:CaptionInfoEx sec:type=\"srt\">\(c)</sec:CaptionInfoEx>"
            item += "<res protocolInfo=\"http-get:*:text/srt:*\">\(c)</res>"
        }
        item += "</item></DIDL-Lite>"
        return transport("SetAVTransportURI", [("CurrentURI", address), ("CurrentURIMetaData", UPnP.escape(item))])
    }

    static let features = "DLNA.ORG_OP=01;DLNA.ORG_CI=0;DLNA.ORG_FLAGS=01700000000000000000000000000000"

    func play() -> Reply { transport("Play", [("Speed", "1")]) }
    func pause() -> Reply { transport("Pause") }
    func stop() -> Reply { transport("Stop") }
    func seek(to seconds: Double) -> Reply { transport("Seek", [("Unit", "REL_TIME"), ("Target", Self.clock(seconds))]) }

    /// PLAYING, PAUSED_PLAYBACK, STOPPED, TRANSITIONING, NO_MEDIA_PRESENT; nil = no answer.
    func state() -> String? { UPnP.value("CurrentTransportState", in: transport("GetTransportInfo").body) }

    /// Seconds into the video (TVs answer in whole seconds) and between which moments it was read.
    func position() -> (seconds: Double, exact: Bool, before: Double, after: Double)? {
        let before = ProcessInfo.processInfo.systemUptime
        let reply = transport("GetPositionInfo")
        let after = ProcessInfo.processInfo.systemUptime
        guard reply.ok, let text = UPnP.value("RelTime", in: reply.body) else { return nil }
        let parts = text.split(separator: ":").compactMap { Double($0) }
        guard parts.count == 3 else { return nil }
        let seconds = parts[0] * 3600 + parts[1] * 60 + parts[2]
        return (seconds, seconds.truncatingRemainder(dividingBy: 1) != 0, before, after)
    }

    private static func clock(_ seconds: Double) -> String {
        let s = max(0, Int(seconds))
        return String(format: "%d:%02d:%02d", s / 3600, s / 60 % 60, s % 60)
    }

    // MARK: - Silence

    /// How to give the TV its sound back.
    enum Sound: Sendable { case untouched, unmute, volume(Int) }

    func silence() -> Sound {
        guard let rendering else { return .untouched }
        func call(_ action: String, _ more: [(String, String)] = []) -> Reply {
            UPnP.call(ip, port, rendering, "RenderingControl", action, [("InstanceID", "0"), ("Channel", "Master")] + more)
        }
        func muted() -> Bool { ["1", "true"].contains(UPnP.value("CurrentMute", in: call("GetMute").body)?.lowercased()) }
        if muted() { return .untouched }
        _ = call("SetMute", [("DesiredMute", "1")])
        if muted() { return .unmute }
        guard let volume = UPnP.value("CurrentVolume", in: call("GetVolume").body).flatMap({ Int($0) }), volume > 0 else { return .untouched }
        return call("SetVolume", [("DesiredVolume", "0")]).ok ? .volume(volume) : .untouched
    }

    func restore(_ sound: Sound) {
        guard let rendering else { return }
        let base = [("InstanceID", "0"), ("Channel", "Master")]
        switch sound {
        case .untouched: break
        case .unmute: _ = UPnP.call(ip, port, rendering, "RenderingControl", "SetMute", base + [("DesiredMute", "0")])
        case let .volume(v): _ = UPnP.call(ip, port, rendering, "RenderingControl", "SetVolume", base + [("DesiredVolume", String(v))])
        }
    }
}

// MARK: - UPnP messages

private enum UPnP {
    static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }

    static func value(_ tag: String, in xml: String) -> String? {
        guard let from = xml.range(of: "<\(tag)>"), let to = xml.range(of: "</\(tag)>", range: from.upperBound ..< xml.endIndex) else { return nil }
        return String(xml[from.upperBound ..< to.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func controlPath(of service: String, in xml: String) -> String? {
        for block in xml.components(separatedBy: "<service>").dropFirst() where block.contains("service:\(service):") {
            guard let path = value("controlURL", in: block) else { return nil }
            if path.hasPrefix("http") { return URL(string: path)?.path }
            return path.hasPrefix("/") ? path : "/" + path
        }
        return nil
    }

    /// Argument values must be escaped already.
    static func call(_ ip: String, _ port: Int, _ path: String, _ service: String, _ action: String,
                     _ arguments: [(String, String)]) -> DLNARenderer.Reply {
        let type = "urn:schemas-upnp-org:service:\(service):1"
        let inner = arguments.map { "<\($0.0)>\($0.1)</\($0.0)>" }.joined()
        let body = "<?xml version=\"1.0\" encoding=\"utf-8\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body><u:\(action) xmlns:u=\"\(type)\">\(inner)</u:\(action)></s:Body></s:Envelope>"
        let reply = LAN.http(ip, port, "POST", path, body: body,
                             headers: "Content-Type: text/xml; charset=\"utf-8\"\r\nSOAPACTION: \"\(type)#\(action)\"\r\n")
        return DLNARenderer.Reply(ok: reply?.status == 200, body: reply?.body ?? "")
    }
}

// MARK: - Local network

enum LAN {
    // MARK: - Sockets (plain, with short timeouts)

    private static func address(_ ip: String, _ port: Int) -> sockaddr_in? {
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        a.sin_family = sa_family_t(AF_INET)
        a.sin_port = in_port_t(UInt16(clamping: port)).bigEndian
        return inet_pton(AF_INET, ip, &a.sin_addr) == 1 ? a : nil
    }

    private static func setTimeout(_ fd: Int32, _ seconds: Int) {
        var t = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &t, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &t, socklen_t(MemoryLayout<timeval>.size))
    }

    static func ssdp(_ ip: String) -> [String] {
        guard var to = address(ip, 1900) else { return [] }
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        guard fd >= 0 else { return [] }
        defer { close(fd) }
        setTimeout(fd, 2)
        let text = "M-SEARCH * HTTP/1.1\r\nHOST: \(ip):1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n\r\n"
        let message = Array(text.utf8)
        let sent = withUnsafePointer(to: &to) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                sendto(fd, message, message.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard sent > 0 else { return [] }
        var found: [String] = []
        var buffer = [UInt8](repeating: 0, count: 4096)
        for _ in 0 ..< 4 {
            let n = recv(fd, &buffer, buffer.count, 0)
            guard n > 0 else { break }
            for line in String(decoding: buffer[0 ..< n], as: UTF8.self).components(separatedBy: "\r\n")
                where line.lowercased().hasPrefix("location:") {
                let value = line.dropFirst(9).trimmingCharacters(in: .whitespaces)
                if !found.contains(value) { found.append(value) }
            }
        }
        return found
    }

    static func http(_ ip: String, _ port: Int, _ method: String, _ path: String, body: String = "",
                             headers: String = "") -> (status: Int, body: String)? {
        guard var to = address(ip, port) else { return nil }
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        setTimeout(fd, 3)
        // Connect without blocking, so a silent port costs 2 s and not a minute.
        let flags = fcntl(fd, F_GETFL, 0)
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        let result = withUnsafePointer(to: &to) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        if result != 0 {
            guard errno == EINPROGRESS else { return nil }
            var p = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            guard poll(&p, 1, 2000) > 0 else { return nil }
            var problem: Int32 = 0
            var size = socklen_t(MemoryLayout<Int32>.size)
            getsockopt(fd, SOL_SOCKET, SO_ERROR, &problem, &size)
            guard problem == 0 else { return nil }
        }
        _ = fcntl(fd, F_SETFL, flags)
        let payload = Array(body.utf8)
        var request = "\(method) \(path) HTTP/1.1\r\nHost: \(ip):\(port)\r\nConnection: close\r\n\(headers)"
        if method == "POST" { request += "Content-Length: \(payload.count)\r\n" }
        let bytes = Array((request + "\r\n").utf8) + payload
        guard send(fd, bytes, bytes.count, 0) == bytes.count else { return nil }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 16384)
        // Stop when the answer is complete: some TVs keep the connection open.
        func complete() -> Bool {
            guard let split = data.range(of: Data("\r\n\r\n".utf8)) else { return false }
            let head = String(decoding: data[..<split.lowerBound], as: UTF8.self).lowercased()
            if let line = head.components(separatedBy: "\r\n").first(where: { $0.hasPrefix("content-length:") }),
               let length = Int(line.dropFirst(15).trimmingCharacters(in: .whitespaces)) {
                return data.count - split.upperBound >= length
            }
            return head.contains("chunked") && data.suffix(5) == Data("0\r\n\r\n".utf8)
        }
        while data.count < 1_000_000 {
            let n = recv(fd, &buffer, buffer.count, 0)
            guard n > 0 else { break }
            data.append(contentsOf: buffer[0 ..< n])
            if complete() { break }
        }
        let text = String(decoding: data, as: UTF8.self)
        guard let split = text.range(of: "\r\n\r\n"), let status = text.split(separator: " ").dropFirst().first.flatMap({ Int($0) }) else { return nil }
        return (status, String(text[split.upperBound...]))
    }
}
