import AppKit
import ApplicationServices

// MARK: Accessibility tree helpers

enum AX {
    static func attr(_ el: AXUIElement, _ name: String) -> AnyObject? {
        var value: AnyObject?
        return AXUIElementCopyAttributeValue(el, name as CFString, &value) == .success ? value : nil
    }

    static func string(_ el: AXUIElement, _ name: String) -> String? {
        attr(el, name) as? String
    }

    static func children(_ el: AXUIElement) -> [AXUIElement] {
        (attr(el, kAXChildrenAttribute as String) as? [AXUIElement]) ?? []
    }

    static func windows(_ app: AXUIElement) -> [AXUIElement] {
        (attr(app, kAXWindowsAttribute as String) as? [AXUIElement]) ?? []
    }

    static func size(_ el: AXUIElement) -> CGSize? {
        guard let v = attr(el, kAXSizeAttribute as String), CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
        var size = CGSize.zero
        // swiftlint:disable:next force_cast
        AXValueGetValue(v as! AXValue, .cgSize, &size)
        return size
    }

    /// Breadth-first walk; `visit` returns true to stop.
    /// reversed: visits the last children first (useful for elements at the bottom of a page).
    /// Returns true if the whole tree was visited (not cut short by limit, deadline or `visit`).
    @discardableResult
    static func walk(_ roots: [AXUIElement], limit: Int, deadline: Date, reversed: Bool = false,
                     visit: (AXUIElement) -> Bool) -> Bool {
        var queue = roots
        var index = 0
        while index < queue.count {
            if index >= limit { return false }
            if index % 50 == 0 && Date() > deadline { return false }
            let el = queue[index]
            index += 1
            if visit(el) { return false }
            let kids = children(el)
            queue.append(contentsOf: reversed ? kids.reversed() : kids)
        }
        return true
    }

    static func parent(_ el: AXUIElement) -> AXUIElement? {
        guard let p = attr(el, kAXParentAttribute as String) else { return nil }
        return (p as! AXUIElement) // swiftlint:disable:this force_cast
    }
}

// MARK: Reply ready (Claude, ChatGPT…)

/// Polls chat apps: while writing a reply they show a
/// "Stop" button. When that button disappears, the reply is ready. Stop words include localized labels.
final class ReplyWatcher {
    var onReply: ((String) -> Void)?
    /// The app is waiting for your permission ("Allow once" / "Deny" buttons).
    var onPermission: ((String) -> Void)?

    private let queue = DispatchQueue(label: "micropad.replies", qos: .utility)
    private let lock = NSLock()
    private var _targets: [String] = []
    private var _lastSwitch = Date.distantPast
    private var generating: [String: Bool] = [:]
    private var idleStreak: [String: Int] = [:]
    private var doneStreak: [String: Int] = [:]
    private var timer: Timer?

    /// Labels that start with one of these are "stop generating" buttons
    /// (English and Italian UIs: "Stop response", "Interrompi la risposta"…).
    private static let stopWords = ["stop", "interrompi", "ferma"]
    /// …unless they're about dictation or recording ("Stop dictation", "Arresta dettatura").
    private static let excludedWords = ["dettatura", "dictation", "registrazione", "recording", "vocale", "voice",
                                        "caricamento", "loading", "download"]
    /// Message actions that appear under the last reply only once it's complete
    /// ("Retry", "Read aloud"…): positive proof the reply finished. "Copy message" doesn't count:
    /// your own messages have it too.
    /// "Send" is not enough: during multi-step replies (tool use) the Stop button disappears
    /// for a few seconds between steps and "Send message" shows up meanwhile.
    private static let doneWords = ["riprova", "retry", "rigenera", "regenerate", "leggi ad alta voce", "read aloud"]
    /// Buttons of a permission request ("Allow once", "Deny"…): the app is waiting for you.
    private static let permissionWords = ["consenti", "allow", "approva", "approve"]
    private var asking: [String: Bool] = [:]
    /// Checks in a row that must show the proof before alerting (0.5 s apart).
    private static let doneChecksNeeded = 3
    /// Seconds after an app or desktop switch during which "reply finished" is not trusted:
    /// apps briefly stop exposing their UI while they're being switched away from.
    private static let switchGrace: TimeInterval = 1.5
    /// Without positive proof: consecutive "no Stop button" checks needed (0.5 s apart).
    /// Long enough to ride out the pauses between the steps of a multi-step reply.
    private static let idleChecksNeeded = 14
    /// Check interval while a reply is being written, and otherwise.
    private static let fastInterval: TimeInterval = 0.5
    private static let slowEvery = 3 // slow checks = every 3rd fast tick (1.5 s)
    private var tickCount = 0

    var targets: [String] {
        get { lock.lock(); defer { lock.unlock() }; return _targets }
        set { lock.lock(); _targets = newValue; lock.unlock() }
    }

    /// Call on every app activation (including desktop switches).
    func noteAppSwitch() {
        lock.lock(); _lastSwitch = Date(); lock.unlock()
    }

    private var lastSwitch: Date {
        lock.lock(); defer { lock.unlock() }; return _lastSwitch
    }

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: Self.fastInterval, repeats: true) { [weak self] _ in
            guard let self else { return }
            let ids = self.targets
            let running = ids.compactMap { id in
                NSRunningApplication.runningApplications(withBundleIdentifier: id).first.map { (id, $0.processIdentifier) }
            }
            let front = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            // Skip this round if the previous check is still running (scans can take ~1 s).
            self.lock.lock()
            let busy = self.ticking
            self.ticking = true
            self.lock.unlock()
            guard !busy else { return }
            self.queue.async {
                self.tick(running, front: front)
                self.lock.lock(); self.ticking = false; self.lock.unlock()
            }
        }
    }

    private var ticking = false

    // Per app: the Stop button last found and the area around the chat input. Watching these
    // directly also works when the app sits on another desktop, where its windows aren't listed.
    private var stopElement: [String: AXUIElement] = [:]
    private var inputArea: [String: AXUIElement] = [:]
    /// Last time a check could actually see the app (Stop present or surely absent).
    private var lastConclusive: [String: Date] = [:]

    /// When each chat app was last in front: for a while after you leave it, it's still checked
    /// closely, so a reply you sent just before switching away is still noticed.
    private var lastFront: [String: Date] = [:]
    static let afterLeaving: TimeInterval = 20

    private var lastPid: [String: pid_t] = [:]

    private func forget(_ id: String) {
        generating[id] = nil
        idleStreak[id] = nil
        doneStreak[id] = nil
        asking[id] = nil
        stopElement[id] = nil
        inputArea[id] = nil
        actionsAtStart[id] = nil
        chatAtStart[id] = nil
        elsewhere[id] = nil
        enhancedAsked[id] = nil
        contentSeen.remove(id)
        stepWait[id] = nil
    }

    // Reply actions ("Retry", "Read aloud") on screen while the reply is being written. Once it's
    // complete it gets its own, which weren't there before: proof that doesn't need the long wait.
    // Missing = not counted yet or not possible, so only the long wait is used.
    private var actionsAtStart: [String: [AXUIElement]] = [:]
    /// Title of the chat window when the reply started, to notice that another chat is now shown.
    private var chatAtStart: [String: String] = [:]

    private func chatTitle(_ app: AXUIElement) -> String? {
        for attr in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            if let w = AX.attr(app, attr as String), CFGetTypeID(w) == AXUIElementGetTypeID() {
                return AX.string(w as! AXUIElement, kAXTitleAttribute as String) // swiftlint:disable:this force_cast
            }
        }
        return nil
    }

    /// Checks spent waiting for a single step ("Stop: command…") while the main Stop button is gone.
    private var stepWait: [String: Int] = [:]
    private var elsewhere: [String: Date] = [:]
    private static let maxElsewhere: TimeInterval = 900
    private static let wholeWindowEvery = 30 // 15 s
    private static let blindEvery = 12 // 6 s
    private static let blindAfter: TimeInterval = 60
    private static let maxStepWait = 120 // 1 minute: a background job can outlive the reply

    /// The reply actions in the window, and whether any Stop button is there.
    private func replyActions(_ app: AXUIElement, _ id: String) -> (actions: [AXUIElement], stop: Bool, complete: Bool) {
        var found: [AXUIElement] = []
        var stop = false
        let roots = windows(of: app)
        let complete = !roots.isEmpty && AX.walk(roots, limit: 30000, deadline: Date().addingTimeInterval(1.2), reversed: true) { el in
            if let label = self.buttonLabel(el) {
                if Self.isDone(label, app: id) { found.append(el) }
                if self.isStop(label) { stop = true }
            }
            return false
        }
        return (found, stop, complete)
    }

    /// Windows on the current desktop, plus the main/focused window wherever it is.
    private func windows(of app: AXUIElement) -> [AXUIElement] {
        var roots = AX.windows(app)
        for attr in [kAXMainWindowAttribute, kAXFocusedWindowAttribute] {
            if let w = AX.attr(app, attr as String), CFGetTypeID(w) == AXUIElementGetTypeID() {
                let win = w as! AXUIElement // swiftlint:disable:this force_cast
                if !roots.contains(where: { CFEqual($0, win) }) { roots.append(win) }
            }
        }
        return roots
    }

    private func tick(_ running: [(String, pid_t)], front: String?) {
        if let front { lastFront[front] = Date() }
        guard AXIsProcessTrusted() else { return }
        let runningIDs = Set(running.map { $0.0 })
        for id in generating.keys where !runningIDs.contains(id) { forget(id) }
        // The app was restarted: what we knew about its window is no longer valid.
        for (id, pid) in running where lastPid[id] != pid {
            if lastPid[id] != nil { forget(id) }
            lastPid[id] = pid
        }
        let recentlySwitched = Date().timeIntervalSince(lastSwitch) < Self.switchGrace
        tickCount += 1
        let slowTick = tickCount % Self.slowEvery == 0

        for (id, pid) in running {
            // Apps that are writing are checked every tick, the others every 1.5 s.
            let justLeft = Date().timeIntervalSince(lastFront[id] ?? .distantPast) < Self.afterLeaving
            guard generating[id] == true || justLeft || slowTick else { continue }
            // Writing, but nothing about it could be seen for a while (its window is out of reach):
            // look every 6 s instead of reading everything twice a second.
            if generating[id] == true, front != id, tickCount % Self.blindEvery != 0,
               Date().timeIntervalSince(lastConclusive[id] ?? .distantPast) > Self.blindAfter { continue }
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.3)
            // Electron apps (like Claude) only expose web content when asked to.
            AXUIElementSetAttributeValue(app, "AXManualAccessibility" as CFString, kCFBooleanTrue)

            // A reply can only start after you write in the app, so the expensive full-window scan
            // is needed only for the app in front or one that's already writing; for the others a
            // quick look at the area around the chat input (if known) is enough.
            // Its content hasn't shown up yet (just opened): keep looking, so it's asked for in time.
            let fullScan = front == id || generating[id] == true || justLeft || !contentSeen.contains(id)
            if !fullScan && inputArea[id] == nil { continue }
            let wasVisibleAt = lastConclusive[id] ?? .distantPast
            // Reading the area around the input is enough (and much cheaper); now and then look at the
            // whole window anyway, in case the app rebuilt it.
            let wholeWindow = generating[id] != true && tickCount % Self.wholeWindowEvery == 0
            let scan = hasStopButton(app, id: id, fullScan: fullScan, skipArea: wholeWindow && fullScan)
            if scan.stop != nil || scan.done || scan.asking { lastConclusive[id] = Date() }

            // Permission request: alert once when it appears; re-arm once it's gone.
            if scan.asking {
                if asking[id] != true {
                    asking[id] = true
                    Log.write("PERMISSION requested in \(id)")
                    DispatchQueue.main.async { self.onPermission?(id) }
                }
                idleStreak[id] = 0
                doneStreak[id] = 0
                continue // waiting for you, not finished
            } else if scan.stop != nil {
                asking[id] = false
            }

            var lastProof = "?"

            // Reply finished: alert, unless we only found out now that you're back on the app
            // after not being able to see it (you're already looking at the answer).
            func finished(_ how: String) {
                generating[id] = false
                idleStreak[id] = 0
                stopElement[id] = nil // the input area stays known: the next Stop button shows up there
                actionsAtStart[id] = nil
                chatAtStart[id] = nil
                let blind = Date().timeIntervalSince(wasVisibleAt) > 3
                if front == id && blind {
                    Log.write("REPLY \(id) writing=false (\(how)) — no alert: app was not visible until now")
                } else {
                    Log.write("REPLY \(id) writing=false (\(how); reply actions \(lastProof))")
                    DispatchQueue.main.async { self.onReply?(id) }
                }
            }

            // A reply that starts in the chat now on screen replaces the one we were waiting for.
            if scan.stop == true, let title = chatTitle(app), chatAtStart[id] != title {
                if chatAtStart[id] != nil { Log.write("REPLY \(id) the chat on screen changed") }
                chatAtStart[id] = title
                actionsAtStart[id] = nil
                elsewhere[id] = nil
            }
            var proof = false
            if scan.stop == false, generating[id] == true, !recentlySwitched {
                // (A chat without earlier replies is new: there the title changes because it gets its name.)
                if let before = chatAtStart[id], let title = chatTitle(app), title != before,
                   actionsAtStart[id]?.isEmpty == false {
                    // Another chat is on screen: its buttons say nothing about the reply being written.
                    if elsewhere[id] == nil {
                        elsewhere[id] = Date()
                        Log.write("REPLY \(id) another chat is shown: waiting")
                    } else if Date().timeIntervalSince(elsewhere[id]!) > Self.maxElsewhere {
                        Log.write("REPLY \(id) gave up waiting for that chat")
                        generating[id] = false
                        elsewhere[id] = nil
                        actionsAtStart[id] = nil
                        chatAtStart[id] = nil
                    }
                    idleStreak[id] = 0
                    doneStreak[id] = 0
                    continue
                }
                elsewhere[id] = nil
                let now = replyActions(app, id)
                lastProof = "\(actionsAtStart[id].map { "\($0.count)" } ?? "?")→\(now.actions.count), \(now.actions.filter { a in actionsAtStart[id]?.contains { CFEqual($0, a) } ?? false }.count) kept"
                if now.stop, (stepWait[id] ?? 0) < Self.maxStepWait {
                    // The main Stop button turns into Send while you type a message, but a step is
                    // still running: not finished.
                    stepWait[id] = (stepWait[id] ?? 0) + 1
                    idleStreak[id] = 0
                    doneStreak[id] = 0
                    continue
                }
                if let before = actionsAtStart[id] {
                    proof = now.actions.contains { a in !before.contains { CFEqual($0, a) } }
                }
            }
            if proof {
                let n = (doneStreak[id] ?? 0) + 1
                doneStreak[id] = n
                if n >= Self.doneChecksNeeded {
                    doneStreak[id] = 0
                    finished("reply actions visible")
                    continue
                }
            } else {
                doneStreak[id] = 0
            }
            switch scan.stop {
            case .some(true):
                if generating[id] != true {
                    Log.write("REPLY \(id) writing=true")
                } else if actionsAtStart[id] == nil {
                    let now = replyActions(app, id)
                    if now.complete { actionsAtStart[id] = now.actions }
                    Log.write("REPLY \(id) reply actions on screen: \(now.complete ? "\(now.actions.count)" : "unknown")")
                }
                generating[id] = true
                idleStreak[id] = 0
                stepWait[id] = 0
            case .some(false) where generating[id] == true && !recentlySwitched:
                let n = (idleStreak[id] ?? 0) + 1
                idleStreak[id] = n
                if n >= Self.idleChecksNeeded {
                    finished("confirmed \(n)x")
                }
            case .some(false):
                if generating[id] == nil { generating[id] = false }
                if recentlySwitched { idleStreak[id] = 0 }
            case .none:
                // Couldn't see the whole window: no conclusion either way.
                break
            }
        }
    }

    private var lastDump: [String: Date] = [:]
    private var loggedStopLabels: Set<String> = []

    private func buttonLabel(_ el: AXUIElement) -> String? {
        guard AX.string(el, kAXRoleAttribute as String) == (kAXButtonRole as String) else { return nil }
        let label = [kAXDescriptionAttribute, kAXTitleAttribute, kAXHelpAttribute]
            .compactMap { AX.string(el, $0 as String) }
            .joined(separator: " ")
        return label
    }

    /// Only labels that start with the word, so chat titles in the sidebar aren't mistaken
    /// for the button; dictation/recording buttons are excluded.
    private func isStop(_ label: String) -> Bool {
        let l = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard Self.stopWords.contains(where: { l.hasPrefix($0) }),
              !Self.excludedWords.contains(where: { l.contains($0) }) else { return false }
        if !loggedStopLabels.contains(l) {
            loggedStopLabels.insert(l)
            Log.write("REPLY stop button found: \"\(label)\"")
        }
        return true
    }

    /// Buttons next to the chat input when nothing is being written.
    private static let composerWords = ["invia", "send", "detta", "dictate", "avvia voce", "start voice",
                                        "avvia la modalità vocale", "use voice"]

    static func isComposer(_ label: String) -> Bool {
        let l = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return composerWords.contains(where: { l.hasPrefix($0) })
    }

    /// Climbs from one of those buttons to the smallest part that also holds the text field,
    /// plus one level. nil if there is no text field nearby.
    private func composerArea(around button: AXUIElement) -> AXUIElement? {
        var node = button
        for _ in 0..<8 {
            guard let p = AX.parent(node) else { return nil }
            node = p
            var hasField = false
            AX.walk([node], limit: 300, deadline: Date().addingTimeInterval(0.1)) { el in
                let role = AX.string(el, kAXRoleAttribute as String)
                hasField = role == (kAXTextAreaRole as String) || role == (kAXTextFieldRole as String)
                return hasField
            }
            if hasField { return AX.parent(node) ?? node }
        }
        return nil
    }

    static func isDone(_ label: String, app: String = "") -> Bool {
        let l = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        // In ChatGPT a finished reply has a plain "Copy" (your messages have "Copy message").
        if app == KeepAwake.chatGPT, ["copia", "copy", "copia copia", "copy copy"].contains(l) { return true }
        return doneWords.contains(where: { l.hasPrefix($0) })
    }

    /// stop: true = Stop button visible, false = surely not there, nil = couldn't tell.
    /// done: a "reply finished" button (Send, Retry…) was seen near the input.
    /// The Stop button sits next to the text field: start from the focused element
    /// and walk up; if needed, scan the window starting from the bottom.
    private func isAsking(_ label: String) -> Bool {
        let l = label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return Self.permissionWords.contains(where: { l.hasPrefix($0) })
    }

    private var enhancedAsked: [String: Date] = [:]
    /// Apps whose window content (not just the frame) has been visible to MicroPad.
    private var contentSeen: Set<String> = []
    private static let contentButtons = 5

    private func hasStopButton(_ app: AXUIElement, id: String, fullScan: Bool, skipArea: Bool = false)
        -> (stop: Bool?, done: Bool, asking: Bool) {
        var found = false
        var foundElement: AXUIElement?
        var done = false
        var asking = false
        var seen: [String] = []
        var composerButton: AXUIElement?
        let check: (AXUIElement) -> Bool = { el in
            guard let label = self.buttonLabel(el) else { return false }
            if composerButton == nil, Self.isComposer(label) { composerButton = el }
            if !label.isEmpty && seen.count < 40 && !seen.contains(label) { seen.append(label) }
            if self.isStop(label) { found = true; foundElement = el; return true }
            if Self.isDone(label, app: id) { done = true }
            if self.isAsking(label) { asking = true }
            return false
        }

        // 1. The Stop button we already know about: still there and still "Stop"?
        if let el = stopElement[id], let label = buttonLabel(el), isStop(label) {
            return (true, false, false)
        }
        // 2. The area around the chat input: look inside it (works on other desktops too).
        if !skipArea, let area = inputArea[id], AX.string(area, kAXRoleAttribute as String) != nil {
            let whole = AX.walk([area], limit: 3000, deadline: Date().addingTimeInterval(0.4), reversed: true, visit: check)
            if found {
                stopElement[id] = foundElement
                return (true, false, false)
            }
            if whole { return (false, done, asking) }
        }

        guard fullScan else { return (nil, false, asking) }

        if let focusedObj = AX.attr(app, kAXFocusedUIElementAttribute as String) {
            var node: AXUIElement? = (focusedObj as! AXUIElement) // swiftlint:disable:this force_cast
            for _ in 0..<6 {
                guard let n = node, !found else { break }
                AX.walk([n], limit: 1500, deadline: Date().addingTimeInterval(0.3), reversed: true, visit: check)
                node = AX.parent(n)
            }
        }
        var complete = false
        if !found {
            let roots = windows(of: app)
            complete = !roots.isEmpty && AX.walk(roots, limit: 30000, deadline: Date().addingTimeInterval(1.2),
                                                  reversed: true, visit: check)
        }
        if found, let el = foundElement {
            stopElement[id] = el
            var area = el
            for _ in 0..<4 { if let p = AX.parent(area) { area = p } }
            inputArea[id] = area
        }

        // Not writing: remember where the chat input is, so the next checks read only that part
        // (the Stop button takes the place of Send).
        if !found, let el = composerButton, let area = composerArea(around: el) { inputArea[id] = area }

        // Some Chromium apps (the newer ChatGPT app) ignore AXManualAccessibility and show an empty
        // window, or just its frame. Ask again the way screen readers do, until the content is there.
        if found || seen.count >= Self.contentButtons {
            contentSeen.insert(id)
        } else if complete, Date().timeIntervalSince(enhancedAsked[id] ?? .distantPast) > 10 {
            enhancedAsked[id] = Date()
            AXUIElementSetAttributeValue(app, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            Log.write("REPLY \(id): window looks empty, asking for its content (AXEnhancedUserInterface)")
        }

        // Every 30 s, log the buttons seen, to learn how the Stop button is labeled.
        let key = "\(id)-\(found)"
        if Date().timeIntervalSince(lastDump[key] ?? .distantPast) > 30 {
            lastDump[key] = Date()
            Log.write("REPLY buttons seen in \(id) (stop=\(found), complete=\(complete)): \(Log.detailed ? seen.joined(separator: " | ") : "\(seen.count)")")
        }
        if found { return (true, false, false) }
        return (complete ? false : nil, done, asking)
    }
}

// MARK: Notification banners

/// Reads notification banners as they appear on screen (macOS Notification Center).
final class NotificationWatcher {
    var onBanner: ((String) -> Void)?
    /// Main thread. False = nothing to do: notifications come from the database.
    var isNeeded: () -> Bool = { true }

    private let queue = DispatchQueue(label: "micropad.notifications", qos: .utility)
    private var visible: Set<String> = []
    private var firstTick = true
    private var timer: Timer?

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 0.7, repeats: true) { [weak self] _ in
            guard let self, self.isNeeded(),
                  let nc = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.notificationcenterui").first
            else { return }
            let pid = nc.processIdentifier
            self.queue.async { self.tick(pid) }
        }
    }

    private func tick(_ pid: pid_t) {
        guard AXIsProcessTrusted() else { return }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.3)

        var current: Set<String> = []
        var shapes: Set<String> = []
        for window in AX.windows(app) {
            // The full Notification Center panel is tall: skip it, we only want banners.
            if let size = AX.size(window), size.height > 600 { continue }
            for banner in bannerTexts(in: window) { current.insert(banner) }
            shapes.insert(shape(of: window))
        }
        // Diagnostics: log each new kind of window, to learn how banners look on this macOS.
        for sh in shapes.subtracting(seenShapes) { Log.write("NC window: \(sh)") }
        seenShapes.formUnion(shapes)

        let new = current.subtracting(visible)
        visible = current
        // On the first pass, ignore what's already on screen (widgets, old banners).
        if firstTick { firstTick = false; return }
        for t in new { Log.write("NOTIFICATION seen: \(Log.private(t))") }
        guard !new.isEmpty else { return }
        DispatchQueue.main.async {
            for text in new { self.onBanner?(text) }
        }
    }

    private var seenShapes: Set<String> = []

    private func shape(of window: AXUIElement) -> String {
        var subroles: [String] = []
        AX.walk([window], limit: 200, deadline: Date().addingTimeInterval(0.2)) { el in
            let r = (AX.string(el, kAXRoleAttribute as String) ?? "") + "/" + (AX.string(el, kAXSubroleAttribute as String) ?? "")
            if !subroles.contains(r) && subroles.count < 12 { subroles.append(r) }
            return false
        }
        let size = AX.size(window).map { "\(Int($0.width))x\(Int($0.height))" } ?? "?"
        return "\(size) \(subroles.joined(separator: ","))"
    }

    /// One text per banner: groups with a notification subrole, or the whole window.
    private func bannerTexts(in window: AXUIElement) -> [String] {
        var banners: [AXUIElement] = []
        AX.walk([window], limit: 400, deadline: Date().addingTimeInterval(0.3)) { el in
            let subrole = AX.string(el, kAXSubroleAttribute as String) ?? ""
            if subrole.contains("Notification") { banners.append(el) }
            return false
        }
        // Desktop widgets (weather, reminders) live in the same process but are not banners: skip
        // windows without a notification element.
        return banners.map(text(of:)).filter { !$0.isEmpty }
    }

    private func text(of root: AXUIElement) -> String {
        var parts: [String] = []
        AX.walk([root], limit: 200, deadline: Date().addingTimeInterval(0.2)) { el in
            for name in [kAXDescriptionAttribute, kAXTitleAttribute, kAXValueAttribute] {
                if let s = AX.string(el, name as String)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !s.isEmpty, !parts.contains(s) {
                    parts.append(s)
                }
            }
            return false
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: Chrome tab titles

/// Many sites show unread counts in the tab title, e.g. "Inbox (3) - Gmail".
/// When that number grows, the title is reported as if it were a notification.
/// Works without enabling notifications: just keep the tab open (even in the background).
final class TabTitleWatcher {
    var onIncrease: ((String) -> Void)?
    /// On every pass: all tabs (title, number in parentheses or 0) and the title
    /// of the active tab if Chrome is frontmost.
    var onTick: (([(title: String, count: Int)], String?) -> Void)?
    var bundleIDs = ["com.google.Chrome"]
    /// Main thread. False = no alert depends on tab titles, so Chrome is left alone.
    var isNeeded: () -> Bool = { true }

    private let queue = DispatchQueue(label: "micropad.tabs", qos: .utility)
    private var counts: [String: Int] = [:]
    private var timer: Timer?

    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 3, repeats: true) { [weak self] _ in
            guard let self, self.isNeeded() else { return }
            let pids = self.bundleIDs.flatMap {
                NSRunningApplication.runningApplications(withBundleIdentifier: $0).map(\.processIdentifier)
            }
            let front = NSWorkspace.shared.frontmostApplication
            let frontPid = self.bundleIDs.contains(front?.bundleIdentifier ?? "") ? front?.processIdentifier : nil
            self.queue.async { self.tick(pids, frontPid: frontPid) }
        }
    }

    private static let countRegex = try! NSRegularExpression(pattern: #"\((\d+)\)"#) // swiftlint:disable:this force_try
    // Chrome adds changing info to titles (memory usage, "Pinned"): strip it from the key.
    private static let noiseRegex = try! NSRegularExpression( // swiftlint:disable:this force_try
        pattern: #"\s*-\s*(Memoria utilizzata|Memory usage)[^-]*|\s*-\s*(Fissata|Pinned)\b|\d+([.,]\d+)?\s*(MB|GB|KB)"#,
        options: [.caseInsensitive])

    static func cleanKey(_ title: String) -> String {
        var s = title
        for re in [countRegex, noiseRegex] {
            s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "")
        }
        return s.trimmingCharacters(in: .whitespaces)
    }

    static func count(in title: String) -> Int {
        let range = NSRange(title.startIndex..., in: title)
        guard let m = countRegex.firstMatch(in: title, range: range),
              let r = Range(m.range(at: 1), in: title) else { return 0 }
        return Int(title[r]) ?? 0
    }

    private func tick(_ pids: [pid_t], frontPid: pid_t?) {
        guard AXIsProcessTrusted(), !pids.isEmpty else { return }
        var seen: [String: Int] = [:]
        var titles: [String: String] = [:]
        var all: [(title: String, count: Int)] = []
        var activeTitle: String?

        for pid in pids {
            let app = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(app, 0.3)
            if pid == frontPid, let wObj = AX.attr(app, kAXFocusedWindowAttribute as String) {
                activeTitle = AX.string(wObj as! AXUIElement, kAXTitleAttribute as String) // swiftlint:disable:this force_cast
            }
            for window in AX.windows(app) {
                for title in tabTitles(window) {
                    let n = Self.count(in: title)
                    all.append((title, n))
                    guard n > 0 else { continue }
                    // Key = title without the number or changing info, so the same tab is recognized.
                    let key = Self.cleanKey(title)
                    seen[key] = max(seen[key] ?? 0, n)
                    titles[key] = title
                }
            }
        }
        DispatchQueue.main.async { self.onTick?(all, activeTitle) }

        var increased: [String] = []
        if Set(seen.keys) != Set(counts.keys) { Log.write("TABS with counter: \(seen.map { "\(Log.private($0.key))=\($0.value)" }.joined(separator: " | "))") }
        for (key, n) in seen {
            if let old = counts[key], n > old, let t = titles[key] { increased.append(t) }
        }
        counts = seen
        guard !increased.isEmpty else { return }
        DispatchQueue.main.async {
            for t in increased { self.onIncrease?(t) }
        }
    }

    private func tabTitles(_ window: AXUIElement) -> [String] {
        var out: [String] = []
        AX.walk([window], limit: 1500, deadline: Date().addingTimeInterval(0.5)) { el in
            let role = AX.string(el, kAXRoleAttribute as String) ?? ""
            if role == (kAXTabGroupRole as String) {
                for tab in AX.children(el) {
                    if let t = AX.string(tab, kAXTitleAttribute as String) ?? AX.string(tab, kAXDescriptionAttribute as String),
                       !t.isEmpty { out.append(t) }
                }
            }
            return false
        }
        // If tabs aren't exposed, fall back to the window title (active tab).
        if out.isEmpty, let t = AX.string(window, kAXTitleAttribute as String) { out.append(t) }
        return out
    }
}
