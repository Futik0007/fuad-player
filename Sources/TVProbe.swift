import Foundation

/// Asks the AirPlay TV (its address is known: it fetches the video from our server) whether it also
/// takes "play this address" over DLNA/UPnP. Only reads device information; plays and changes nothing.
/// Used for "sound on the iPhone": iOS drops the AirPlay picture when the sound leaves the TV, DLNA has
/// nothing to do with iOS' audio route.
enum TVProbe {
    /// Blocking (a few seconds): call it off the main thread.
    static func report(ip: String) -> String {
        var parts: [String] = []
        if let info = http(ip, 8001, "GET", "/api/v2/")?.body, let data = info.data(using: .utf8),
           let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let device = json["device"] as? [String: Any] {
            parts.append((device["modelName"] as? String) ?? "Samsung")
        }
        // Where the renderer describes itself: asked over SSDP (to this address only), then Samsung's usual place.
        var places: [(Int, String)] = []
        for location in ssdp(ip) {
            guard let url = URL(string: location), url.host == ip else { continue }
            places.append((url.port ?? 80, url.path.isEmpty ? "/" : url.path))
        }
        let answered = !places.isEmpty
        places.append((9197, "/dmr"))
        for (port, path) in places {
            guard let reply = http(ip, port, "GET", path), reply.status == 200, reply.body.contains("AVTransport") else { continue }
            parts.append("DLNA yes :\(port)\(path)")
            if !reply.body.contains("RenderingControl") { parts.append("no mute") }
            if let control = controlPath(of: "ConnectionManager", in: reply.body) {
                let formats = protocolInfo(ip, port, control)
                parts.append(formats.isEmpty ? "formats ?" : formats.joined(separator: "+"))
            }
            return parts.joined(separator: " · ")
        }
        parts.append(answered ? "DLNA answers, no player" : "DLNA no answer")
        return parts.joined(separator: " · ")
    }

    // MARK: - Reading the answers

    private static func controlPath(of service: String, in xml: String) -> String? {
        for block in xml.components(separatedBy: "<service>").dropFirst() where block.contains("service:\(service):") {
            guard let from = block.range(of: "<controlURL>"),
                  let to = block.range(of: "</controlURL>", range: from.upperBound ..< block.endIndex) else { return nil }
            let path = String(block[from.upperBound ..< to.lowerBound])
            return path.hasPrefix("/") ? path : "/" + path
        }
        return nil
    }

    private static func protocolInfo(_ ip: String, _ port: Int, _ path: String) -> [String] {
        let type = "urn:schemas-upnp-org:service:ConnectionManager:1"
        let body = "<?xml version=\"1.0\" encoding=\"utf-8\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body><u:GetProtocolInfo xmlns:u=\"\(type)\"/></s:Body></s:Envelope>"
        guard let text = http(ip, port, "POST", path, body: body,
                              headers: "Content-Type: text/xml; charset=\"utf-8\"\r\nSOAPACTION: \"\(type)#GetProtocolInfo\"\r\n")?.body.lowercased()
        else { return [] }
        let known = [("matroska", "mkv"), ("x-mkv", "mkv"), ("mpegurl", "hls"), ("video/mp4", "mp4"), ("mp2t", "ts"), ("vnd.dlna.mpeg-tts", "ts")]
        var found: [String] = []
        for (key, name) in known where text.contains(key) && !found.contains(name) { found.append(name) }
        return found
    }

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

    private static func ssdp(_ ip: String) -> [String] {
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

    private static func http(_ ip: String, _ port: Int, _ method: String, _ path: String, body: String = "",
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
        while data.count < 1_000_000 {
            let n = recv(fd, &buffer, buffer.count, 0)
            guard n > 0 else { break }
            data.append(contentsOf: buffer[0 ..< n])
        }
        let text = String(decoding: data, as: UTF8.self)
        guard let split = text.range(of: "\r\n\r\n"), let status = text.split(separator: " ").dropFirst().first.flatMap({ Int($0) }) else { return nil }
        return (status, String(text[split.upperBound...]))
    }
}
