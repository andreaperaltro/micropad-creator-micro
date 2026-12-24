import AppKit
import ApplicationServices
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    let controller = AppController()
    private var statusItem: NSStatusItem!
    private var editorWindow: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.write("LAUNCH MicroPad · Accessibility=\(AXIsProcessTrusted())")
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        controller.onStatusChange = { [weak self] in self?.refreshStatus() }
        refreshStatus()

        if !controller.accessibilityOK { controller.requestAccessibility() }
        if let problem = controller.store.problem {
            let alert = NSAlert()
            alert.messageText = "MicroPad settings"
            alert.informativeText = problem
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }

        // First launch: open the editor and enable launch at login.
        if !UserDefaults.standard.bool(forKey: "launchedBefore") {
            UserDefaults.standard.set(true, forKey: "launchedBefore")
            controller.launchAtLogin = true
            openEditor()
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        urls.forEach { controller.handleURL($0) }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openEditor()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        controller.shutDown()
    }

    // MARK: Menu bar

    private func refreshStatus() {
        guard let button = statusItem?.button else { return }
        let symbol = controller.connected ? "square.grid.3x3.fill" : "square.grid.3x3"
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: "MicroPad")
        button.appearsDisabled = !controller.connected

        let menu = NSMenu()
        let status = controller.connected
            ? "Pad connected · \(controller.activeProfile.name)"
            : "Pad not connected"
        menu.addItem(withTitle: status, action: nil, keyEquivalent: "").isEnabled = false
        if !controller.frontAppName.isEmpty {
            menu.addItem(withTitle: "Active app: \(controller.frontAppName)", action: nil, keyEquivalent: "").isEnabled = false
        }
        menu.addItem(.separator())
        menu.addItem(item("Open editor…", #selector(openEditorAction), "e"))
        menu.addItem(item("Test flash", #selector(testFlash), ""))
        if !controller.pendingAlerts.isEmpty {
            menu.addItem(item("Dismiss alerts (\(controller.pendingAlerts.count))", #selector(dismissAlerts), ""))
        }
        let clears = item("Any pad key dismisses alerts", #selector(toggleKeyClears), "")
        clears.state = controller.keyClearsAlerts ? .on : .off
        menu.addItem(clears)
        let keys = item("Key LEDs", #selector(toggleKeyLEDs), "")
        keys.state = controller.keyLEDs ? .on : .off
        menu.addItem(keys)
        let map = item("Key map (bottom-right key)", #selector(toggleOverlayKey), "")
        map.state = controller.overlayKey ? .on : .off
        menu.addItem(map)
        let edge = item("Edge LEDs", #selector(toggleEdgeLEDs), "")
        edge.state = controller.edgeLEDs ? .on : .off
        menu.addItem(edge)
        menu.addItem(item("Set up edge LEDs…", #selector(setupEdge), ""))
        menu.addItem(item(controller.mailWatcher.isConfigured ? "Gmail alerts: on…" : "Set up Gmail alerts…", #selector(setupMail), ""))
        for (i, k) in controller.keepAwake.enumerated() {
            let awake = item("Keep \(k.name) running in the background", #selector(toggleKeepAwake(_:)), "")
            awake.tag = i
            awake.state = k.enabled ? .on : .off
            menu.addItem(awake)
            if k.needsRestart {
                let again = item("⚠︎ Reopen \(k.name) to apply it", #selector(restartApp(_:)), "")
                again.tag = i
                menu.addItem(again)
            }
        }
        menu.addItem(.separator())
        let login = item("Launch at login", #selector(toggleLogin), "")
        login.state = controller.launchAtLogin ? .on : .off
        menu.addItem(login)
        let detail = item("Detailed log (includes titles and texts)", #selector(toggleDetailedLog), "")
        detail.state = Log.detailed ? .on : .off
        menu.addItem(detail)
        if !controller.notificationDB.readable {
            menu.addItem(item("⚠︎ Allow reading notifications…", #selector(openFullDiskAccess), ""))
        }
        if !controller.accessibilityOK {
            menu.addItem(.separator())
            menu.addItem(item("⚠︎ Grant Accessibility permission…", #selector(openAccessibility), ""))
        }
        menu.addItem(.separator())
        menu.addItem(item("Quit MicroPad", #selector(quit), "q"))
        statusItem.menu = menu
    }

    private func item(_ title: String, _ action: Selector, _ key: String) -> NSMenuItem {
        let i = NSMenuItem(title: title, action: action, keyEquivalent: key)
        i.target = self
        return i
    }

    @objc private func openEditorAction() { openEditor() }
    @objc private func testFlash() { controller.testFlash() }
    @objc private func toggleKeyLEDs() { controller.keyLEDs.toggle() }
    @objc private func toggleEdgeLEDs() { controller.edgeLEDs.toggle() }
    @objc private func setupEdge() { controller.setupEdgeLEDs() }
    @objc private func setupMail() { controller.setupMail() }
    @objc private func openFullDiskAccess() { controller.openFullDiskAccessSettings() }
    @objc private func toggleOverlayKey() { controller.overlayKey.toggle() }
    @objc private func dismissAlerts() { controller.clearAlerts("dismissed from the menu") }
    @objc private func toggleKeyClears() { controller.keyClearsAlerts.toggle() }
    @objc private func toggleDetailedLog() { Log.detailed.toggle(); refreshStatus() }
    @objc private func restartApp(_ sender: NSMenuItem) { controller.keepAwake[sender.tag].restart() }
    @objc private func toggleKeepAwake(_ sender: NSMenuItem) {
        let awake = controller.keepAwake[sender.tag]
        awake.enabled.toggle()
        guard awake.needsRestart else { return }
        let alert = NSAlert()
        alert.messageText = "Reopen \(awake.name) now?"
        alert.informativeText = """
            \(awake.name) pauses when its window isn't visible, so its replies can't be announced. \
            MicroPad can open it with an option that keeps it running. Finish what is in progress \
            there first. From now on this happens by itself: \(awake.name) closes and opens again \
            once, right after you start it.
            """
        alert.addButton(withTitle: "Reopen")
        alert.addButton(withTitle: "Later")
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { awake.restart() }
    }
    @objc private func toggleLogin() { controller.launchAtLogin.toggle() }
    @objc private func openAccessibility() { controller.requestAccessibility(); controller.openAccessibilitySettings() }
    @objc private func quit() { NSApp.terminate(nil) }

    // MARK: Editor

    func openEditor() {
        if editorWindow == nil {
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 1080, height: 680),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered, defer: false)
            window.title = "MicroPad"
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(
                rootView: EditorView()
                    .environmentObject(controller)
                    .environmentObject(controller.store))
            window.center()
            NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { _ in
                // Give focus back to the previous app so the pad goes back to work.
                NSApp.hide(nil)
            }
            editorWindow = window
        }
        NSApp.activate(ignoringOtherApps: true)
        editorWindow?.makeKeyAndOrderFront(nil)
    }
}
