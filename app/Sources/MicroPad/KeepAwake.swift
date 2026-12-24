import AppKit

/// ChatGPT (a Chromium app) pauses its window when it can't be seen, e.g. on another desktop: the
/// reply isn't even received until you go back, so there is nothing to alert about. Started with
/// Chromium's own options against that, it keeps going. This reopens ChatGPT with those options
/// right after it starts, when the setting is on (off by default).
final class KeepAwake {
    static let bundleID = "com.openai.codex"
    static let options = ["--disable-backgrounding-occluded-windows", "--disable-renderer-backgrounding"]

    var onChange: (() -> Void)?
    private var lastRestart = Date.distantPast
    private var restarting = false

    var enabled: Bool {
        get { UserDefaults.standard.bool(forKey: "keepChatGPTAwake") }
        set { UserDefaults.standard.set(newValue, forKey: "keepChatGPTAwake"); onChange?() }
    }

    private var running: NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleID).first { !$0.isTerminated }
    }
    /// ChatGPT is open, but it was started the normal way.
    var needsRestart: Bool {
        guard enabled, !restarting, let app = running else { return false }
        return !Self.hasOptions(app.processIdentifier)
    }

    func start() {
        let center = NSWorkspace.shared.notificationCenter
        center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let self,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.bundleIdentifier == Self.bundleID else { return }
            // At most once a minute: never fight with the app if it drops the options.
            if self.needsRestart, Date().timeIntervalSince(self.lastRestart) > 60 { self.restart() } else { self.onChange?() }
        }
        center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            if app?.bundleIdentifier == Self.bundleID { self?.onChange?() }
        }
    }

    /// Quits ChatGPT normally (it can still ask about unsaved things) and opens it with the options.
    func restart() {
        guard !restarting, let app = running, let url = app.bundleURL else { return }
        restarting = true
        lastRestart = Date()
        Log.write("CHATGPT reopening it with the options that keep it awake")
        app.terminate()
        waitAndOpen(app, url, until: Date().addingTimeInterval(20))
    }

    private func waitAndOpen(_ app: NSRunningApplication, _ url: URL, until end: Date) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self else { return }
            guard app.isTerminated else {
                if Date() < end { self.waitAndOpen(app, url, until: end); return }
                self.restarting = false
                Log.write("CHATGPT didn't quit: left as it is")
                self.onChange?()
                return
            }
            let conf = NSWorkspace.OpenConfiguration()
            conf.arguments = Self.options
            NSWorkspace.shared.openApplication(at: url, configuration: conf) { opened, error in
                DispatchQueue.main.async {
                    self.restarting = false
                    let ok = opened.map { Self.hasOptions($0.processIdentifier) } ?? false
                    Log.write("CHATGPT reopened · stays awake=\(ok)\(error.map { " · \($0.localizedDescription)" } ?? "")")
                    self.onChange?()
                }
            }
        }
    }

    static func hasOptions(_ pid: pid_t) -> Bool {
        let args = arguments(of: pid)
        return options.allSatisfy(args.contains)
    }

    /// Command-line arguments of a process of the same user.
    static func arguments(of pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > 4 else { return [] }
        let argc = Int(buf.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        // argc, then the executable path, padding zeros, then the arguments, each ending in a zero.
        var i = 4
        while i < size, buf[i] != 0 { i += 1 }
        while i < size, buf[i] == 0 { i += 1 }
        return buf[i..<size].split(separator: 0, maxSplits: max(argc, 1), omittingEmptySubsequences: false)
            .prefix(max(argc, 0)).map { String(decoding: $0, as: UTF8.self) }
    }
}
