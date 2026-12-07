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
            case .wakeUp: "A slow sunrise before your alarm."
            case .timedOn: "On at a time, off again after a while if you like."
            case .timedOff: "For bedtime or when you're out."
            case .autoOff: "Never leave a light on by mistake."
            case .arrive: "Lights on as you walk in."
            case .leave: "Everything off once the home is empty."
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

    static func load() -> [Automation] {
        if let demo { return demo }
        guard let data = SharedVault.read(service: service, account: account) ?? backup.flatMap({ try? Data(contentsOf: $0) }),
              let list = try? JSONDecoder().decode([Automation].self, from: data) else { return [] }
        return list
    }

    static func save(_ list: [Automation]) {
        if demo != nil { demo = list; return }
        guard let data = try? JSONEncoder().encode(list) else { return }
        if SharedVault.write(data, service: service, account: account) {
            if let backup { try? FileManager.default.removeItem(at: backup) }
        } else if let backup {
            try? FileManager.default.createDirectory(at: backup.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: backup, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        }
    }

    private static var backup: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("automations.json")
    }
}
