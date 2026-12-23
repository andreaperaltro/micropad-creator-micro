import Combine
import Foundation

/// Profiles saved in ~/Library/Application Support/MicroPad/profiles.json
final class ProfileStore: ObservableObject {
    @Published var profiles: [Profile]
    @Published var alerts: [AlertRule]
    @Published var globals: GlobalSlots
    private var saver: AnyCancellable?
    private var globalSaver: AnyCancellable?
    private var alertSaver: AnyCancellable?

    static var fileURL: URL { files.url("profiles") }

    private static let files: SafeStore = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MicroPad", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return SafeStore(folder: dir)
    }()
    private static let names = ["profiles", "globals", "alerts"]

    /// Set when a file couldn't be read at launch, to tell the user.
    private(set) var problem: String?

    init() {
        let files = Self.files
        var problems: [String] = []
        func load<T: Decodable>(_ type: T.Type, _ name: String, valid: (T) -> Bool = { _ in true }) -> T? {
            let (value, outcome) = files.load(type, name, valid: valid)
            switch outcome {
            case .loaded, .missing: break
            case .restored: problems.append("\(name).json was damaged: the latest backup is in use.")
            case .unreadable: problems.append("\(name).json was damaged and there is no backup: default settings are in use.")
            }
            if outcome != .loaded { Log.write("CONFIG \(name): \(outcome)") }
            return value
        }
        globals = load(GlobalSlots.self, "globals") ?? GlobalSlots()
        alerts = load([AlertRule].self, "alerts") ?? AlertRule.defaults
        profiles = load([Profile].self, "profiles", valid: { !$0.isEmpty }) ?? DefaultProfiles.all()
        if !problems.isEmpty {
            problem = problems.joined(separator: "\n") + "\n\nThe damaged file was kept next to it, in the MicroPad settings folder."
        }
        if !profiles.contains(where: { $0.isBase }) {
            profiles.insert(DefaultProfiles.all()[0], at: 0)
        }
        saver = $profiles
            .dropFirst()
            .debounce(for: .milliseconds(400), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.save() }
        globalSaver = $globals
            .dropFirst()
            .debounce(for: .milliseconds(400), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.save() }
        alertSaver = $alerts
            .dropFirst()
            .debounce(for: .milliseconds(400), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.save() }
        save()
        backup()
    }

    /// Dated copies in Backups/, made at launch and before a reset.
    func backup() { Self.names.forEach(Self.files.backup) }

    func save() {
        do {
            try Self.files.save(profiles, "profiles")
            try Self.files.save(globals, "globals")
            try Self.files.save(alerts, "alerts")
        } catch {
            Log.write("CONFIG can't save: \(error.localizedDescription)")
        }
    }

    var base: Profile { profiles.first(where: { $0.isBase }) ?? profiles[0] }
    var baseIndex: Int { profiles.firstIndex(where: { $0.isBase }) ?? 0 }

    /// The profile as the pad uses it: "All apps" keys and encoders come from the base profile.
    func effective(_ p: Profile) -> Profile {
        guard !p.isBase else { return p }
        var e = p
        let b = base
        for k in globals.keys where k >= 0 && k < e.keys.count { e.keys[k] = b.keys[k] }
        for x in globals.encoders where x >= 0 && x < e.encoders.count { e.encoders[x] = b.encoders[x] }
        return e
    }

    /// Make a key global, keeping the command it has in `profile`.
    func makeGlobal(key i: Int, from profile: Profile) {
        profiles[baseIndex].keys[i] = profile.keys[i]
        globals.keys.insert(i)
    }

    /// Make an encoder's rotation global, keeping the commands it has in `profile`.
    func makeGlobal(encoder e: Int, from profile: Profile) {
        profiles[baseIndex].encoders[e] = profile.encoders[e]
        globals.encoders.insert(e)
    }

    func profile(for bundleID: String?) -> Profile {
        guard let id = bundleID else { return base }
        return profiles.first(where: { $0.bundleIDs.contains(id) }) ?? base
    }

    func profile(id: UUID?) -> Profile? {
        profiles.first(where: { $0.id == id })
    }

    func resetToDefaults() {
        save()
        backup()
        profiles = DefaultProfiles.all()
    }
}
