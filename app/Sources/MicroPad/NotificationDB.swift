import Foundation
import SQLite3

/// Reads the notifications macOS delivers to any app, straight from Notification Center's own
/// database (read-only). Unlike looking at banners on screen, this also works with Do Not Disturb
/// or a Focus on, and on macOS 27 where banners can't be read. Needs Full Disk Access.
final class NotificationDB {
    struct Note {
        let bundle: String
        let title: String
        let body: String
    }

    var onNote: ((Note) -> Void)?
    /// false when macOS doesn't let MicroPad read the database (Full Disk Access is off).
    private(set) var readable = false
    var onReadableChange: (() -> Void)?

    static var path: String {
        NSHomeDirectory() + "/Library/Group Containers/group.com.apple.usernoted/db2/db"
    }

    private let queue = DispatchQueue(label: "micropad.notifdb", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var lastProblem: String?

    func start() {
        let t = DispatchSource.makeTimerSource(queue: queue)
        t.schedule(deadline: .now() + 1, repeating: 1.5)
        t.setEventHandler { [weak self] in self?.check() }
        t.resume()
        timer = t
    }

    private func openDB() -> OpaquePointer? {
        var db: OpaquePointer?
        let uri = "file:" + Self.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)! + "?mode=ro"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
              sqlite3_exec(db, "select 1 from record limit 1", nil, nil, nil) == SQLITE_OK else {
            let msg = db.map { String(cString: sqlite3_errmsg($0)) } ?? "can't open"
            if msg != lastProblem { Log.write("NOTIFDB can't read the notification database: \(msg)") }
            lastProblem = msg
            if db != nil { sqlite3_close(db) }
            return nil
        }
        if !readable { Log.write("NOTIFDB reading notifications") }
        return db
    }

    private struct Key: Hashable { let id: Int64; let bundle: String; let data: Data }
    private var seen: Set<Key>?
    private var loggedTables = false
    private var lastCount = Date.distantPast

    /// Size and date of the files: when they haven't changed there is nothing new to read.
    private var lastStamp = ""
    private var lastRead = Date.distantPast

    private func stamp() -> String {
        ["", "-wal"].map { suffix in
            var s = stat()
            guard stat(Self.path + suffix, &s) == 0 else { return "-" }
            return "\(s.st_size).\(s.st_mtimespec.tv_sec).\(s.st_mtimespec.tv_nsec)"
        }.joined(separator: "|")
    }

    private func check() {
        // Read anyway every 15 s, in case a change doesn't show in the dates.
        let now = stamp()
        if readable, now == lastStamp, Date().timeIntervalSince(lastRead) < 15 { return }
        lastStamp = now
        lastRead = Date()
        let db = openDB()
        if (db != nil) != readable {
            readable = db != nil
            DispatchQueue.main.async { self.onReadableChange?() }
        }
        guard let db else { return }
        defer { sqlite3_close(db) }
        logShape(db)

        // The newest records, compared with those already seen. macOS removes notifications and
        // reuses their numbers, so "number higher than the last one" misses some.
        let sql = """
            select r.rec_id, a.identifier, r.data from record r join app a on a.app_id = r.app_id
            order by r.rec_id desc limit 60
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            let msg = String(cString: sqlite3_errmsg(db))
            if msg != lastProblem { Log.write("NOTIFDB query failed: \(msg)") }
            lastProblem = msg
            return
        }
        defer { sqlite3_finalize(stmt) }
        var current: Set<Key> = []
        var notes: [Note] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let bundle = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let data = sqlite3_column_blob(stmt, 2).map { Data(bytes: $0, count: Int(sqlite3_column_bytes(stmt, 2))) } ?? Data()
            let key = Key(id: sqlite3_column_int64(stmt, 0), bundle: bundle, data: data)
            current.insert(key)
            if let seen, !seen.contains(key) { notes.append(Self.note(bundle: bundle, data: data)) }
        }
        // Older records come back into the first 60 when newer ones are removed: remember them for a while.
        let all = (seen ?? []).union(current)
        seen = all.count > 600 ? current : all
        guard !notes.isEmpty else { return }
        notes.reverse() // oldest first
        for n in notes { Log.write("NOTIFDB from \(n.bundle)") }
        DispatchQueue.main.async { notes.forEach { self.onNote?($0) } }
    }

    static func note(bundle: String, data: Data) -> Note {
        var title = "", body = ""
        if let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
           let req = plist["req"] as? [String: Any] {
            title = [req["titl"], req["subt"]].compactMap { $0 as? String }.filter { !$0.isEmpty }.joined(separator: " — ")
            body = req["body"] as? String ?? ""
        }
        return Note(bundle: bundle, title: title, body: body)
    }

    /// Diagnostics: the tables (once) and how many records there are (every 10 minutes).
    private func logShape(_ db: OpaquePointer) {
        if !loggedTables {
            loggedTables = true
            var stmt: OpaquePointer?
            if sqlite3_prepare_v2(db, "select sql from sqlite_master where type = 'table'", -1, &stmt, nil) == SQLITE_OK {
                while sqlite3_step(stmt) == SQLITE_ROW {
                    let sql = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
                    Log.write("NOTIFDB table: \(sql.replacingOccurrences(of: "\n", with: " ").prefix(300))")
                }
            }
            sqlite3_finalize(stmt)
        }
        if Date().timeIntervalSince(lastCount) > 600 {
            lastCount = Date()
            Log.write("NOTIFDB \(scalar(db, "select count(*) from record")) records")
        }
    }

    private func scalar(_ db: OpaquePointer, _ sql: String) -> Int64 {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int64(stmt, 0) : 0
    }
}
