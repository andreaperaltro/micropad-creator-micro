import AppKit
import ApplicationServices
import Combine
import ServiceManagement

final class AppController: ObservableObject {
    let pad = PadDevice()
    let store = ProfileStore()
    let replyWatcher = ReplyWatcher()
    let notificationWatcher = NotificationWatcher()
    let notificationDB = NotificationDB()
    let tabWatcher = TabTitleWatcher()
    let mailWatcher = MailWatcher()
    let keepAwake = [KeepAwake(bundleID: KeepAwake.chatGPT, name: "ChatGPT"),
                     KeepAwake(bundleID: KeepAwake.claude, name: "Claude")]
    private var mailFirstCheck = true
    private var mailKnown: Set<Int> = []
    private var mailNotified: Set<Int> = []
    /// App menus read via Accessibility (bundle ID → groups), used by the shortcut picker.
    @Published var appMenus: [String: [MenuGroup]] = [:]
    @Published var loadingMenus: Set<String> = []
    private let menuQueue = DispatchQueue(label: "micropad.menus", qos: .userInitiated)

    @Published var connected = false
    @Published var activeProfileID: UUID?
    @Published var frontAppName = ""
    @Published var pressedKeys: Set<Int> = []
    /// Profile open in the editor and selected key.
    @Published var editingProfileID: UUID?
    @Published var selectedKey: Int? = 5
    @Published var accessibilityOK = AXIsProcessTrusted()
    /// Latest notification banners seen (to help set up alerts).
    @Published var recentBanners: [String] = []
    /// Key LEDs on/off.
    @Published var keyLEDs: Bool = UserDefaults.standard.object(forKey: "keyLEDs") as? Bool ?? true {
        didSet { UserDefaults.standard.set(keyLEDs, forKey: "keyLEDs"); pushLights(); onStatusChange?() }
    }
    /// Edge LEDs on when idle. Alerts flash regardless.
    @Published var edgeLEDs: Bool = UserDefaults.standard.object(forKey: "edgeLEDs") as? Bool ?? true {
        didSet { UserDefaults.standard.set(edgeLEDs, forKey: "edgeLEDs"); pushLights(); onStatusChange?() }
    }
    /// The bottom-right key shows the key map in every profile.
    @Published var overlayKey: Bool = UserDefaults.standard.object(forKey: "overlayKey") as? Bool ?? true {
        didSet { UserDefaults.standard.set(overlayKey, forKey: "overlayKey"); onStatusChange?() }
    }
    /// Any pad key also dismisses the waiting alerts. Off: they go away only when read
    /// (or with "Dismiss alerts" in the menu).
    @Published var keyClearsAlerts: Bool = UserDefaults.standard.object(forKey: "keyClearsAlerts") as? Bool ?? true {
        didSet { UserDefaults.standard.set(keyClearsAlerts, forKey: "keyClearsAlerts"); onStatusChange?() }
    }
    let overlay = OverlayController()
    private var overlayDownAt = Date.distantPast
    private var overlaySticky = false
    private var overlayIgnoreUp = false
    @Published var brightness: Double {
        didSet {
            UserDefaults.standard.set(brightness, forKey: "brightness")
            pad.setBrightness(UInt8(brightness))
        }
    }

    /// true when the MicroPad editor is in front: pad keys select instead of running actions.
    private(set) var editorIsFront = false
    private var held: [Int: PadAction] = [:]
    private var frontBundleID: String?
    private var cancellables = Set<AnyCancellable>()
    private var lastFlash: (color: RGB, at: Date)?
    // Edge LED (underglow) flashing, driven by the app.
    private var flashTimer: Timer?
    private var flashColor = RGB.off
    private var flashPhases = 0      // remaining phases; -1 = until a key is pressed
    private var flashOn = false
    private var lastTabs: [(title: String, count: Int)] = []

    /// Alerts waiting to be read: their color on the top edge LEDs, the 3 small LEDs on,
    /// and a list in the key map.
    struct PendingAlert: Identifiable {
        let id: String
        let title: String
        let color: RGB
        var bundle: String? = nil      // read when you switch to this app
        var tabKeyword: String? = nil  // read when you open that tab or its unread count drops
        var tabCount = 0
        let since = Date()
        /// For the log: the kind of alert, without names or subjects.
        var logName: String { Log.detailed ? title : id }
    }
    @Published private(set) var pendingAlerts: [PendingAlert] = []
    private var alertCycle = 0         // several alerts: the top LEDs take turns
    private var cycleTimer: Timer?
    private var calibratingEdge = false

    var onStatusChange: (() -> Void)?

    init() {
        let saved = UserDefaults.standard.double(forKey: "brightness")
        brightness = saved > 0 ? saved : 150

        pad.onConnect = { [weak self] in
            guard let self else { return }
            self.connected = true
            Log.write("PAD connected")
            if self.asleep { self.pad.sleep(); self.onStatusChange?(); return }
            self.pad.wake() // clears a dark state left over from a sleep
            self.pad.setBrightness(UInt8(self.brightness))
            self.pushLights()
            self.flashUnderglow(self.shownProfile.color, phases: 2, period: 0.3) // hello
            self.onStatusChange?()
        }
        pad.onResume = { [weak self] in
            guard let self, !self.asleep else { return }
            self.pad.setBrightness(UInt8(self.brightness))
            self.pushLights()
        }
        pad.onDisconnect = { [weak self] in
            self?.connected = false
            Log.write("PAD disconnected")
            self?.pressedKeys = []
            self?.held = [:]
            self?.flashTimer?.invalidate()
            self?.flashTimer = nil
            self?.onStatusChange?()
        }
        pad.onKey = { [weak self] i, down in self?.handleKey(i, down) }
        pad.onEncoder = { [weak self] i, cw in self?.handleEncoder(i, cw) }

        NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] note in
            self?.frontChanged(note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)
        }

        // Mac or display going to sleep: pad dark. Waking up: lights back.
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.willSleepNotification, NSWorkspace.screensDidSleepNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                self?.goToSleep(note.name.rawValue)
            }
        }
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                self?.wakeUp(note.name.rawValue)
            }
        }

        // Every edit shows up on the pad immediately.
        store.$profiles.dropFirst()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.pushLights(); self?.updateWatchTargets() } }
            .store(in: &cancellables)
        store.$globals.dropFirst()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.pushLights() } }
            .store(in: &cancellables)
        $editingProfileID.dropFirst()
            .sink { [weak self] _ in DispatchQueue.main.async { self?.pushLights() } }
            .store(in: &cancellables)

        editingProfileID = store.profiles.first?.id
        frontChanged(NSWorkspace.shared.frontmostApplication)
        pad.start()

        replyWatcher.onReply = { [weak self] id in self?.replyReady(id) }
        replyWatcher.onPermission = { [weak self] id in self?.permissionNeeded(id) }
        // Banners on screen are only a fallback: the notification database is complete and works
        // with Do Not Disturb (and banners can't be read at all on macOS 27).
        notificationWatcher.onBanner = { [weak self] text in
            guard let self, !self.notificationDB.readable else { return }
            self.bannerAppeared(text)
        }
        notificationDB.onNote = { [weak self] n in self?.notificationArrived(n) }
        notificationDB.onReadableChange = { [weak self] in self?.onStatusChange?() }
        notificationWatcher.isNeeded = { [weak self] in !(self?.notificationDB.readable ?? false) }
        notificationDB.start()
        updateWatchTargets()
        replyWatcher.start()
        notificationWatcher.start()
        tabWatcher.onIncrease = { [weak self] title in self?.tabIncreased(title) }
        tabWatcher.onTick = { [weak self] tabs, active in self?.tabsUpdated(tabs, active: active) }
        tabWatcher.isNeeded = { [weak self] in
            guard let self else { return false }
            return self.pendingAlerts.contains { $0.tabKeyword != nil } || self.store.alerts.contains {
                $0.enabled && !(self.mailWatcher.isConfigured && $0.name.lowercased().contains("gmail"))
            }
        }
        tabWatcher.start()
        for k in keepAwake {
            k.onChange = { [weak self] in self?.onStatusChange?() }
            k.start()
        }
        mailWatcher.onUpdate = { [weak self] mails in self?.mailUpdated(mails) }
        mailWatcher.start()

        startLagProbe()

        // Accessibility permission may be granted later: re-check periodically.
        Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            let ok = AXIsProcessTrusted()
            if self?.accessibilityOK != ok { self?.accessibilityOK = ok; self?.onStatusChange?() }
        }
    }

    // MARK: Responsiveness probe

    /// Logs when the main thread (which handles app switches and pad keys) is stuck.
    private let probeQueue = DispatchQueue(label: "micropad.probe", qos: .utility)
    private var probeTimer: DispatchSourceTimer?

    private func startLagProbe() {
        let t = DispatchSource.makeTimerSource(queue: probeQueue)
        t.schedule(deadline: .now() + 2, repeating: 0.25)
        t.setEventHandler {
            let sent = Date()
            DispatchQueue.main.async {
                let lag = Date().timeIntervalSince(sent) * 1000
                if lag > 150 { Log.write(String(format: "MAIN busy %.0f ms", lag)) }
            }
        }
        t.resume()
        probeTimer = t
    }

    // MARK: Active profile

    var activeProfile: Profile { store.effective(store.profile(id: activeProfileID) ?? store.base) }

    /// What the pad shows: the profile being edited if the editor is in front, otherwise the frontmost app's profile.
    var shownProfile: Profile {
        if editorIsFront, let p = store.profile(id: editingProfileID) { return store.effective(p) }
        return activeProfile
    }

    private func frontChanged(_ app: NSRunningApplication?) {
        replyWatcher.noteAppSwitch()
        Log.write("APP front: \(app?.bundleIdentifier ?? "?")")
        if app?.bundleIdentifier == Bundle.main.bundleIdentifier {
            editorIsFront = true
        } else {
            editorIsFront = false
            frontBundleID = app?.bundleIdentifier
            frontAppName = app?.localizedName ?? ""
            activeProfileID = store.profile(for: frontBundleID).id
        }
        if let b = app?.bundleIdentifier {
            removeAlerts(where: { $0.bundle?.caseInsensitiveCompare(b) == .orderedSame }, "switched to \(b)")
        }
        releaseAllHeld()
        let t0 = Date()
        pushLights()
        Log.write(String(format: "LIGHTS %@ sent in %.0f ms · %d alerts pending", shownProfile.name,
                         Date().timeIntervalSince(t0) * 1000, pendingAlerts.count))
        onStatusChange?()
    }

    // MARK: Edge LEDs

    static let edgeCount = 8

    /// Edge LEDs on the top half (alerts); the others follow the app. Set with "Set up edge LEDs…".
    var topEdgeLEDs: Set<Int> {
        get { Set((UserDefaults.standard.array(forKey: "topEdgeLEDs") as? [Int]) ?? [0, 1, 2, 3]) }
        set { UserDefaults.standard.set(newValue.sorted(), forKey: "topEdgeLEDs"); renderEdge() }
    }

    /// Bottom: the app's color. Top: the pending alerts. One alert fills all the top LEDs; with two,
    /// the left LEDs show the first and the right ones the second; with more alerts than top LEDs
    /// they take turns.
    private func renderEdge() {
        guard connected, !asleep, flashTimer == nil, !calibratingEdge else { return }
        let appColor = edgeLEDs ? shownProfile.color.dimmed(0.6) : RGB.off
        var colors = Array(repeating: appColor, count: Self.edgeCount)
        let top = topEdgeLEDs.filter { $0 < Self.edgeCount }.sorted() // left → right along the top
        let n = pendingAlerts.count
        if n > 0, !top.isEmpty {
            let shown = min(n, top.count)
            let offset = n > top.count ? alertCycle : 0
            for (j, led) in top.enumerated() {
                let slot = j * shown / top.count
                colors[led] = pendingAlerts[(slot + offset) % n].color
            }
        }
        pad.setEdgeColors(colors)
        pad.setIndicators(pendingAlerts.isEmpty ? 0 : 0b111)
    }

    /// Lights the edge LEDs one at a time and asks which half each one is on.
    func setupEdgeLEDs() {
        guard connected, !asleep else { return }
        flashTimer?.invalidate()
        flashTimer = nil
        calibratingEdge = true
        defer { calibratingEdge = false; renderEdge() }
        NSApp.activate(ignoringOtherApps: true)
        var top: Set<Int> = []
        for i in 0..<Self.edgeCount {
            var colors = Array(repeating: RGB.off, count: Self.edgeCount)
            colors[i] = RGB(r: 255, g: 255, b: 255)
            pad.setEdgeColors(colors)
            let alert = NSAlert()
            alert.messageText = "Edge LED \(i + 1) of \(Self.edgeCount)"
            alert.informativeText = "One LED of the ring around the pad is lit in white. Answer Top if it is along the top side or in a top corner (it will show alerts), Other for the sides and bottom (they follow the app)."
            alert.addButton(withTitle: "Top")
            alert.addButton(withTitle: "Other")
            alert.addButton(withTitle: "Cancel")
            let answer = alert.runModal()
            if answer == .alertThirdButtonReturn { return }
            if answer == .alertFirstButtonReturn { top.insert(i) }
        }
        UserDefaults.standard.set(top.sorted(), forKey: "topEdgeLEDs")
        Log.write("EDGE top LEDs = \(top.sorted())")
        // Show the result: the alert LEDs in white, the rest off.
        pad.setEdgeColors((0..<Self.edgeCount).map { top.contains($0) ? RGB(r: 255, g: 255, b: 255) : .off })
        let check = NSAlert()
        check.messageText = "Alert LEDs"
        check.informativeText = "The LEDs lit now will show alerts (\(top.count) of them). If it's not right, run the setup again."
        check.runModal()
    }

    // MARK: Pending alerts

    private func addAlert(_ a: PendingAlert) {
        pendingAlerts.removeAll { $0.id == a.id }
        pendingAlerts.append(a)
        Log.write("ALERT pending: \(a.logName) · \(pendingAlerts.count) waiting")
        updateCycle()
        renderEdge()
        onStatusChange?()
    }

    private func removeAlerts(where match: (PendingAlert) -> Bool, _ why: String) {
        let before = pendingAlerts.count
        pendingAlerts.removeAll(where: match)
        guard pendingAlerts.count != before else { return }
        Log.write("ALERT read (\(why)) · \(pendingAlerts.count) left")
        updateCycle()
        renderEdge()
        onStatusChange?()
    }

    func clearAlerts(_ why: String) {
        mailNotified = [] // dismissed: the same unread mail won't come back
        flashTimer?.invalidate()
        flashTimer = nil
        removeAlerts(where: { _ in true }, why)
        renderEdge()
    }

    private func updateCycle() {
        if pendingAlerts.count > topEdgeLEDs.count {
            guard cycleTimer == nil else { return }
            cycleTimer = Timer.common(every: 1.5) { [weak self] _ in
                guard let self else { return }
                self.alertCycle += 1
                self.renderEdge()
            }
        } else {
            cycleTimer?.invalidate()
            cycleTimer = nil
            alertCycle = 0
        }
    }

    // MARK: Sleep

    /// true while the Mac or its display sleeps: the pad stays dark.
    private(set) var asleep = false

    private func goToSleep(_ why: String) {
        guard !asleep else { return }
        asleep = true
        Log.write("SLEEP (\(why)) — pad LEDs off")
        flashTimer?.invalidate()
        flashTimer = nil
        overlay.hide()
        releaseAllHeld()
        // The firmware keeps the pad dark; the rest also works with older firmware.
        pad.sleep()
        pad.setKeyColors(Array(repeating: .off, count: 16))
        pad.setUnderglow(.off)
        pad.setBrightness(0)
    }

    private func wakeUp(_ why: String) {
        guard asleep else { return }
        asleep = false
        Log.write("WAKE (\(why)) — pad LEDs on")
        pad.wake()
        pad.setBrightness(UInt8(brightness))
        pushLights()
        mailWatcher.reconnect()
    }

    /// Before quitting: no key left pressed, and a pad that works on its own (not stuck dark).
    func shutDown() {
        releaseAllHeld()
        KeySender.flush()
        pad.wake()
        pad.release()
    }

    func pushLights() {
        guard connected, !asleep else { return }
        let p = shownProfile
        pad.setKeyColors((0..<16).map { keyLEDs ? store.globals.ledColor(p, $0) : .off })
        renderEdge()
    }

    // MARK: Pad events

    private func handleKey(_ i: Int, _ down: Bool) {
        guard i >= 0 && i < 16 else { return }
        if asleep { return } // while the Mac sleeps the pad is just a lamp (handled by the firmware)
        if down { pressedKeys.insert(i) } else { pressedKeys.remove(i) }
        if down && keyClearsAlerts && !(overlayKey && i == PadLayout.overlayKey) && (!pendingAlerts.isEmpty || flashTimer != nil) {
            clearAlerts("key \(i) pressed")
        }

        if editorIsFront {
            if down { selectedKey = i }
            return
        }
        if overlayKey && i == PadLayout.overlayKey {
            handleOverlayKey(down)
            return
        }
        if down {
            let a = activeProfile.keys[i].action
            Log.write("KEY \(i) down · profile=\(activeProfile.name) app=\(frontBundleID ?? "?") action=\(a.kind.rawValue) \(a.kind == .shortcut ? a.shortcutDescription : a.label) AX=\(AXIsProcessTrusted())")
            perform(a, holdKey: i)
        } else if let a = held.removeValue(forKey: i) {
            KeySender.release(a)
        }
    }

    private func handleEncoder(_ e: Int, _ clockwise: Bool) {
        guard e >= 0 && e < 2 else { return }
        if asleep { return }
        if editorIsFront {
            selectedKey = PadLayout.keyFor(encoder: e)
            return
        }
        let slot = activeProfile.encoders[e]
        perform(clockwise ? slot.right : slot.left, holdKey: nil)
    }

    /// Key map: hold to peek; a short tap keeps it open until the next tap.
    private func handleOverlayKey(_ down: Bool) {
        if down {
            if overlay.isVisible && overlaySticky {
                overlay.hide()
                overlaySticky = false
                overlayIgnoreUp = true
            } else {
                overlayDownAt = Date()
                overlaySticky = false
                overlay.show(self)
                Log.write("KEYMAP shown · profile=\(activeProfile.name)")
            }
        } else {
            if overlayIgnoreUp { overlayIgnoreUp = false; return }
            if Date().timeIntervalSince(overlayDownAt) < 0.35 {
                overlaySticky = true
            } else {
                overlay.hide()
            }
        }
    }

    /// Runs an action. With holdKey, shortcuts stay pressed until the pad key is released
    /// (useful for Space = hand tool in Photoshop).
    func perform(_ a: PadAction, holdKey: Int?) {
        switch a.kind {
        case .none: break
        case .shortcut:
            if let k = holdKey {
                KeySender.press(a)
                held[k] = a
            } else {
                KeySender.tap(a)
            }
        case .menu:
            let path = a.menuPath
            if let pid = NSWorkspace.shared.frontmostApplication?.processIdentifier {
                menuQueue.async { AppMenus.press(path: path, pid: pid) }
            }
        case .text: KeySender.type(a.text)
        case .url: KeySender.open(a.text)
        case .media: if let m = MediaKey(rawValue: a.text) { KeySender.media(m) }
        case .scroll: KeySender.scroll(a)
        }
    }

    private func releaseAllHeld() {
        for a in held.values { KeySender.release(a) }
        held = [:]
    }

    // MARK: External triggers (micropad://)

    /// micropad://flash?color=d97757&times=3&speed=200
    ///   color: hex (default: active profile color)
    ///   times: how many blinks; 0 = until a key is pressed (default 3)
    ///   speed: milliseconds per phase (default 200)
    ///   title: name shown in the key map while the alert waits (times=0 only)
    func handleURL(_ url: URL) {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func q(_ name: String) -> String? { items.first(where: { $0.name == name })?.value }

        switch url.host {
        case "flash":
            let color = q("color").flatMap(RGB.init(hex:)) ?? activeProfile.color
            let times = q("times").flatMap(Int.init) ?? 3
            let speed = q("speed").flatMap(Int.init) ?? 200
            if times == 0 {
                let title = q("title") ?? "External alert"
                addAlert(PendingAlert(id: "url:" + title, title: title, color: color))
                flashUnderglow(color, phases: 6, period: Double(speed) / 1000)
            } else {
                flashUnderglow(color, phases: times * 2, period: Double(speed) / 1000)
            }
        case "stop":
            clearAlerts("micropad://stop")
        default:
            break
        }
    }

    // MARK: App menus

    func isRunning(_ bundleID: String) -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
    }

    /// Shortcuts for an app: curated list + every menu item that has a shortcut.
    func shortcutGroups(for bundleID: String) -> [LibraryGroup] {
        var groups = Library.groups(for: [bundleID])
        let known = Set(groups.flatMap { $0.items.map { $0.shortcutDescription } })
        for menu in appMenus[bundleID] ?? [] {
            let items = menu.entries
                .filter { !$0.shortcut.isEmpty && !known.contains($0.shortcut) }
                .map { e in
                    PadAction(kind: .menu, label: e.displayTitle, keyName: e.shortcut,
                              text: e.path.joined(separator: AppMenus.separator))
                }
            if !items.isEmpty { groups.append(LibraryGroup(title: "Menu " + menu.title, items: items)) }
        }
        return groups
    }

    /// Reads (or re-reads) the menus of a running app.
    func loadMenus(_ bundleID: String, force: Bool = false) {
        guard force || appMenus[bundleID] == nil, !loadingMenus.contains(bundleID),
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
        else { return }
        loadingMenus.insert(bundleID)
        let pid = app.processIdentifier
        menuQueue.async { [weak self] in
            let groups = AppMenus.read(pid: pid)
            DispatchQueue.main.async {
                self?.loadingMenus.remove(bundleID)
                if !groups.isEmpty { self?.appMenus[bundleID] = groups }
            }
        }
    }

    // MARK: Alerts

    private func updateWatchTargets() {
        replyWatcher.targets = store.profiles.filter { $0.watchReplies }.flatMap { $0.bundleIDs }
    }

    private func replyReady(_ bundleID: String) {
        Log.write("REPLY ready in \(bundleID)")
        let profile = store.profile(for: bundleID)
        let isFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID
        // If you're already looking at the app, two blinks are enough; otherwise it waits for you.
        let alert = isFront ? nil : PendingAlert(id: "reply:" + bundleID, title: "\(profile.name): reply ready",
                                                 color: profile.color, bundle: bundleID)
        alertFlash(profile.color, pending: alert)
    }

    /// The app is waiting for your permission: fast, continuous blinking in the app's color
    /// (different from the "reply ready" pattern) until you switch to it or press a key.
    private func permissionNeeded(_ bundleID: String) {
        let profile = store.profile(for: bundleID)
        let isFront = NSWorkspace.shared.frontmostApplication?.bundleIdentifier == bundleID
        Log.write("FLASH permission #\(profile.color.hex) app=\(bundleID) front=\(isFront)")
        if !isFront {
            addAlert(PendingAlert(id: "permission:" + bundleID, title: "\(profile.name): waiting for your permission",
                                  color: profile.color, bundle: bundleID))
        }
        flashUnderglow(profile.color, phases: isFront ? 6 : 12, period: 0.12)
    }

    private func notificationArrived(_ n: NotificationDB.Note) {
        // The database writes some identifiers in lowercase ("net.whatsapp.whatsapp"): use the app's own.
        let id = AppInfo.url(n.bundle).flatMap { Bundle(url: $0)?.bundleIdentifier } ?? n.bundle
        guard id != Bundle.main.bundleIdentifier else { return }
        let text = [AppInfo.name(id), n.title, n.body].filter { !$0.isEmpty }.joined(separator: " · ")
        bannerAppeared(text, bundle: id)
    }

    func openFullDiskAccessSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") {
            NSWorkspace.shared.open(url)
        }
        let alert = NSAlert()
        alert.messageText = "Let MicroPad read notifications"
        alert.informativeText = """
            In Privacy & Security, open Full Disk Access and turn on MicroPad (add it with + from \
            the Applications folder if it's missing). MicroPad only reads Notification Center's \
            list of delivered notifications, to light the pad when an app notifies you.
            """
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func bannerAppeared(_ text: String, bundle: String? = nil) {
        recentBanners.insert(text, at: 0)
        if recentBanners.count > 15 { recentBanners.removeLast() }
        // A chat app (profile watching replies) that sends a notification: same alert as "reply ready".
        let chat = store.profiles.first { p in
            guard p.watchReplies else { return false }
            if let bundle { return p.bundleIDs.contains(bundle) }
            return p.bundleIDs.contains { id in
                let name = AppInfo.name(id)
                return !name.isEmpty && name != id && text.localizedCaseInsensitiveContains(name)
            }
        }
        var rule = store.alerts.first(where: { $0.matches(text) })
        // With Gmail connected over IMAP, Gmail's own notifications would only repeat the alert.
        if mailWatcher.isConfigured, let r = rule, r.name.lowercased().contains("gmail") { rule = nil }
        Log.write("BANNER \(bundle ?? "on screen") \(Log.private(String(text.prefix(80)))) → \(chat.map { "app " + $0.name } ?? rule.map { "rule " + $0.name } ?? "none")")
        if let p = chat, let bundle = p.bundleIDs.first {
            let isFront = NSWorkspace.shared.frontmostApplication.map { p.bundleIDs.contains($0.bundleIdentifier ?? "") } ?? false
            let alert = isFront ? nil : PendingAlert(id: "reply:" + bundle, title: "\(p.name): \(Self.bannerSummary(text))",
                                                     color: p.color, bundle: bundle)
            alertFlash(p.color, pending: alert)
        } else if let rule {
            // Read when you open the app it came from. If you're already in that app, two blinks are
            // enough; except for Chrome, where the notification can come from any tab.
            let inFront = bundle != nil && bundle == frontBundleID && !editorIsFront && !tabWatcher.bundleIDs.contains(bundle!)
            let alert = rule.untilPressed && !inFront
                ? PendingAlert(id: "banner:" + rule.name, title: "\(rule.name): \(Self.bannerSummary(text))",
                               color: rule.color, bundle: bundle)
                : nil
            alertFlash(rule.color, pending: alert)
        }
    }

    // MARK: Gmail (IMAP)

    private var mailColor: RGB {
        store.alerts.first(where: { $0.name.lowercased().contains("gmail") })?.color ?? RGB(hex: "ea4335")!
    }

    /// Unread mail right now. Mail already unread when MicroPad starts doesn't alert.
    private func mailUpdated(_ mails: [MailWatcher.Mail]) {
        let unread = Set(mails.map(\.uid))
        if mailFirstCheck {
            mailFirstCheck = false
            mailKnown = unread
            Log.write("MAIL \(unread.count) unread at start")
            return
        }
        let new = unread.subtracting(mailKnown)
        mailKnown.formUnion(unread)
        mailNotified = mailNotified.intersection(unread).union(new)
        guard let latest = mails.last(where: { mailNotified.contains($0.uid) }) else {
            removeAlerts(where: { $0.id == "mail" }, "mail read")
            return
        }
        var title = "Gmail: " + [latest.from, latest.subject].filter { !$0.isEmpty }.joined(separator: " — ")
        if mailNotified.count > 1 { title += " (+\(mailNotified.count - 1))" }
        if !new.isEmpty {
            Log.write("MAIL \(new.count) new · \(mailNotified.count) waiting")
            alertFlash(mailColor, pending: PendingAlert(id: "mail", title: title, color: mailColor))
        } else if let i = pendingAlerts.firstIndex(where: { $0.id == "mail" }), pendingAlerts[i].title != title {
            pendingAlerts[i] = PendingAlert(id: "mail", title: title, color: mailColor)
        }
    }

    func setupMail() {
        let alert = NSAlert()
        alert.messageText = "Gmail alerts"
        alert.informativeText = """
            MicroPad watches your inbox over IMAP and never marks mail as read. \
            Use a Google app password (Google Account → Security → App passwords; it needs \
            2-Step Verification). It is kept in the macOS Keychain.
            """
        let email = NSTextField(frame: NSRect(x: 0, y: 60, width: 300, height: 24))
        email.placeholderString = "you@gmail.com"
        email.stringValue = mailWatcher.account ?? ""
        let pass = NSSecureTextField(frame: NSRect(x: 0, y: 30, width: 300, height: 24))
        pass.placeholderString = mailWatcher.isConfigured ? "App password (leave empty to keep it)" : "App password"
        let which = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 300, height: 25))
        which.addItems(withTitles: ["Primary inbox only", "Whole inbox"])
        which.selectItem(at: mailWatcher.filter.isEmpty ? 1 : 0)
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 86))
        for v in [email, pass, which] as [NSView] { box.addSubview(v) }
        alert.accessoryView = box
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        if mailWatcher.isConfigured { alert.addButton(withTitle: "Turn off") }
        NSApp.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = email
        let answer = alert.runModal()
        if answer == .alertThirdButtonReturn {
            mailWatcher.disable()
            mailNotified = []
            removeAlerts(where: { $0.id == "mail" }, "Gmail turned off")
            Log.write("MAIL turned off")
            onStatusChange?()
            return
        }
        guard answer == .alertFirstButtonReturn else { return }
        let account = email.stringValue.trimmingCharacters(in: .whitespaces)
        let typed = pass.stringValue.replacingOccurrences(of: " ", with: "")
        let password = typed.isEmpty ? (Keychain.read(account) ?? "") : typed
        guard !account.isEmpty, !password.isEmpty else { return }
        mailWatcher.filter = which.indexOfSelectedItem == 0 ? "category:primary" : ""
        MailWatcher.test(account: account, password: password) { [weak self] error in
            guard let self else { return }
            let done = NSAlert()
            if let error {
                done.messageText = "Gmail didn't accept the login"
                done.informativeText = error + "\n\nCheck the address and the app password, and that IMAP is on in Gmail settings."
                Log.write("MAIL setup failed: \(error)")
            } else {
                self.mailFirstCheck = true
                self.mailWatcher.enable(account: account, password: password)
                self.onStatusChange?()
                done.messageText = "Gmail connected"
                done.informativeText = "New mail will light the top of the edge and show up in the key map."
            }
            NSApp.activate(ignoringOtherApps: true)
            done.runModal()
        }
    }

    /// The banner's text without the app name, shortened for the key map.
    private static func bannerSummary(_ text: String) -> String {
        let parts = text.components(separatedBy: " · ")
        let body = parts.count > 1 ? parts.dropFirst().joined(separator: " · ") : text
        return body.count > 60 ? String(body.prefix(60)) + "…" : body
    }

    // MARK: Chrome tabs (Gmail…)

    private func totalCount(_ keyword: String, in tabs: [(title: String, count: Int)]) -> Int {
        tabs.filter { $0.title.localizedCaseInsensitiveContains(keyword) }.map(\.count).reduce(0, +)
    }

    private func tabIncreased(_ title: String) {
        recentBanners.insert("Tab: " + title, at: 0)
        if recentBanners.count > 15 { recentBanners.removeLast() }
        guard let rule = store.alerts.first(where: { $0.matches(title) }) else {
            Log.write("BANNER Tab: \(Log.private(title)) → rule: none")
            return
        }
        Log.write("BANNER Tab: \(Log.private(title)) → rule: \(rule.name)")
        // With Gmail connected over IMAP, the tab title is not needed (and is often late).
        if mailWatcher.isConfigured, rule.name.lowercased().contains("gmail") { return }
        var alert: PendingAlert?
        if rule.untilPressed, let kw = rule.matchedKeyword(title) {
            alert = PendingAlert(id: "tab:" + kw.lowercased(), title: rule.name, color: rule.color,
                                 tabKeyword: kw, tabCount: Self.count(title))
        }
        alertFlash(rule.color, pending: alert)
    }

    private static func count(_ title: String) -> Int { TabTitleWatcher.count(in: title) }

    /// The alert clears when you open that tab or the unread count drops.
    private func tabsUpdated(_ tabs: [(title: String, count: Int)], active: String?) {
        lastTabs = tabs
        removeAlerts(where: { a in
            guard let kw = a.tabKeyword else { return false }
            if let active, active.localizedCaseInsensitiveContains(kw) { return true }
            return self.totalCount(kw, in: tabs) < a.tabCount
        }, "tab opened or unread count dropped")
    }

    /// Alerts to read: 3 blinks of the whole edge, then their color stays on the top LEDs.
    /// Others: 2 quick blinks.
    func alertFlash(_ color: RGB, pending: PendingAlert?) {
        if let pending { addAlert(pending) }
        // Avoid double blinking (e.g. reply ready + a notification from the same app).
        if let last = lastFlash, last.color == color, Date().timeIntervalSince(last.at) < 4 { return }
        lastFlash = (color, Date())
        Log.write("FLASH #\(color.hex) pending=\(pending?.logName ?? "-")")
        flashUnderglow(color, phases: pending != nil ? 6 : 4, period: pending != nil ? 0.3 : 0.18)
    }

    /// Flashes only the edge LEDs; keys keep their profile colors.
    func flashUnderglow(_ color: RGB, phases: Int, period: TimeInterval) {
        guard !asleep, !calibratingEdge else { return } // the pad stays dark while the Mac sleeps
        flashTimer?.invalidate()
        flashColor = color
        flashPhases = phases
        flashOn = false
        flashTimer = Timer.common(every: max(period, 0.05)) { [weak self] _ in
            self?.flashStep()
        }
        flashStep()
    }

    private func flashStep() {
        if flashPhases == 0 {
            stopFlash()
            return
        }
        flashOn.toggle()
        pad.setUnderglow(flashOn ? flashColor : .off)
        if flashPhases > 0 { flashPhases -= 1 }
    }

    /// Ends the blinking; pending alerts stay on the top LEDs.
    func stopFlash() {
        flashTimer?.invalidate()
        flashTimer = nil
        renderEdge()
    }

    func testFlash() {
        flashUnderglow(RGB(hex: "d97757")!, phases: 6, period: 0.2)
    }

    // MARK: System

    func requestAccessibility() {
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        accessibilityOK = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
    }

    func openAccessibilitySettings() {
        // macOS 27 moved the old Accessibility list to "Bypass system and app protections";
        // the old link now opens an unrelated page, so open Privacy & Security and explain.
        let modern = ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27
        let link = modern
            ? "x-apple.systempreferences:com.apple.preference.security"
            : "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        if let url = URL(string: link) { NSWorkspace.shared.open(url) }
        guard modern else { return }
        let alert = NSAlert()
        alert.messageText = "Allow MicroPad to control the Mac"
        alert.informativeText = """
            In Privacy & Security, scroll down and open the list of apps that can bypass system \
            and app protections (it replaced the Accessibility list in macOS 27). \
            Turn on MicroPad, or add it with + from the Applications folder.
            """
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    var launchAtLogin: Bool {
        get { SMAppService.mainApp.status == .enabled }
        set {
            do {
                if newValue { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
            } catch {
                NSLog("MicroPad: login item error \(error)")
            }
            objectWillChange.send()
            onStatusChange?()
        }
    }
}
