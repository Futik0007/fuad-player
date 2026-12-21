import Foundation
import Network

/// Serves the AirPlay MP4 copy over HTTP on the local network (http://<phone-ip>:<port>/<token>.mp4).
/// TVs and projectors with AirPlay (Samsung, LG …) fetch the video themselves from this address.
/// They refuse an AVPlayer item that points at a file on the phone ("Cannot play", -11870); Infuse
/// works the same way. Apple TVs and Macs are happy with the address too.
final class AirPlayServer: @unchecked Sendable {
    static let shared = AirPlayServer()

    private let queue = DispatchQueue(label: "fuadplayer.airplay-server")
    private var listener: NWListener?
    private var port: UInt16 = 0
    private var files: [String: URL] = [:] // "/<token>.mp4" → file
    /// Files given to a TV over DLNA (TVCast): their type, and the subtitle that goes with them.
    private var casts: [String: (type: String, captions: String?)] = [:]
    private var texts: [String: Data] = [:]

    /// Addresses for the file itself (and its subtitle as .srt): the TV reads and plays it alone.
    func castURL(for file: URL, mkvType: String, srt: Data?) async -> (video: URL, type: String, size: Int64, captions: URL?)? {
        guard let ip = Self.wifiAddress(), let port = await start() else { return nil }
        let ext = file.pathExtension.lowercased()
        let type: String
        switch ext {
        case "mkv": type = mkvType
        case "mov": type = "video/quicktime"
        case "avi": type = "video/x-msvideo"
        case "ts", "m2ts", "mts": type = "video/vnd.dlna.mpeg-tts"
        case "webm": type = "video/webm"
        case "wmv": type = "video/x-ms-wmv"
        default: type = "video/mp4"
        }
        let token = UUID().uuidString.lowercased(), base = "http://\(ip):\(port)"
        let path = "/\(token).\(ext.isEmpty ? "mp4" : ext)", srtPath = "/\(token).srt"
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int64 ?? 0
        let captions = srt == nil ? nil : URL(string: base + srtPath)
        queue.sync {
            files = [path: file]
            casts = [path: (type, captions?.absoluteString)]
            texts = srt.map { [srtPath: $0] } ?? [:]
        }
        guard let video = URL(string: base + path) else { return nil }
        return (video, type, size, captions)
    }

    private var lastReceiver: String?
    /// The TV's address on the Wi-Fi, once it has asked for something.
    var receiverIP: String? { queue.sync { lastReceiver } }
    private var sessions: [String: HLSSession] = [:] // token → HLS stream (only the current one)

    /// An http address for the file on this phone's Wi-Fi address, or nil (no Wi-Fi / server failed).
    func url(for file: URL) async -> URL? {
        guard let ip = Self.wifiAddress() else { return nil }
        guard let port = await start() else { return nil }
        let path = "/" + UUID().uuidString.lowercased() + "." + (file.pathExtension.isEmpty ? "mp4" : file.pathExtension)
        queue.sync { files = [path: file] } // only the current copy is reachable
        return URL(string: "http://\(ip):\(port)\(path)")
    }

    /// An http address for an HLS stream (…/hls/<token>/master.m3u8).
    func url(for session: HLSSession) async -> URL? {
        guard let ip = Self.wifiAddress() else { return nil }
        guard let port = await start() else { return nil }
        let token = UUID().uuidString.lowercased()
        queue.sync { sessions = [token: session] }
        return URL(string: "http://\(ip):\(port)/hls/\(token)/master.m3u8")
    }

    func stop() {
        queue.async {
            self.listener?.cancel()
            self.listener = nil
            self.port = 0
            self.files = [:]
            self.sessions = [:]
            self.casts = [:]
            self.texts = [:]
        }
    }

    private func start() async -> UInt16? {
        await withCheckedContinuation { (continuation: CheckedContinuation<UInt16?, Never>) in
            queue.async {
                if self.listener != nil, self.port != 0 {
                    continuation.resume(returning: self.port)
                    return
                }
                guard let listener = try? NWListener(using: .tcp) else {
                    continuation.resume(returning: nil)
                    return
                }
                var resumed = false
                listener.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .ready:
                        self?.port = listener.port?.rawValue ?? 0
                        if !resumed { resumed = true; continuation.resume(returning: self?.port) }
                    case .failed, .cancelled:
                        self?.listener = nil
                        self?.port = 0
                        if !resumed { resumed = true; continuation.resume(returning: nil) }
                    default:
                        break
                    }
                }
                listener.newConnectionHandler = { [weak self] connection in
                    guard let self else { connection.cancel(); return }
                    connection.start(queue: self.queue)
                    // Who fetches the video (the TV; the phone's own requests don't count).
                    if case let .hostPort(host, _) = connection.endpoint, case let .ipv4(address) = host {
                        let ip = address.rawValue.map(String.init).joined(separator: ".")
                        if ip != Self.wifiAddress(), !ip.hasPrefix("127.") { self.lastReceiver = ip }
                    }
                    self.readRequest(connection, buffer: Data())
                }
                self.listener = listener
                listener.start(queue: self.queue)
            }
        }
    }

    // MARK: - HTTP

    private func readRequest(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, done, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let end = buffer.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buffer[buffer.startIndex ..< end.lowerBound], as: UTF8.self)
                self.respond(to: head, on: connection)
            } else if done || error != nil || buffer.count > 65536 {
                connection.cancel()
            } else {
                self.readRequest(connection, buffer: buffer)
            }
        }
    }

    private func respond(to head: String, on connection: NWConnection) {
        let lines = head.components(separatedBy: "\r\n")
        let parts = lines.first?.split(separator: " ") ?? []
        guard parts.count >= 2 else { return finish(connection, status: "400 Bad Request") }
        let method = String(parts[0]).uppercased()
        let path = String(parts[1]).components(separatedBy: "?")[0]
        guard method == "GET" || method == "HEAD" else { return finish(connection, status: "405 Method Not Allowed") }
        let rangeLine = lines.first { $0.lowercased().hasPrefix("range:") }
        // HLS: /hls/<token>/<name>; pieces are made on demand, away from the server queue.
        let pieces = path.split(separator: "/")
        if pieces.count == 3, pieces[0] == "hls" {
            guard let session = sessions[String(pieces[1])] else { return finish(connection, status: "404 Not Found") }
            let name = String(pieces[2])
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                guard let self else { return }
                guard let (body, type) = session.response(for: name) else {
                    self.queue.async { self.finish(connection, status: "404 Not Found") }
                    return
                }
                self.queue.async { self.sendData(body, type: type, method: method, rangeLine: rangeLine, on: connection) }
            }
            return
        }
        if let text = texts[path] {
            return sendData(text, type: "text/srt; charset=utf-8", method: method, rangeLine: rangeLine, on: connection)
        }
        guard let file = files[path],
              let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int64, size > 0,
              let handle = try? FileHandle(forReadingFrom: file)
        else { return finish(connection, status: "404 Not Found") }

        var start: Int64 = 0
        var end: Int64 = size - 1
        var partial = false
        if let rangeLine = lines.first(where: { $0.lowercased().hasPrefix("range:") }),
           let spec = rangeLine.split(separator: "=", maxSplits: 1).last?.split(separator: ",").first {
            let bounds = spec.trimmingCharacters(in: .whitespaces).split(separator: "-", omittingEmptySubsequences: false)
            if bounds.count == 2 {
                if bounds[0].isEmpty, let suffix = Int64(bounds[1]) {
                    start = max(0, size - suffix)
                } else if let s = Int64(bounds[0]) {
                    start = s
                    if let e = Int64(bounds[1]) { end = min(e, size - 1) }
                }
                partial = true
            }
            guard start <= end, start < size else {
                try? handle.close()
                return finish(connection, status: "416 Range Not Satisfiable", extra: "Content-Range: bytes */\(size)\r\n")
            }
        }
        let length = end - start + 1
        var header = "HTTP/1.1 \(partial ? "206 Partial Content" : "200 OK")\r\n"
        let cast = casts[path]
        header += "Content-Type: \(cast?.type ?? (file.pathExtension.lowercased() == "mov" ? "video/quicktime" : "video/mp4"))\r\n"
        if let cast {
            header += "transferMode.dlna.org: Streaming\r\ncontentFeatures.dlna.org: \(DLNARenderer.features)\r\n"
            if let captions = cast.captions { header += "CaptionInfo.sec: \(captions)\r\n" }
        }
        header += "Accept-Ranges: bytes\r\nContent-Length: \(length)\r\nConnection: close\r\n"
        if partial { header += "Content-Range: bytes \(start)-\(end)/\(size)\r\n" }
        header += "\r\n"
        connection.send(content: Data(header.utf8), completion: .contentProcessed { [weak self] error in
            guard error == nil, method == "GET" else {
                try? handle.close()
                connection.cancel()
                return
            }
            try? handle.seek(toOffset: UInt64(start))
            self?.sendBody(handle, remaining: length, on: connection)
        })
    }

    /// Sends the file in 512 KB pieces, each after the previous one has left (no memory build-up).
    private func sendBody(_ handle: FileHandle, remaining: Int64, on connection: NWConnection) {
        guard remaining > 0 else {
            try? handle.close()
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
            })
            return
        }
        let chunk = (try? handle.read(upToCount: Int(min(remaining, 512 * 1024)))) ?? Data()
        guard !chunk.isEmpty else {
            try? handle.close()
            connection.cancel()
            return
        }
        connection.send(content: chunk, completion: .contentProcessed { [weak self] error in
            guard error == nil else {
                try? handle.close()
                connection.cancel()
                return
            }
            self?.sendBody(handle, remaining: remaining - Int64(chunk.count), on: connection)
        })
    }

    /// A complete answer from memory (playlists, MPEG-TS segments, WebVTT), with Range support.
    private func sendData(_ body: Data, type: String, method: String, rangeLine: String?, on connection: NWConnection) {
        let size = Int64(body.count)
        var start: Int64 = 0, end = size - 1, partial = false
        if let rangeLine, let spec = rangeLine.split(separator: "=", maxSplits: 1).last?.split(separator: ",").first {
            let bounds = spec.trimmingCharacters(in: .whitespaces).split(separator: "-", omittingEmptySubsequences: false)
            if bounds.count == 2 {
                if bounds[0].isEmpty, let suffix = Int64(bounds[1]) { start = max(0, size - suffix) } else if let s = Int64(bounds[0]) {
                    start = s
                    if let e = Int64(bounds[1]) { end = min(e, size - 1) }
                }
                partial = true
            }
        }
        guard size > 0, start <= end, start < size else {
            return finish(connection, status: "416 Range Not Satisfiable", extra: "Content-Range: bytes */\(size)\r\n")
        }
        var header = "HTTP/1.1 \(partial ? "206 Partial Content" : "200 OK")\r\nContent-Type: \(type)\r\n"
        header += "Accept-Ranges: bytes\r\nContent-Length: \(end - start + 1)\r\nCache-Control: no-cache\r\nConnection: close\r\n"
        if partial { header += "Content-Range: bytes \(start)-\(end)/\(size)\r\n" }
        header += "\r\n"
        var payload = Data(header.utf8)
        if method == "GET" { payload.append(body.subdata(in: Int(start) ..< Int(end) + 1)) }
        connection.send(content: payload, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    private func finish(_ connection: NWConnection, status: String, extra: String = "") {
        let text = "HTTP/1.1 \(status)\r\nContent-Length: 0\r\nConnection: close\r\n\(extra)\r\n"
        connection.send(content: Data(text.utf8), completion: .contentProcessed { _ in connection.cancel() })
    }

    /// The phone's IPv4 address on Wi-Fi (en0), e.g. 192.168.1.23.
    static func wifiAddress() -> String? {
        var pointer: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&pointer) == 0, let first = pointer else { return nil }
        defer { freeifaddrs(pointer) }
        var fallback: String?
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            guard let addr = entry.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(entry.pointee.ifa_flags)
            guard flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let ip = String(cString: host)
            let name = String(cString: entry.pointee.ifa_name)
            if name == "en0" { return ip }
            if fallback == nil, name.hasPrefix("en") || name.hasPrefix("bridge") { fallback = ip }
        }
        return fallback
    }
}
