import AppKit
import Network
import XCTest
@testable import MicroPad

final class SafeStoreTests: XCTestCase {
    private var store: SafeStore!

    override func setUpWithError() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        store = SafeStore(folder: dir)
    }

    func testDamagedFileIsKeptAndBackupIsUsed() throws {
        var mine = DefaultProfiles.all()
        mine[0].name = "Mine"
        try store.save(mine, "profiles")
        store.backup("profiles")
        try Data("{broken".utf8).write(to: store.url("profiles"))

        let (value, outcome) = store.load([Profile].self, "profiles")
        XCTAssertEqual(outcome, .restored)
        XCTAssertEqual(value, mine)
        let names = try FileManager.default.contentsOfDirectory(atPath: store.folder.path)
        XCTAssertTrue(names.contains { $0.hasPrefix("profiles.unreadable-") })
    }

    func testMissingAndUnreadable() throws {
        XCTAssertEqual(store.load([Int].self, "x").1, .missing)
        try Data("nope".utf8).write(to: store.url("x"))
        XCTAssertEqual(store.load([Int].self, "x").1, .unreadable)
    }

    func testBackupsAreRotatedAndNotRepeated() throws {
        for i in 0..<20 {
            try store.save([i], "x")
            store.backup("x")
            store.backup("x")
            usleep(3000)
        }
        XCTAssertEqual(store.backups("x").count, SafeStore.backupsKept)
        XCTAssertEqual(try JSONDecoder().decode([Int].self, from: Data(contentsOf: store.backups("x").last!)), [19])
    }

    func testOldAlertFilesStillLoad() throws {
        let rules = try JSONDecoder().decode([AlertRule].self, from: Data(#"[{"name":"WhatsApp","keywords":"whatsapp"}]"#.utf8))
        XCTAssertTrue(rules[0].enabled)
        XCTAssertTrue(rules[0].matches("New message on WhatsApp"))
    }
}

final class ParsingTests: XCTestCase {
    func testMailHeaders() {
        let mails = MailWatcher.parseHeaders([
            "* 1 FETCH (UID 42 BODY[HEADER.FIELDS (FROM SUBJECT)] {90}",
            "From: \"Mario Rossi\" <mario@example.com>",
            "Subject: =?UTF-8?B?UGVyY2jDqQ==?=",
            " =?UTF-8?Q?_no=3F?=", "", ")",
        ])
        XCTAssertEqual(mails, [MailWatcher.Mail(uid: 42, from: "Mario Rossi", subject: "Perché no?")])
        XCTAssertEqual(MailWatcher.parseSearch(["* SEARCH 9 3 5", "* 4 EXISTS"]), [3, 5, 9])
    }

    func testNotificationContent() throws {
        let plist: [String: Any] = ["req": ["titl": "Anna", "body": "Ciao"]]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .binary, options: 0)
        let n = NotificationDB.note(bundle: "net.whatsapp.WhatsApp", data: data)
        XCTAssertEqual(n.title, "Anna")
        XCTAssertEqual(n.body, "Ciao")
    }

    func testProcessArguments() throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/sh")
        p.arguments = ["-c", "sleep 5; :", "x"] + KeepAwake.options
        try p.run()
        defer { p.terminate() }
        usleep(300_000)
        XCTAssertEqual(KeepAwake.arguments(of: p.processIdentifier).last, KeepAwake.options.last)
        XCTAssertTrue(KeepAwake.hasOptions(p.processIdentifier))
        XCTAssertFalse(KeepAwake.hasOptions(getpid()))
    }

    func testReplyActionLabels() {
        XCTAssertTrue(ReplyWatcher.isDone("Riprova Riprova"))
        XCTAssertTrue(ReplyWatcher.isDone("Read aloud"))
        XCTAssertFalse(ReplyWatcher.isDone("Copia messaggio"))
        XCTAssertFalse(ReplyWatcher.isDone("Invia messaggio"))
        XCTAssertTrue(ReplyWatcher.isComposer("Invia messaggio Invia messaggio"))
        XCTAssertFalse(ReplyWatcher.isComposer("Interrompi"))
        XCTAssertFalse(ReplyWatcher.isDone("Copia Copia"))
        XCTAssertTrue(ReplyWatcher.isDone("Copia Copia", app: KeepAwake.chatGPT))
        XCTAssertFalse(ReplyWatcher.isDone("Copia messaggio Copia messaggio", app: KeepAwake.chatGPT))
    }
}

final class TimerTests: XCTestCase {
    /// The heartbeat must keep going while a menu or a dialog is open.
    func testCommonTimerFiresInMenusAndDialogs() {
        _ = NSApplication.shared // like the app: AppKit makes menus and dialogs "common" modes
        var n = 0
        let t = Timer.common(every: 0.02) { _ in n += 1 }
        for mode in [RunLoop.Mode.eventTracking, .modalPanel] {
            n = 0
            let end = Date().addingTimeInterval(0.3)
            while Date() < end { RunLoop.main.run(mode: mode, before: end) }
            XCTAssertGreaterThan(n, 3, "\(mode)")
        }
        t.invalidate()
    }
}

/// The IMAP client against a small scripted server.
final class IMAPTests: XCTestCase {
    private var listener: NWListener!
    private var client: NWConnection?
    private let q = DispatchQueue(label: "server")

    private func serve(_ handle: @escaping (_ line: String, _ send: @escaping (String) -> Void) -> Void) throws -> UInt16 {
        listener = try NWListener(using: .tcp, on: .any)
        let ready = expectation(description: "listening")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.newConnectionHandler = { [weak self] c in
            self?.client = c
            c.start(queue: self!.q)
            let send: (String) -> Void = { c.send(content: Data(($0 + "\r\n").utf8), completion: .idempotent) }
            send("* OK hello")
            var buf = ""
            func next() {
                c.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, done, error in
                    if let data { buf += String(decoding: data, as: UTF8.self) }
                    while let r = buf.range(of: "\r\n") {
                        let line = String(buf[..<r.lowerBound])
                        buf.removeSubrange(..<r.upperBound)
                        handle(line, send)
                    }
                    if !done && error == nil { next() }
                }
            }
            next()
        }
        listener.start(queue: q)
        wait(for: [ready], timeout: 5)
        return listener.port!.rawValue
    }

    override func tearDown() { client?.cancel(); listener?.cancel() }

    func testIdleReportsNewMailAndTimesOutCleanly() throws {
        var idleTag = "", idles = 0
        let port = try serve { line, send in
            let tag = String(line.prefix(while: { $0 != " " }))
            if line.hasSuffix(" IDLE") {
                idleTag = tag; idles += 1
                send("+ idling")
                if idles == 2 { self.q.asyncAfter(deadline: .now() + 0.2) { send("* 5 EXISTS") } }
            } else if line == "DONE" {
                send("\(idleTag) OK done")
            } else if line.contains("SEARCH") {
                send("* SEARCH 7 8"); send("\(tag) OK")
            }
        }
        let c = try IMAPConnection(host: "127.0.0.1", port: port, tls: false)
        defer { c.close() }
        XCTAssertFalse(try c.idle(0.4)) // nothing happened: times out
        XCTAssertEqual(MailWatcher.parseSearch(try c.command("UID SEARCH UNSEEN")), [7, 8]) // still in step
        let start = Date()
        XCTAssertTrue(try c.idle(10))
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
        XCTAssertEqual(MailWatcher.parseSearch(try c.command("UID SEARCH UNSEEN")), [7, 8])
    }

    func testRefusedLogin() throws {
        let port = try serve { line, send in
            send(line.prefix(while: { $0 != " " }) + " NO [AUTHENTICATIONFAILED] Invalid credentials (Failure)")
        }
        let c = try IMAPConnection(host: "127.0.0.1", port: port, tls: false)
        defer { c.close() }
        XCTAssertThrowsError(try c.command("LOGIN a b")) { XCTAssertTrue(($0 as? MailError)?.isLogin ?? false) }
    }

    func testCloseUnblocksIdle() throws {
        let port = try serve { line, send in if line.hasSuffix(" IDLE") { send("+ idling") } }
        let c = try IMAPConnection(host: "127.0.0.1", port: port, tls: false)
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.3) { c.close() }
        let start = Date()
        XCTAssertThrowsError(try c.idle(20))
        XCTAssertLessThan(Date().timeIntervalSince(start), 3)
    }
}
