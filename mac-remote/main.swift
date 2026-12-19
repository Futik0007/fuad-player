// Fuad Mac Remote
// Lets Fuad Player on the iPhone change this Mac's sound volume and screen brightness while the Mac
// is receiving AirPlay. Runs in the background as a LaunchAgent (in the user's session, so it can
// reach the display). Local network only: advertised with Bonjour as _fuadremote._tcp.
//
// Protocol (one command per line, every command answers with the current state):
//   GET | VOL <0..1> | VOLSTEP <+n|-n> (steps of 1/16, like the iPhone's buttons) | BRIGHT <0..1> | BRIGHTSTEP <+n|-n>
//   → STATE vol=0.500 mute=0 bright=0.700
import AudioToolbox
import CoreAudio
import CoreGraphics
import Foundation
import Network

setvbuf(stdout, nil, _IOLBF, 0)
func log(_ text: String) { print("\(Date()) \(text)") }

// MARK: - Volume (default output device, CoreAudio)

enum Volume {
    static func device() -> AudioDeviceID? {
        var id = AudioDeviceID(0)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                 mScope: kAudioObjectPropertyScopeGlobal,
                                                 mElement: kAudioObjectPropertyElementMain)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &id) == noErr,
              id != 0 else { return nil }
        return id
    }

    private static var volumeAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
        mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
    private static var muteAddress = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyMute, mScope: kAudioDevicePropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)

    static func get() -> Float? {
        guard let id = device() else { return nil }
        var value = Float32(0)
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(id, &volumeAddress, 0, nil, &size, &value) == noErr else { return nil }
        return value
    }

    static func isMuted() -> Bool {
        guard let id = device() else { return false }
        var value = UInt32(0)
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(id, &muteAddress, 0, nil, &size, &value) == noErr else { return false }
        return value != 0
    }

    static func set(_ newValue: Float) {
        guard let id = device() else { return }
        var value = Float32(max(0, min(1, newValue)))
        let size = UInt32(MemoryLayout<Float32>.size)
        if AudioObjectSetPropertyData(id, &volumeAddress, 0, nil, size, &value) != noErr {
            // Devices without a settable volume: fall back to AppleScript.
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            p.arguments = ["-e", "set volume output volume \(Int(value * 100))"]
            try? p.run()
        }
        if value > 0, isMuted() {
            var off = UInt32(0)
            _ = AudioObjectSetPropertyData(id, &muteAddress, 0, nil, UInt32(MemoryLayout<UInt32>.size), &off)
        }
    }
}

// MARK: - Brightness (built-in display, DisplayServices)

enum Brightness {
    typealias GetFn = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
    typealias SetFn = @convention(c) (UInt32, Float) -> Int32
    private static let handle = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_NOW)
    private static let getFn: GetFn? = handle.flatMap { dlsym($0, "DisplayServicesGetBrightness") }.map { unsafeBitCast($0, to: GetFn.self) }
    private static let setFn: SetFn? = handle.flatMap { dlsym($0, "DisplayServicesSetBrightness") }.map { unsafeBitCast($0, to: SetFn.self) }

    static func display() -> CGDirectDisplayID {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var count = UInt32(0)
        if CGGetOnlineDisplayList(16, &ids, &count) == .success {
            if let builtIn = ids.prefix(Int(count)).first(where: { CGDisplayIsBuiltin($0) != 0 }) { return builtIn }
        }
        return CGMainDisplayID()
    }

    static func get() -> Float? {
        guard let getFn else { return nil }
        var value = Float(0)
        return getFn(display(), &value) == 0 ? value : nil
    }

    static func set(_ value: Float) {
        _ = setFn?(display(), max(0, min(1, value)))
    }
}

// MARK: - Commands

func handle(_ line: String) -> String {
    let parts = line.split(separator: " ").map(String.init)
    let command = parts.first?.uppercased() ?? "GET"
    let number = parts.count > 1 ? Float(parts[1]) : nil
    switch command {
    case "VOL": if let number { Volume.set(number) }
    case "VOLSTEP": if let number { Volume.set((Volume.get() ?? 0.5) + number / 16) }
    case "BRIGHT": if let number { Brightness.set(number) }
    case "BRIGHTSTEP": if let number { Brightness.set((Brightness.get() ?? 0.5) + number / 16) }
    default: break
    }
    return String(format: "STATE vol=%.3f mute=%ld bright=%.3f\n",
                  Volume.get() ?? -1, Volume.isMuted() ? 1 : 0, Brightness.get() ?? -1)
}

// MARK: - Network (local network only)

func isLocal(_ endpoint: NWEndpoint) -> Bool {
    guard case let .hostPort(host, _) = endpoint else { return false }
    let text = "\(host)".lowercased()
    if text.hasPrefix("10.") || text.hasPrefix("192.168.") || text.hasPrefix("169.254.") || text.hasPrefix("127.") { return true }
    if text.hasPrefix("172."), let second = Int(text.split(separator: ".").dropFirst().first ?? ""), (16 ... 31).contains(second) { return true }
    if text.hasPrefix("fe80") || text.hasPrefix("fd") || text.hasPrefix("fc") || text == "::1" { return true }
    if text.hasPrefix("::ffff:") { return isLocal(.hostPort(host: NWEndpoint.Host(String(text.dropFirst(7))), port: 1)) }
    return false
}

final class Client {
    let connection: NWConnection
    var buffer = Data()
    init(_ connection: NWConnection) { self.connection = connection }

    func start() {
        connection.stateUpdateHandler = { [self] state in
            if case .failed = state { connection.cancel() }
        }
        connection.start(queue: .main)
        receive()
    }

    private func receive() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [self] data, _, done, error in
            if let data { buffer.append(data) }
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = String(decoding: buffer[buffer.startIndex ..< newline], as: UTF8.self)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                buffer.removeSubrange(buffer.startIndex ... newline)
                let reply = handle(line)
                connection.send(content: Data(reply.utf8), completion: .contentProcessed { _ in })
            }
            if buffer.count > 16384 { buffer.removeAll() }
            if done || error != nil { connection.cancel(); clients.removeValue(forKey: ObjectIdentifier(self)); return }
            receive()
        }
    }
}

var clients: [ObjectIdentifier: Client] = [:]
let name = Host.current().localizedName ?? ProcessInfo.processInfo.hostName

func startListener() {
    do {
        let listener = try NWListener(using: .tcp)
        listener.service = NWListener.Service(name: name, type: "_fuadremote._tcp")
        listener.newConnectionHandler = { connection in
            guard isLocal(connection.endpoint) else {
                log("refused \(connection.endpoint)")
                connection.cancel()
                return
            }
            let client = Client(connection)
            clients[ObjectIdentifier(client)] = client
            client.start()
        }
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: log("ready as \"\(name)\" on port \(listener.port?.rawValue ?? 0)")
            case let .failed(error):
                log("listener failed: \(error), restarting in 5 s")
                listener.cancel()
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { startListener() }
            default: break
            }
        }
        listener.start(queue: .main)
        currentListener = listener
    } catch {
        log("cannot listen: \(error), retrying in 5 s")
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { startListener() }
    }
}

var currentListener: NWListener?
log("Fuad Mac Remote starting (volume \(Volume.get().map { String(format: "%.2f", $0) } ?? "?"), brightness \(Brightness.get().map { String(format: "%.2f", $0) } ?? "?"))")
startListener()
dispatchMain()
