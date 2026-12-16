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

    static var path: String {
        NSHomeDirectory() + "/Library/Group Containers/group.com.apple.usernoted/db2/db"
    }

    private let queue = DispatchQueue(label: "micropad.notifdb", qos: .utility)
    private var timer: DispatchSourceTimer?
    private var lastID: Int64 = -1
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
        if lastProblem != nil || !readable { Log.write("NOTIFDB reading notifications") }
        lastProblem = nil
        return db
    }

    private func check() {
        guard let db = openDB() else { readable = false; return }
        readable = true
        defer { sqlite3_close(db) }

        if lastID < 0 { // first time: start after what's already there
            lastID = scalar(db, "select ifnull(max(rec_id), 0) from record")
            return
        }
        let sql = """
            select r.rec_id, a.identifier, r.data from record r join app a on a.app_id = r.app_id
            where r.rec_id > ? order by r.rec_id
            """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int64(stmt, 1, lastID)
        var notes: [Note] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            lastID = sqlite3_column_int64(stmt, 0)
            let bundle = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            var title = "", body = ""
            if let bytes = sqlite3_column_blob(stmt, 2) {
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(stmt, 2)))
                if let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
                   let req = plist["req"] as? [String: Any] {
                    title = [req["titl"], req["subt"]].compactMap { $0 as? String }.filter { !$0.isEmpty }.joined(separator: " — ")
                    body = req["body"] as? String ?? ""
                }
            }
            notes.append(Note(bundle: bundle, title: title, body: body))
        }
        guard !notes.isEmpty else { return }
        for n in notes { Log.write("NOTIFDB from \(n.bundle)") }
        DispatchQueue.main.async { notes.forEach { self.onNote?($0) } }
    }

    private func scalar(_ db: OpaquePointer, _ sql: String) -> Int64 {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return 0 }
        defer { sqlite3_finalize(stmt) }
        return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int64(stmt, 0) : 0
    }
}
