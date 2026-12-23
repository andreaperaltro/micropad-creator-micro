import Foundation
import Network

enum MailError: Error, CustomStringConvertible {
    case timeout, closed, server(String)
    var description: String {
        switch self {
        case .timeout: return "no answer from Gmail (network?)"
        case .closed: return "connection closed"
        case .server(let s): return isLogin ? "wrong address or app password" : s
        }
    }
    /// The server refused the address or password: trying again won't help.
    var isLogin: Bool {
        guard case .server(let s) = self else { return false }
        return s.contains("AUTHENTICATIONFAILED") || s.lowercased().contains("invalid credentials")
    }
}

/// A tiny blocking IMAP client. Commands run on one background thread; `close` works from any thread.
final class IMAPConnection {
    private let conn: NWConnection
    private let io = DispatchQueue(label: "micropad.imap")
    private let cond = NSCondition()
    private var buffer = Data()
    private var ready = false
    private var failure: Error?
    private var tag = 0

    init(host: String, port: UInt16 = 993, tls: Bool = true) throws {
        conn = NWConnection(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: port)!, using: tls ? .tls : .tcp)
        conn.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready: self.update { self.ready = true }
            case .failed(let e), .waiting(let e): self.update { self.failure = self.failure ?? e }
            case .cancelled: self.update { self.failure = self.failure ?? MailError.closed }
            default: break
            }
        }
        conn.start(queue: io)
        do {
            try wait(15) { self.ready }
            pump()
            _ = try readLine(15) // greeting
        } catch {
            conn.cancel()
            throw error
        }
    }

    func command(_ text: String) throws -> [String] {
        tag += 1
        let t = "A\(tag)"
        send(t + " " + text + "\r\n")
        return try finish(t)
    }

    /// Waits until the server reports a change in the mailbox, or `seconds` go by.
    /// Returns true if something changed.
    @discardableResult
    func idle(_ seconds: TimeInterval) throws -> Bool {
        tag += 1
        let t = "A\(tag)"
        send(t + " IDLE\r\n")
        while true {
            let line = try readLine(20)
            if line.hasPrefix("+") { break }
            if line.hasPrefix(t + " ") { throw MailError.server(line) } // IDLE refused
        }
        var changed = false
        let end = Date().addingTimeInterval(seconds)
        while !changed, end.timeIntervalSinceNow > 0 {
            do {
                let line = try readLine(end.timeIntervalSinceNow)
                changed = line.hasSuffix(" EXISTS") || line.hasSuffix(" EXPUNGE") || line.contains(" FETCH ")
            } catch MailError.timeout { break }
        }
        send("DONE\r\n")
        _ = try finish(t)
        return changed
    }

    func close() {
        update { self.failure = self.failure ?? MailError.closed } // wakes up a blocked read
        conn.cancel()
    }

    // MARK: Plumbing

    private func finish(_ t: String) throws -> [String] {
        var lines: [String] = []
        while true {
            let line = try readLine(20)
            if line.hasPrefix(t + " ") {
                let status = String(line.dropFirst(t.count + 1))
                if status.hasPrefix("OK") { return lines }
                throw MailError.server(status)
            }
            lines.append(line)
        }
    }

    private func send(_ s: String) {
        conn.send(content: Data(s.utf8), completion: .contentProcessed { [weak self] e in
            if let e { self?.update { self?.failure = self?.failure ?? e } }
        })
    }

    /// Keeps receiving into the buffer; readLine takes complete lines out of it.
    private func pump() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, ended, error in
            guard let self else { return }
            self.update {
                if let data { self.buffer.append(data) }
                if let error { self.failure = self.failure ?? error } else if ended { self.failure = self.failure ?? MailError.closed }
            }
            if error == nil && !ended { self.pump() }
        }
    }

    private func update(_ change: () -> Void) {
        cond.lock(); change(); cond.broadcast(); cond.unlock()
    }

    /// Waits for `condition` (checked while holding the lock).
    private func wait(_ seconds: TimeInterval, for condition: () -> Bool) throws {
        let end = Date().addingTimeInterval(seconds)
        cond.lock()
        defer { cond.unlock() }
        while !condition() {
            if let failure { throw failure }
            if !cond.wait(until: end) && !condition() { throw failure ?? MailError.timeout }
        }
    }

    private static let crlf = Data("\r\n".utf8)

    private func readLine(_ seconds: TimeInterval) throws -> String {
        var line = ""
        try wait(seconds) {
            guard let r = self.buffer.range(of: Self.crlf) else { return false }
            line = String(decoding: self.buffer[self.buffer.startIndex..<r.lowerBound], as: UTF8.self)
            self.buffer.removeSubrange(self.buffer.startIndex..<r.upperBound)
            return true
        }
        return line
    }
}
