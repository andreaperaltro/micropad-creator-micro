import Foundation
import Security

/// Gmail over IMAP: unread mail in the inbox (Primary only by default). One connection stays open:
/// Gmail announces new mail right away (IDLE), and every 30 seconds the unread list is checked again.
/// Works with Chrome closed, and an alert clears itself when the mail is read on any device.
/// Needs a Google "app password"; it is kept in the macOS Keychain, never in a file.
final class MailWatcher {
    struct Mail: Equatable {
        let uid: Int
        let from: String
        let subject: String
    }

    /// Unread mail matching the filter, newest last. Called on the main thread.
    var onUpdate: (([Mail]) -> Void)?

    static let interval: TimeInterval = 30
    private let lock = NSLock()
    private var session = 0                   // changes on start/stop: an older loop then ends
    private var connection: IMAPConnection?
    private var retryNow = DispatchSemaphore(value: 0)
    private var headers: [Int: Mail] = [:]    // used by the loop only
    private var password: String?             // read from the Keychain once per launch

    var account: String? {
        get { UserDefaults.standard.string(forKey: "mailAccount") }
        set { UserDefaults.standard.set(newValue, forKey: "mailAccount") }
    }
    /// Gmail search used for the inbox ("category:primary" or "" for everything).
    var filter: String {
        get { UserDefaults.standard.string(forKey: "mailFilter") ?? "category:primary" }
        set { UserDefaults.standard.set(newValue, forKey: "mailFilter") }
    }
    /// Doesn't touch the Keychain: it's asked on every app switch, and the Keychain can show a prompt.
    var isConfigured: Bool {
        account != nil && (UserDefaults.standard.object(forKey: "mailEnabled") as? Bool ?? true)
    }

    func enable(account: String, password: String) {
        Keychain.save(password, account: account)
        self.account = account
        lock.lock(); self.password = password; lock.unlock()
        UserDefaults.standard.set(true, forKey: "mailEnabled")
        start()
    }

    func disable() {
        stop()
        if let a = account { Keychain.delete(a) }
        lock.lock(); password = nil; lock.unlock()
        UserDefaults.standard.set(false, forKey: "mailEnabled")
    }

    func start() {
        stop()
        guard isConfigured, let user = account else { return }
        lock.lock()
        let mine = session
        let wake = DispatchSemaphore(value: 0)
        retryNow = wake
        lock.unlock()
        let filter = self.filter
        Log.write("MAIL watching \(filter.isEmpty ? "inbox" : filter)")
        let t = Thread { [weak self] in self?.run(mine, user: user, filter: filter, wake: wake) }
        t.name = "micropad.mail"
        t.qualityOfService = .utility
        t.start()
    }

    func stop() {
        lock.lock()
        session += 1
        let c = connection
        connection = nil
        let wake = retryNow
        lock.unlock()
        c?.close()
        wake.signal()
    }

    /// After the Mac wakes up the old connection is usually dead: open a new one right away.
    func reconnect() {
        lock.lock()
        let c = connection
        let wake = retryNow
        lock.unlock()
        if let c { c.close() } else { wake.signal() }
    }

    private func isCurrent(_ s: Int) -> Bool { lock.lock(); defer { lock.unlock() }; return session == s }

    private func run(_ mine: Int, user: String, filter: String, wake: DispatchSemaphore) {
        lock.lock(); var pass = password; lock.unlock()
        if pass == nil { pass = Keychain.read(user) }
        guard let pass else {
            Log.write("MAIL no password in the Keychain (or access denied): set up Gmail alerts again")
            return
        }
        lock.lock(); if session == mine { password = pass }; lock.unlock()

        headers = [:]
        var lastError: String?
        var failures = 0
        while isCurrent(mine) {
            do {
                let c = try IMAPConnection(host: "imap.gmail.com")
                defer { c.close() }
                lock.lock()
                let stillMine = session == mine
                if stillMine { connection = c }
                lock.unlock()
                guard stillMine else { return }
                _ = try c.command("LOGIN \(Self.quote(user)) \(Self.quote(pass))")
                if lastError != nil { Log.write("MAIL connected again") }
                lastError = nil
                failures = 0
                while isCurrent(mine) {
                    let mails = try unread(c, filter: filter)
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.isCurrent(mine) else { return }
                        self.onUpdate?(mails)
                    }
                    try c.idle(Self.interval)
                }
            } catch {
                guard isCurrent(mine) else { return }
                let text = "\(error)"
                if text != lastError { Log.write("MAIL error: \(text)") }
                lastError = text
                lock.lock(); connection = nil; lock.unlock()
                failures += 1
                // 5 s, 10 s, 20 s… up to 5 minutes; a refused login only every 30 minutes,
                // so Google doesn't lock the account.
                let refused = (error as? MailError)?.isLogin ?? false
                let pause = refused ? 1800 : min(5 * pow(2, Double(min(failures - 1, 6))), 300)
                _ = wake.wait(timeout: .now() + pause)
            }
        }
    }

    private func unread(_ c: IMAPConnection, filter: String) throws -> [Mail] {
        _ = try c.command("EXAMINE INBOX") // read-only: never marks anything as read
        let criteria = filter.isEmpty ? "UNSEEN" : "UNSEEN X-GM-RAW \(Self.quote(filter))"
        let uids = Self.parseSearch(try c.command("UID SEARCH \(criteria)"))
        let missing = uids.suffix(20).filter { headers[$0] == nil }
        if !missing.isEmpty {
            let list = missing.map(String.init).joined(separator: ",")
            let lines = try c.command("UID FETCH \(list) (UID BODY.PEEK[HEADER.FIELDS (FROM SUBJECT)])")
            for m in Self.parseHeaders(lines) { headers[m.uid] = m }
        }
        headers = headers.filter { uids.contains($0.key) }
        return uids.map { headers[$0] ?? Mail(uid: $0, from: "", subject: "") }
    }

    /// Tries the login once; the answer is nil when it works, otherwise the reason.
    static func test(account: String, password: String, completion: @escaping (String?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            var result: String?
            do {
                let c = try IMAPConnection(host: "imap.gmail.com")
                defer { c.close() }
                _ = try c.command("LOGIN \(quote(account)) \(quote(password))")
                _ = try c.command("EXAMINE INBOX")
            } catch {
                result = "\(error)"
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    // MARK: Parsing

    static func quote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    static func parseSearch(_ lines: [String]) -> [Int] {
        lines.filter { $0.hasPrefix("* SEARCH") }
            .flatMap { $0.dropFirst(8).split(separator: " ").compactMap { Int($0) } }
            .sorted()
    }

    static func parseHeaders(_ lines: [String]) -> [Mail] {
        var result: [Mail] = []
        var uid: Int?
        var from = "", subject = ""
        var last: String?
        func flush() {
            if let u = uid { result.append(Mail(uid: u, from: cleanFrom(decode(from)), subject: decode(subject))) }
        }
        for line in lines {
            if line.hasPrefix("* "), line.contains(" FETCH ") {
                flush()
                uid = nil; from = ""; subject = ""; last = nil
                if let r = line.range(of: "UID ") {
                    uid = Int(line[r.upperBound...].prefix(while: { $0.isNumber }))
                }
            } else if line.lowercased().hasPrefix("from:") {
                from = String(line.dropFirst(5)).trimmingCharacters(in: .whitespaces); last = "from"
            } else if line.lowercased().hasPrefix("subject:") {
                subject = String(line.dropFirst(8)).trimmingCharacters(in: .whitespaces); last = "subject"
            } else if line.hasPrefix(" ") || line.hasPrefix("\t") {
                // folded header line
                let more = line.trimmingCharacters(in: .whitespaces)
                if last == "from" { from += " " + more } else if last == "subject" { subject += " " + more }
            } else {
                last = nil
            }
        }
        flush()
        return result
    }

    /// "Mario Rossi <mario@x.it>" → "Mario Rossi".
    private static func cleanFrom(_ s: String) -> String {
        if let lt = s.firstIndex(of: "<") {
            let name = s[..<lt].trimmingCharacters(in: CharacterSet(charactersIn: " \""))
            if !name.isEmpty { return name }
            return String(s[s.index(after: lt)...].prefix(while: { $0 != ">" }))
        }
        return s
    }

    /// Decodes MIME encoded words (=?UTF-8?B?...?= and =?UTF-8?Q?...?=).
    static func decode(_ s: String) -> String {
        guard s.contains("=?") else { return s }
        let pattern = #"=\?([^?]+)\?([bBqQ])\?([^?]*)\?="#
        guard let re = try? NSRegularExpression(pattern: pattern) else { return s }
        let ns = s as NSString
        var out = ""
        var pos = 0
        var lastWasWord = false
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            let between = ns.substring(with: NSRange(location: pos, length: m.range.location - pos))
            if !(lastWasWord && between.trimmingCharacters(in: .whitespaces).isEmpty) { out += between }
            let charset = ns.substring(with: m.range(at: 1)).lowercased()
            let kind = ns.substring(with: m.range(at: 2)).uppercased()
            let text = ns.substring(with: m.range(at: 3))
            var data: Data?
            if kind == "B" {
                var b = text
                while b.count % 4 != 0 { b += "=" }
                data = Data(base64Encoded: b)
            } else {
                var bytes: [UInt8] = []
                var chars = Array(text.replacingOccurrences(of: "_", with: " ").utf8)[...]
                while let c = chars.popFirst() {
                    if c == UInt8(ascii: "="), chars.count >= 2,
                       let v = UInt8(String(decoding: chars.prefix(2), as: UTF8.self), radix: 16) {
                        bytes.append(v); chars = chars.dropFirst(2)
                    } else { bytes.append(c) }
                }
                data = Data(bytes)
            }
            let enc: String.Encoding = charset.contains("8859") || charset.contains("1252") ? .isoLatin1 : .utf8
            out += data.flatMap { String(data: $0, encoding: enc) } ?? text
            pos = m.range.location + m.range.length
            lastWasWord = true
        }
        out += ns.substring(from: pos)
        return out
    }
}

// MARK: - Keychain

enum Keychain {
    private static let service = "MicroPad Gmail"

    static func save(_ password: String, account: String) {
        delete(account)
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecValueData as String: Data(password.utf8),
        ]
        SecItemAdd(item as CFDictionary, nil)
    }

    static func read(_ account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let d = out as? Data else { return nil }
        return String(data: d, encoding: .utf8)
    }

    static func delete(_ account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
        SecItemDelete(query as CFDictionary)
    }
}
