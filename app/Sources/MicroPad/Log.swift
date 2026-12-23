import Foundation

/// Diagnostic log: ~/Library/Logs/MicroPad/micropad.log (max ~1 MB, plus the previous one).
/// Never write names, subjects or message text here: use `private` for those.
enum Log {
    static let url: URL = {
        let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/MicroPad", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("micropad.log")
    }()
    private static let queue = DispatchQueue(label: "micropad.log")
    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
        return f
    }()

    static func write(_ message: String) {
        let line = "\(formatter.string(from: Date())) \(message)\n"
        queue.async {
            let data = Data(line.utf8)
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? Int, size > 1_000_000 {
                let old = url.deletingPathExtension().appendingPathExtension("old.log")
                try? FileManager.default.removeItem(at: old)
                try? FileManager.default.moveItem(at: url, to: old)
            }
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile()
                h.write(data)
                try? h.close()
            } else {
                try? data.write(to: url)
            }
        }
    }

    /// Off by default. When on, the log also gets titles and texts (mail subjects, notifications,
    /// chat names), which help when something isn't recognized.
    static var detailed: Bool {
        get { UserDefaults.standard.bool(forKey: "detailedLog") }
        set { UserDefaults.standard.set(newValue, forKey: "detailedLog") }
    }

    /// Text that may be personal: hidden unless the detailed log is on.
    static func `private`(_ text: String) -> String { detailed ? text : "(\(text.count) characters)" }
}
