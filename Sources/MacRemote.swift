import Combine
import Foundation
import Network

/// Talks to "Fuad Mac Remote" (mac-remote/ in the repo, a small background service on the Mac).
/// While the Mac is receiving AirPlay from us, the phone's volume buttons and the volume slider
/// change the Mac's sound volume, and swiping up / down on the left changes its screen brightness.
/// Infuse doesn't have this. Local network only (Bonjour `_fuadremote._tcp`).
@MainActor
final class MacRemote: ObservableObject {
    static let shared = MacRemote()

    /// Macs running the helper on this network, by Bonjour name (= the Mac's computer name,
    /// which is also its AirPlay name).
    @Published private(set) var macs: [String: NWEndpoint] = [:]
    /// The Mac's state as last reported (0…1, nil = unknown / not available).
    @Published private(set) var volume: Double?
    @Published private(set) var muted = false
    @Published private(set) var brightness: Double?

    private var browser: NWBrowser?
    private var connection: NWConnection?
    private var connectedName: String?
    private var buffer = Data()

    private init() {}

    /// Starts looking for Macs (the first time this asks for local network permission).
    func startBrowsing() {
        guard browser == nil else { return }
        let parameters = NWParameters.tcp
        parameters.includePeerToPeer = false
        let browser = NWBrowser(for: .bonjour(type: "_fuadremote._tcp", domain: nil), using: parameters)
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            Task { @MainActor in self?.update(results) }
        }
        browser.stateUpdateHandler = { [weak self] state in
            if case .failed = state {
                Task { @MainActor in
                    self?.browser?.cancel()
                    self?.browser = nil
                }
            }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    /// Stops looking (when AirPlay ends, or when the receiver isn't a Mac): no network traffic left behind.
    func stopBrowsing() {
        browser?.cancel()
        browser = nil
        disconnect()
        macs = [:]
    }

    private func update(_ results: Set<NWBrowser.Result>) {
        var found: [String: NWEndpoint] = [:]
        for result in results {
            if case let .service(name, _, _, _) = result.endpoint { found[name] = result.endpoint }
        }
        macs = found
        if let connectedName, found[connectedName] == nil { disconnect() }
    }

    /// The Mac with this AirPlay name if its helper is running ("Fuad's MacBook Pro" ≈ "Fuad’s MacBook Pro").
    func mac(named routeName: String) -> String? {
        func normalized(_ s: String) -> String {
            s.lowercased().folding(options: .diacriticInsensitive, locale: nil).filter { $0.isLetter || $0.isNumber }
        }
        let target = normalized(routeName)
        guard !target.isEmpty else { return nil }
        return macs.keys.first { normalized($0) == target }
            ?? macs.keys.first { normalized($0).contains(target) || target.contains(normalized($0)) }
    }

    // MARK: Commands

    func refresh(_ mac: String) { send("GET", to: mac) }

    func setVolume(_ value: Double, on mac: String) {
        let v = min(1, max(0, value))
        if let volume, abs(volume - v) < 0.005 { return }
        volume = v
        send(String(format: "VOL %.3f", v), to: mac)
    }

    /// Steps of 1/16, like the iPhone's own volume buttons.
    func stepVolume(_ steps: Int, on mac: String) {
        if let volume { self.volume = min(1, max(0, volume + Double(steps) / 16)) }
        send("VOLSTEP \(steps)", to: mac)
    }

    func setBrightness(_ value: Double, on mac: String) {
        let v = min(1, max(0, value))
        if let brightness, abs(brightness - v) < 0.005 { return }
        brightness = v
        send(String(format: "BRIGHT %.3f", v), to: mac)
    }

    private func send(_ command: String, to mac: String) {
        guard let endpoint = macs[mac] else { return }
        if connectedName != mac || connection == nil { connect(mac, endpoint: endpoint) }
        connection?.send(content: Data((command + "\n").utf8), completion: .contentProcessed { _ in })
    }

    // MARK: Connection

    private func connect(_ mac: String, endpoint: NWEndpoint) {
        disconnect()
        let c = NWConnection(to: endpoint, using: .tcp)
        c.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                Task { @MainActor in
                    guard let self, self.connection === c else { return }
                    self.connection = nil
                    self.connectedName = nil
                }
            default:
                break
            }
        }
        connection = c
        connectedName = mac
        buffer = Data()
        c.start(queue: .main)
        receive(on: c)
    }

    private func receive(on c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, done, error in
            Task { @MainActor in
                guard let self, self.connection === c else { return }
                if let data {
                    self.buffer.append(data)
                    self.parseLines()
                }
                if done || error != nil {
                    c.cancel()
                    return
                }
                self.receive(on: c)
            }
        }
    }

    /// "STATE vol=0.500 mute=0 bright=0.700"
    private func parseLines() {
        while let newline = buffer.firstIndex(of: 0x0A) {
            let line = String(decoding: buffer[buffer.startIndex ..< newline], as: UTF8.self)
            buffer.removeSubrange(buffer.startIndex ... newline)
            guard line.hasPrefix("STATE") else { continue }
            for pair in line.split(separator: " ").dropFirst() {
                let kv = pair.split(separator: "=", maxSplits: 1)
                guard kv.count == 2, let value = Double(kv[1]) else { continue }
                switch kv[0] {
                case "vol": volume = value >= 0 ? value : nil
                case "mute": muted = value != 0
                case "bright": brightness = value >= 0 ? value : nil
                default: break
                }
            }
        }
    }

    func disconnect() {
        connection?.cancel()
        connection = nil
        connectedName = nil
    }
}
