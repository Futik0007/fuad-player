// Fuad Sign: menu bar app that keeps sideloaded iPhone apps signed and up to date.
// The work itself is done by engine.py (next to this binary in Resources); this is the face and the clock.
import AppKit
import UserNotifications

let home = ProcessInfo.processInfo.environment["FUADSIGN_HOME"].map { URL(fileURLWithPath: $0) }
    ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Fuad Sign")
let repoRaw = "https://github.com/Futik0007/fuad-player/releases/download/sideload"
let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "0"
let label = "com.futik0007.fuadsign"

struct AppState: Decodable {
    var name: String?
    var version: String?
    var expires: Double?
    var error: String?
    var daysLeft: Double? { expires.map { ($0 - Date().timeIntervalSince1970) / 86400 } }
}
struct State: Decodable {
    var phase: String?
    var message: String?
    var apps: [String: AppState]?
}
struct Config: Decodable {
    struct App: Decodable { var id: String; var name: String }
    var apps: [App]
}

final class Delegate: NSObject, NSApplicationDelegate, NSMenuDelegate, UNUserNotificationCenterDelegate {
    let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    let menu = NSMenu()
    var running: Process?
    var poll: Timer?
    var state = State()
    var config: [Config.App] = []
    var newBuild: String?
    var lastUpdateCheck = Date.distantPast

    func applicationDidFinishLaunching(_: Notification) {
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        reload()
        UNUserNotificationCenter.current().delegate = self
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
        // Every half hour, and when the Mac wakes up. A check with nothing due costs next to nothing.
        let t = Timer(timeInterval: 1800, repeats: true) { [weak self] _ in self?.cycle() }
        t.tolerance = 300
        RunLoop.main.add(t, forMode: .common)
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 45) { self?.cycle() }
        }
        cycle()
    }

    // MARK: engine
    func cycle() {
        engine(["cycle"])
        checkSelfUpdate()
    }

    func engine(_ args: [String], done: ((Int32, String) -> Void)? = nil) {
        guard running == nil else { return }
        guard let script = Bundle.main.path(forResource: "engine", ofType: "py") else { return }
        let before = state
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        p.arguments = [script] + args
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/usr/bin:/bin:/usr/sbin:/sbin"
        env["LANG"] = "en_US.UTF-8"
        p.environment = env
        let pipe = Pipe()
        p.standardOutput = FileHandle.nullDevice
        p.standardError = pipe
        p.terminationHandler = { [weak self] p in
            let err = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            DispatchQueue.main.async {
                guard let self else { return }
                self.running = nil
                self.poll?.invalidate()
                self.reload()
                self.tell(before)
                done?(p.terminationStatus, err.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        do { try p.run() } catch { return }
        running = p
        let t = Timer(timeInterval: 1.5, repeats: true) { [weak self] _ in self?.reload() }
        RunLoop.main.add(t, forMode: .common)
        poll = t
    }

    func reload() {
        let d = JSONDecoder()
        if let x = try? Data(contentsOf: home.appendingPathComponent("state.json")), let s = try? d.decode(State.self, from: x) { state = s }
        if let x = try? Data(contentsOf: home.appendingPathComponent("config.json")), let c = try? d.decode(Config.self, from: x) { config = c.apps }
        icon()
        fill()
    }

    func icon() {
        let least = config.compactMap { state.apps?[$0.id]?.daysLeft }.min()
        var name = "checkmark.seal"
        if running != nil, state.phase == "working" { name = "arrow.triangle.2.circlepath" }
        else if state.phase == "signin" || state.phase == "error" || (least ?? 9) < 1 { name = "exclamationmark.triangle" }
        let img = NSImage(systemSymbolName: name, accessibilityDescription: "Fuad Sign")
        img?.isTemplate = true
        item.button?.image = img
    }

    /// Notifications: only for news (installed, new problem, about to run out).
    func tell(_ before: State) {
        for a in config {
            let old = before.apps?[a.id], new = state.apps?[a.id]
            if let v = new?.version, let o = old?.version, v != o { notify("\(a.name) \(v) installed", "Updated on your iPhone.") }
            if let e = new?.error, e != old?.error { notify(a.name, e) }
        }
        if state.phase == "signin", before.phase != "signin" { notify("Sign in to Xcode", state.message ?? "") }
        let today = Calendar.current.startOfDay(for: Date()).timeIntervalSince1970
        if state.phase == "waiting", let a = config.first(where: { (state.apps?[$0.id]?.daysLeft ?? 9) < 1.5 }),
           UserDefaults.standard.double(forKey: "warned") != today {
            UserDefaults.standard.set(today, forKey: "warned")
            notify("\(a.name) runs out soon", "Bring the iPhone to the same Wi-Fi as this Mac, or connect the cable.")
        }
    }

    func notify(_ title: String, _ body: String) {
        let c = UNMutableNotificationContent()
        c.title = title
        c.body = body
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: UUID().uuidString, content: c, trigger: nil))
    }

    func userNotificationCenter(_: UNUserNotificationCenter, willPresent _: UNNotification) async -> UNNotificationPresentationOptions { [.banner] }

    // MARK: menu
    func menuWillOpen(_: NSMenu) { reload() }

    func add(_ title: String, _ action: Selector? = nil, to m: NSMenu, id: String? = nil) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: "")
        i.target = self
        i.isEnabled = action != nil
        i.representedObject = id
        m.addItem(i)
        return i
    }

    func left(_ a: AppState?) -> String {
        guard let d = a?.daysLeft else { return "not installed yet" }
        if d <= 0 { return "expired" }
        if d < 1 { return "less than a day left" }
        let n = Int(d.rounded())   // right after a refresh it is 6.99: say 7
        return "\(n) day\(n == 1 ? "" : "s") left"
    }

    func fill() {
        menu.removeAllItems()
        let busy = running != nil && state.phase == "working"
        for a in config {
            let s = state.apps?[a.id]
            let i = add("\(a.name)\(s?.version.map { " \($0)" } ?? "")  –  \(left(s))\(s?.error == nil ? "" : "  ⚠︎")", nil, to: menu)
            i.isEnabled = true
            let sub = NSMenu()
            sub.autoenablesItems = false
            if let e = s?.error {
                for l in wrap(e) { _ = add(l, nil, to: sub) }
                sub.addItem(.separator())
            }
            if let t = s?.expires { _ = add("Until " + DateFormatter.localizedString(from: Date(timeIntervalSince1970: t), dateStyle: .medium, timeStyle: .short), nil, to: sub) }
            add("Refresh Now", #selector(refreshOne), to: sub, id: a.id).isEnabled = running == nil
            add("Remove from List", #selector(removeOne), to: sub, id: a.id).isEnabled = running == nil
            i.submenu = sub
        }
        menu.addItem(.separator())
        if let m = state.message, !m.isEmpty, busy || state.phase != "working" { for l in wrap(m) { _ = add(l, nil, to: menu) } }
        if state.phase == "signin" { _ = add("Open Xcode…", #selector(openXcode), to: menu) }
        add("Refresh All Now", #selector(refreshAll), to: menu).isEnabled = running == nil
        menu.addItem(.separator())
        add("Add App from GitHub…", #selector(addRepo), to: menu).isEnabled = running == nil
        add("Add .ipa File…", #selector(addIPA), to: menu).isEnabled = running == nil
        menu.addItem(.separator())
        if newBuild != nil { _ = add("Update Fuad Sign…", #selector(updateSelf), to: menu) }
        add("Start at Login", #selector(toggleLogin), to: menu).state = FileManager.default.fileExists(atPath: agent.path) ? .on : .off
        _ = add("Show Log", #selector(showLog), to: menu)
        _ = add("Quit Fuad Sign", #selector(quit), to: menu)
    }

    func wrap(_ s: String) -> [String] {
        var out: [String] = [], line = ""
        for w in s.split(separator: " ") {
            if line.count + w.count > 52 { out.append(line); line = "" }
            line += (line.isEmpty ? "" : " ") + w
        }
        return Array((out + [line]).prefix(6))
    }

    // MARK: actions
    @objc func refreshOne(_ i: NSMenuItem) { if let id = i.representedObject as? String { engine(["refresh", id]) } }
    @objc func refreshAll() { engine(["refresh"]) }
    @objc func openXcode() { NSWorkspace.shared.open(URL(fileURLWithPath: "/Applications/Xcode.app")) }
    @objc func showLog() { NSWorkspace.shared.open(home.appendingPathComponent("log.txt")) }
    @objc func quit() { NSApp.terminate(nil) }

    @objc func removeOne(_ i: NSMenuItem) {
        guard let id = i.representedObject as? String, let a = config.first(where: { $0.id == id }) else { return }
        let al = NSAlert()
        al.messageText = "Remove \(a.name) from the list?"
        al.informativeText = "It stays on your iPhone, but it is no longer refreshed and stops opening when its 7 days are over."
        al.addButton(withTitle: "Remove")
        al.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        if al.runModal() == .alertFirstButtonReturn { engine(["remove", id]) }
    }

    @objc func addRepo() {
        let al = NSAlert()
        al.messageText = "Add an app from GitHub"
        al.informativeText = "The project must publish an .ipa file in its releases. A free Apple ID allows 3 sideloaded apps at a time."
        let f = NSTextField(frame: NSRect(x: 0, y: 0, width: 300, height: 24))
        f.placeholderString = "owner/project"
        al.accessoryView = f
        al.addButton(withTitle: "Add")
        al.addButton(withTitle: "Cancel")
        al.window.initialFirstResponder = f
        NSApp.activate(ignoringOtherApps: true)
        guard al.runModal() == .alertFirstButtonReturn, !f.stringValue.isEmpty else { return }
        added(["add-repo", f.stringValue])
    }

    @objc func addIPA() {
        let p = NSOpenPanel()
        p.allowedFileTypes = ["ipa"]
        NSApp.activate(ignoringOtherApps: true)
        guard p.runModal() == .OK, let u = p.url else { return }
        added(["add-ipa", u.path])
    }

    func added(_ args: [String]) {
        engine(args) { [weak self] code, err in
            guard code != 0 else { self?.engine(["cycle"]); return }
            let al = NSAlert()
            al.messageText = "Could not add the app"
            al.informativeText = String(err.suffix(300))
            NSApp.activate(ignoringOtherApps: true)
            al.runModal()
        }
    }

    // MARK: login item and own updates
    var agent: URL { FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/LaunchAgents/\(label).plist") }

    @objc func toggleLogin() {
        if FileManager.default.fileExists(atPath: agent.path) {
            try? FileManager.default.removeItem(at: agent)
        } else {
            let d: [String: Any] = ["Label": label, "ProgramArguments": ["/usr/bin/open", "-g", Bundle.main.bundlePath], "RunAtLoad": true]
            try? FileManager.default.createDirectory(at: agent.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? PropertyListSerialization.data(fromPropertyList: d, format: .xml, options: 0).write(to: agent)
        }
        fill()
    }

    func checkSelfUpdate() {
        guard Date().timeIntervalSince(lastUpdateCheck) > 12 * 3600, let u = URL(string: repoRaw + "/build.txt") else { return }
        lastUpdateCheck = Date()
        URLSession.shared.dataTask(with: URLRequest(url: u, cachePolicy: .reloadIgnoringLocalCacheData)) { [weak self] d, r, _ in
            guard (r as? HTTPURLResponse)?.statusCode == 200, let d, let s = String(data: d, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let new = Int(s), let mine = Int(build), new > mine else { return }
            DispatchQueue.main.async { self?.newBuild = s; self?.fill() }
        }.resume()
    }

    @objc func updateSelf() {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", "curl -fsSL \(repoRaw)/install.sh | bash"]
        try? p.run()
    }
}

let app = NSApplication.shared
if NSRunningApplication.runningApplications(withBundleIdentifier: label).count > 1 { exit(0) }
app.setActivationPolicy(.accessory)
let delegate = Delegate()
app.delegate = delegate
app.run()
