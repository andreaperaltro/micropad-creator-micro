import Foundation
import Network
import Security

/// Gmail over IMAP: unread mail in the inbox (Primary only by default), checked every 30 seconds.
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
    private let queue = DispatchQueue(label: "micropad.mail", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var headers: [Int: Mail] = [:]
    private var lastError: String?

    var account: String? {
        get { UserDefaults.standard.string(forKey: "mailAccount") }
        set { UserDefaults.standard.set(newValue, forKey: "mailAccount") }
    }
    /// Gmail search used for the inbox ("category:primary" or "" for everything).
    var filter: String {
        get { UserDefaults.standard.string(forKey: "mailFilter") ?? "category:primary" }
        set { UserDefaults.standard.set(newValue, forKey: "mailFilter") }
    }
    var isConfigured: Bool { account.map { Keychain.read($0) != nil } ?? false }

    func start() {
        stop()
        guard isConfigured else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 3, repeating: Self.interval)
        t.setEventHandler { [weak self] in self?.check() }
        t.resume()
        timer = t
        Log.write("MAIL watching \(filter.isEmpty ? "inbox" : filter)")
    }

    func stop() {
        timer?.cancel()
        timer = nil
        queue.async { self.headers = [:] }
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

    private func check() {
        guard let user = account, let pass = Keychain.read(user) else { return }
        do {
            let c = try IMAPConnection(host: "imap.gmail.com")
            defer { c.close() }
            _ = try c.command("LOGIN \(Self.quote(user)) \(Self.quote(pass))")
            _ = try c.command("EXAMINE INBOX") // read-only: never marks anything as read
            let criteria = filter.isEmpty ? "UNSEEN" : "UNSEEN X-GM-RAW \(Self.quote(filter))"
            let found = try c.command("UID SEARCH \(criteria)")
            let uids = found.filter { $0.hasPrefix("* SEARCH") }
                .flatMap { $0.dropFirst(8).split(separator: " ").compactMap { Int($0) } }
                .sorted()
            let missing = uids.suffix(20).filter { headers[$0] == nil }
            if !missing.isEmpty {
                let list = missing.map(String.init).joined(separator: ",")
                let lines = try c.command("UID FETCH \(list) (UID BODY.PEEK[HEADER.FIELDS (FROM SUBJECT)])")
                for m in Self.parseHeaders(lines) { headers[m.uid] = m }
            }
            headers = headers.filter { uids.contains($0.key) }
            let mails = uids.map { headers[$0] ?? Mail(uid: $0, from: "", subject: "") }
            if lastError != nil { Log.write("MAIL connected again") }
            lastError = nil
            DispatchQueue.main.async { self.onUpdate?(mails) }
        } catch {
            let text = "\(error)"
            if text != lastError { Log.write("MAIL error: \(text)") }
            lastError = text
        }
    }

    // MARK: Parsing

    static func quote(_ s: String) -> String {
        "\"" + s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }

    private static func parseHeaders(_ lines: [String]) -> [Mail] {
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

// MARK: - A tiny blocking IMAP client (used on a background queue only)

enum MailError: Error, CustomStringConvertible {
    case timeout, closed, server(String)
    var description: String {
        switch self {
        case .timeout: return "no answer from Gmail (network?)"
        case .closed: return "connection closed"
        case .server(let s): return s.contains("AUTHENTICATIONFAILED") || s.lowercased().contains("invalid credentials")
            ? "wrong address or app password" : s
        }
    }
}

private final class IMAPConnection {
    private let conn: NWConnection
    private let io = DispatchQueue(label: "micropad.imap")
    private var buffer = Data()
    private var tag = 0

    init(host: String) throws {
        conn = NWConnection(host: NWEndpoint.Host(host), port: 993, using: .tls)
        let ready = DispatchSemaphore(value: 0)
        var failure: Error?
        conn.stateUpdateHandler = { state in
            switch state {
            case .ready: ready.signal()
            case .failed(let e), .waiting(let e): failure = e; ready.signal()
            default: break
            }
        }
        conn.start(queue: io)
        if ready.wait(timeout: .now() + 15) == .timedOut { conn.cancel(); throw MailError.timeout }
        conn.stateUpdateHandler = nil
        if let failure { conn.cancel(); throw failure }
        _ = try readLine() // greeting
    }

    func command(_ text: String) throws -> [String] {
        tag += 1
        let t = "A\(tag)"
        try send(t + " " + text + "\r\n")
        var lines: [String] = []
        while true {
            let line = try readLine()
            if line.hasPrefix(t + " ") {
                let status = line.dropFirst(t.count + 1)
                if status.hasPrefix("OK") { return lines }
                throw MailError.server(String(status))
            }
            lines.append(line)
        }
    }

    func close() {
        try? send("Z LOGOUT\r\n")
        conn.cancel()
    }

    private func send(_ s: String) throws {
        let done = DispatchSemaphore(value: 0)
        var failure: Error?
        conn.send(content: Data(s.utf8), completion: .contentProcessed { e in failure = e; done.signal() })
        if done.wait(timeout: .now() + 15) == .timedOut { throw MailError.timeout }
        if let failure { throw failure }
    }

    private func readLine() throws -> String {
        let crlf = Data("\r\n".utf8)
        while true {
            if let r = buffer.range(of: crlf) {
                let line = buffer[buffer.startIndex..<r.lowerBound]
                buffer.removeSubrange(buffer.startIndex..<r.upperBound)
                return String(decoding: line, as: UTF8.self)
            }
            let got = DispatchSemaphore(value: 0)
            var chunk: Data?
            var failure: Error?
            var ended = false
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, complete, error in
                chunk = data; failure = error; ended = complete; got.signal()
            }
            if got.wait(timeout: .now() + 20) == .timedOut { throw MailError.timeout }
            if let failure { throw failure }
            if let chunk, !chunk.isEmpty { buffer.append(chunk) } else if ended { throw MailError.closed }
        }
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
