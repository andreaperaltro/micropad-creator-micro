import Foundation

/// Loads and saves the JSON configuration without ever losing it: a file that can't be read is
/// set aside (never overwritten) and the newest good backup is used instead.
struct SafeStore {
    let folder: URL
    var backupFolder: URL { folder.appendingPathComponent("Backups", isDirectory: true) }
    static let backupsKept = 15

    enum Outcome: Equatable { case loaded, missing, restored, unreadable }

    func url(_ name: String) -> URL { folder.appendingPathComponent(name + ".json") }

    func load<T: Decodable>(_ type: T.Type, _ name: String, valid: (T) -> Bool = { _ in true }) -> (T?, Outcome) {
        let file = url(name)
        guard FileManager.default.fileExists(atPath: file.path) else { return (nil, .missing) }
        if let value = decode(type, file), valid(value) { return (value, .loaded) }

        // Keep the bad file for inspection. The save that follows replaces only the original name.
        let aside = folder.appendingPathComponent("\(name).unreadable-\(Self.stamp()).json")
        try? FileManager.default.copyItem(at: file, to: aside)
        for old in backups(name).reversed() {
            if let value = decode(type, old), valid(value) { return (value, .restored) }
        }
        return (nil, .unreadable)
    }

    func save<T: Encodable>(_ value: T, _ name: String) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try enc.encode(value).write(to: url(name), options: .atomic)
    }

    /// Copies the current file to Backups/, unless it's identical to the newest copy there.
    func backup(_ name: String) {
        guard let data = try? Data(contentsOf: url(name)) else { return }
        let existing = backups(name)
        if let last = existing.last, let old = try? Data(contentsOf: last), old == data { return }
        try? FileManager.default.createDirectory(at: backupFolder, withIntermediateDirectories: true)
        try? data.write(to: backupFolder.appendingPathComponent("\(name)-\(Self.stamp()).json"), options: .atomic)
        for extra in backups(name).dropLast(Self.backupsKept) { try? FileManager.default.removeItem(at: extra) }
    }

    /// Oldest first (the names sort by date).
    func backups(_ name: String) -> [URL] {
        let all = (try? FileManager.default.contentsOfDirectory(at: backupFolder, includingPropertiesForKeys: nil)) ?? []
        return all.filter { $0.lastPathComponent.hasPrefix(name + "-") && $0.pathExtension == "json" }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    private func decode<T: Decodable>(_ type: T.Type, _ file: URL) -> T? {
        guard let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(type, from: data)
    }

    private static func stamp() -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss-SSS"
        return f.string(from: Date())
    }
}
