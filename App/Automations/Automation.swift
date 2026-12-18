import Foundation

/// Something Lumen sets up in Apple Home so it happens by itself, run by the home hub (Apple TV or
/// HomePod) even when the phone is away, asleep or switched off.
struct Automation: Codable, Identifiable, Hashable {
    enum Kind: String, Codable, CaseIterable, Identifiable {
        /// Lights rise gently from one brightness to another over a set time.
        case wakeUp
        /// Lights come on at a set time, and can switch off again after a while.
        case timedOn
        /// Whenever the lights are switched on, they switch off again after a while.
        case autoOff
        /// Lights come on when you get home.
        case arrive
        /// Lights go off when everyone has left.
        case leave
        /// Lights go off at a set time.
        case timedOff

        var id: Self { self }

        var title: String {
            switch self {
            case .wakeUp: "Wake-up light"
            case .timedOn: "Lights on at a set time"
            case .timedOff: "Lights off at a set time"
            case .autoOff: "Switch off automatically"
            case .arrive: "When I get home"
            case .leave: "When everyone leaves"
            }
        }

        var detail: String {
            switch self {
            case .wakeUp: "Brightens slowly over a set time."
            case .timedOn: "On at a set time, with an optional switch-off."
            case .timedOff: "Off at a set time."
            case .autoOff: "Off a set time after being switched on."
            case .arrive: "On when you get home."
            case .leave: "Off when the last person leaves."
            }
        }

        var symbol: String {
            switch self {
            case .wakeUp: "sunrise.fill"
            case .timedOn: "clock.fill"
            case .timedOff: "moon.zzz.fill"
            case .autoOff: "timer"
            case .arrive: "figure.walk.arrival"
            case .leave: "figure.walk.departure"
            }
        }

        var usesTime: Bool { self == .wakeUp || self == .timedOn || self == .timedOff }
        var setsLook: Bool { self == .timedOn || self == .arrive }
    }

    var id = UUID()
    /// Keeps a switch from turning an old copy back on if Apple Home refused to remove it.
    var installationID: UUID?
    struct Generation: Codable, Hashable {
        let installationID: UUID?
        var triggers: [UUID] = []
        var sets: [UUID] = []
    }
    var generation: Generation?
    /// The Apple Home home its steps were made in (unset for ones saved before this was kept).
    var homeID: UUID?
    var kind: Kind
    var enabled = true
    /// Apple Home's own ids for the chosen lights.
    var lightIDs: [String] = []
    /// Days it runs, 1 = Sunday ... 7 = Saturday. Empty means every day.
    var days: Set<Int> = []
    var hour = 7
    var minute = 0
    /// Wake-up: how long the sunrise takes. Timed on and auto-off: how long until lights go off (0 = never).
    var minutes = 30
    var startBrightness = 10
    var endBrightness = 60
    /// Warmth in kelvin, or nil to leave it as it is.
    var kelvin: Int? = 2700
    /// Arriving home: only when it's dark outside.
    var onlyAfterDark = true

    private enum CodingKeys: String, CodingKey {
        case id, installationID, generation, homeID, kind, enabled, lightIDs, days, hour, minute, minutes, startBrightness, endBrightness, kelvin, onlyAfterDark
    }

    /// Reads saved automations, filling in defaults for anything missing so a future change can't lose them.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        kind = try c.decode(Kind.self, forKey: .kind)
        id = try c.decode(UUID.self, forKey: .id)
        generation = try c.decodeIfPresent(Generation.self, forKey: .generation)
        installationID = try c.decodeIfPresent(UUID.self, forKey: .installationID)
        homeID = try c.decodeIfPresent(UUID.self, forKey: .homeID)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        lightIDs = try c.decodeIfPresent([String].self, forKey: .lightIDs) ?? []
        days = try c.decodeIfPresent(Set<Int>.self, forKey: .days) ?? []
        hour = try c.decodeIfPresent(Int.self, forKey: .hour) ?? 7
        minute = try c.decodeIfPresent(Int.self, forKey: .minute) ?? 0
        minutes = try c.decodeIfPresent(Int.self, forKey: .minutes) ?? 30
        startBrightness = try c.decodeIfPresent(Int.self, forKey: .startBrightness) ?? 10
        endBrightness = try c.decodeIfPresent(Int.self, forKey: .endBrightness) ?? 60
        kelvin = try c.decodeIfPresent(Int.self, forKey: .kelvin)
        onlyAfterDark = try c.decodeIfPresent(Bool.self, forKey: .onlyAfterDark) ?? true
    }

    init(kind: Kind) {
        self.kind = kind
        switch kind {
        case .wakeUp:
            hour = 8; minute = 0; minutes = 30; startBrightness = 10; endBrightness = 50; kelvin = 2700
            days = [2, 3, 4, 5, 6]
        case .timedOn:
            hour = 7; minute = 30; minutes = 20; endBrightness = 60; kelvin = 3000
        case .timedOff:
            hour = 23; minute = 30; kelvin = nil
        case .autoOff:
            minutes = 15; kelvin = nil
        case .arrive:
            endBrightness = 70; kelvin = 2700
        case .leave:
            kelvin = nil
        }
    }

    var time: String {
        var components = DateComponents()
        components.hour = hour
        components.minute = minute
        let date = Calendar.current.date(from: components) ?? .now
        return date.formatted(date: .omitted, time: .shortened)
    }

    var dayText: String {
        if days.isEmpty || days.count == 7 { return "Every day" }
        if days == [2, 3, 4, 5, 6] { return "Weekdays" }
        if days == [1, 7] { return "Weekends" }
        let symbols = Calendar.current.shortWeekdaySymbols
        // Monday first, as in the UK.
        return [2, 3, 4, 5, 6, 7, 1].filter(days.contains).map { symbols[$0 - 1] }.joined(separator: ", ")
    }

    /// One plain line describing it, e.g. "7:00 · Weekdays · 1% to 70% over 30 min".
    var summary: String {
        switch kind {
        case .wakeUp:
            return "\(time) · \(dayText) · \(startBrightness)% to \(endBrightness)% over \(minutes) min"
        case .timedOn:
            let off = minutes > 0 ? " · off after \(minutes) min" : ""
            return "\(time) · \(dayText) · \(endBrightness)%\(off)"
        case .timedOff:
            return "\(time) · \(dayText)"
        case .autoOff:
            return "Off \(minutes) min after being switched on"
        case .arrive:
            return onlyAfterDark ? "Only when it's dark · \(endBrightness)%" : "Any time · \(endBrightness)%"
        case .leave:
            return "When the last person leaves"
        }
    }
}

/// Lumen's own record of the automations it has set up, so they can be shown and edited.
enum AutomationStore {
    private static let service = "lumen.automations"
    private static let account = "list"
    nonisolated(unsafe) static var demo: [Automation]?

    /// Set when the list couldn't be read (keychain locked or busy): nothing is saved until a read works,
    /// so an empty stand-in can never be saved over the real automations.
    private static let holdLock = NSLock()
    nonisolated(unsafe) private static var holding = false
    /// Whether the list couldn't be read last time (so what's in memory isn't the real list).
    static var isHolding: Bool { holdSaves }

    private static var holdSaves: Bool {
        get { holdLock.lock(); defer { holdLock.unlock() }; return holding }
        set { holdLock.lock(); holding = newValue; holdLock.unlock() }
    }

    static func load() -> [Automation] {
        if let demo { return demo }
        holdSaves = true
        let data: Data
        switch SharedVault.readChecked(service: service, account: account) {
        case .found(let found): data = found
        case .missing:
            guard let backup else { return [] }
            do { data = try Data(contentsOf: backup) }
            catch CocoaError.fileReadNoSuchFile { holdSaves = false; return [] }
            catch { return [] }
        case .unavailable: return []
        }
        guard let items = try? JSONDecoder().decode([Lenient].self, from: data) else { return [] }
        let list = items.compactMap(\.value)
        holdSaves = list.count != items.count || Set(list.map(\.id)).count != list.count
        return list
    }

    static func save(_ list: [Automation]) -> Bool {
        if demo != nil { demo = list; return true }
        guard !holdSaves, let data = try? JSONEncoder().encode(list) else { return false }
        if SharedVault.write(data, service: service, account: account) {
            if let backup { try? FileManager.default.removeItem(at: backup) }
            return true
        }
        // A file can't replace a list that's still in the keychain. The next read would find the old list.
        guard case .missing = SharedVault.readChecked(service: service, account: account), let backup else { return false }
        do {
            try FileManager.default.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: backup, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch { return false }
    }

    /// Keep unfinished changes separate so a failed clean-up can't be lost when another automation is edited.
    struct Replacement: Codable, Hashable {
        let homeID: UUID
        let id: UUID
        let oldID: UUID?
        let newID: UUID?
        // A repair can itself be interrupted. Keep track of earlier unfinished copies too.
        // Only a known legacy installation owns steps without an installation ID.
        var installations: Set<UUID?>?

        var generations: [Automation.Generation]?

        var knownIDs: Set<UUID?> {
            // Earlier journals had just oldID and newID. A nil oldID could mean creation.
            if let installations { return installations }
            var ids = Set<UUID?>()
            if let oldID { ids.insert(oldID) }
            if let newID { ids.insert(newID) }
            return ids
        }

        func matches(_ saved: Automation?) -> Bool {
            guard let saved else { return true }
            if saved.installationID == nil, let installations { return installations.contains(nil) && oldID == nil }
            return saved.installationID == oldID || (newID != nil && saved.installationID == newID)
        }
    }

    private static let journalKey = "lumen.automationReplacements"

    /// Only consult the old defaults journal before the first successful Keychain commit.
    /// Keep an encoded empty array afterwards so stale defaults cannot come back.
    static var replacements: [Replacement]? {
        let data: Data
        switch SharedVault.readChecked(service: service, account: journalKey) {
        case .unavailable: return nil
        case .found(let found): data = found
        case .missing:
            guard let legacy = UserDefaults.standard.object(forKey: journalKey) else { return [] }
            guard let legacy = legacy as? Data else { return nil }
            data = legacy
        }
        guard let entries = try? JSONDecoder().decode([Replacement].self, from: data),
              entries.allSatisfy({ entry in
                  entries.filter { $0.homeID == entry.homeID && $0.id == entry.id }.count == 1
              }) else { return nil }
        return entries
    }

    private static func commit(_ entries: [Replacement]) -> Bool {
        guard !isHolding, let data = try? JSONEncoder().encode(entries) else { return false }
        return SharedVault.write(data, service: service, account: journalKey)
    }

    static func record(_ change: Replacement) -> Bool {
        guard var entries = replacements else { return false }
        entries.removeAll { $0.id == change.id && $0.homeID == change.homeID }
        entries.append(change)
        return commit(entries)
    }

    static func finish(_ id: UUID, in homeID: UUID) -> Bool {
        guard let entries = replacements else { return false }
        return commit(entries.filter { $0.id != id || $0.homeID != homeID })
    }

    private struct Lenient: Decodable {
        let value: Automation?
        init(from decoder: Decoder) throws { value = try? Automation(from: decoder) }
    }

    private static var backup: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("automations.json")
    }
}
