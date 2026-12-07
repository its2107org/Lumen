import Foundation
import WidgetKit

/// Keeps the home set-up in the shared space so the app, widgets, Control Centre buttons and
/// shortcuts all see the same lights, rooms and moods.
enum HomeStore {
    private static let service = "lumen.home"
    private static let account = "setup"

    /// Demo mode keeps its pretend home in memory only.
    nonisolated(unsafe) static var demoHome: HomeSetup?

    /// A private copy too, in case the shared space isn't available (as in test builds without signing).
    private static var backupURL: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?.appendingPathComponent("home.json")
    }

    static func load() -> HomeSetup {
        if let demoHome { return demoHome }
        let data = SharedVault.read(service: service, account: account) ?? backupURL.flatMap { try? Data(contentsOf: $0) }
        guard let data, let home = try? JSONDecoder().decode(HomeSetup.self, from: data) else { return HomeSetup() }
        return home
    }

    /// Every save goes through one queue, in order, so an older save can never land on top of a newer one.
    private static let saveQueue = DispatchQueue(label: "lumen.save", qos: .utility)

    /// Saves without making the screen wait for the keychain.
    static func saveInBackground(_ home: HomeSetup, refreshWidgets: Bool = true) {
        if demoHome != nil { demoHome = home; return }
        saveQueue.async { write(home, refreshWidgets: refreshWidgets) }
    }

    /// Saves and waits until it's done (after any saves already queued).
    static func save(_ home: HomeSetup, refreshWidgets: Bool = true) {
        if demoHome != nil {
            demoHome = home
            if refreshWidgets { refreshSystemSurfaces() }
            return
        }
        saveQueue.sync { write(home, refreshWidgets: refreshWidgets) }
    }

    /// Waits for any background saves to finish.
    static func finishSaving() { saveQueue.sync {} }

    private static func write(_ home: HomeSetup, refreshWidgets: Bool) {
        if let data = try? JSONEncoder().encode(home) {
            let shared = SharedVault.write(data, service: service, account: account)
            if let url = backupURL {
                if shared {
                    try? FileManager.default.removeItem(at: url)
                } else {
                    try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                }
            }
        }
        if refreshWidgets { refreshSystemSurfaces() }
    }

    static func refreshSystemSurfaces() {
        WidgetCenter.shared.reloadAllTimelines()
        ControlCenter.shared.reloadAllControls()
    }
}

/// A change to make to one or more lights.
enum LightChange: Hashable {
    case power(Bool)
    case brightness(Int)
    case mode(LightMode)
    case state(LightState)

    func applied(to state: LightState) -> LightState {
        var next = state
        switch self {
        case .power(let on): next.on = on
        case .brightness(let value): next.on = true; next.brightness = min(100, max(10, value))
        case .mode(let mode): next.on = true; next.mode = mode
        case .state(let full): next = full
        }
        return next
    }

    /// The message to send. Switching on only says "on", so each light comes back exactly as it was.
    func params(for bulb: Bulb, newState: LightState) -> [String: Any] {
        switch self {
        case .power(let on):
            return ["state": on]
        case .brightness(let value):
            if bulb.kind == .plug { return ["state": true] }
            return ["state": true, "dimming": min(100, max(10, value))]
        case .mode, .state:
            return newState.pilotParams(for: bulb.kind)
        }
    }
}

/// Runs jobs one after another, so two quick taps on a widget can't both read the same starting point
/// and lose one of the changes.
final class SerialRunner: @unchecked Sendable {
    private let lock = NSLock()
    private var tail: Task<Void, Never>?

    func run<T: Sendable>(_ job: @escaping @Sendable () async -> T) async -> T {
        lock.lock()
        let previous = tail
        let task = Task { () -> T in
            await previous?.value
            return await job()
        }
        tail = Task { _ = await task.value }
        lock.unlock()
        return await task.value
    }
}

/// Sends changes to lights and keeps track of how they look.
enum LightControl {
    /// Widgets, Control Centre and shortcuts change the saved home one at a time.
    static let storeQueue = SerialRunner()

    /// Applies changes to lights and returns the updated home. Lights that don't answer are looked for
    /// again on the network (their address may have changed) and tried once more.
    static func apply(_ changes: [String: LightChange], in home: HomeSetup) async -> HomeSetup {
        var home = home
        let targets = home.bulbs.filter { changes[$0.id] != nil }
        guard !targets.isEmpty else { return home }

        var failed = await send(changes, to: targets, home: &home)
        if !failed.isEmpty {
            let before = Dictionary(home.bulbs.map { ($0.id, $0.address) }, uniquingKeysWith: { first, _ in first })
            // Search straight away only if a light that was working stopped answering.
            let urgent = targets.contains { $0.reachable && failed.contains($0.id) }
            home = await relocate(home, urgent: urgent)
            // Only try again for lights that turned up somewhere new.
            let retry = home.bulbs.filter { failed.contains($0.id) && before[$0.id] != $0.address }
            if !retry.isEmpty {
                let stillFailed = await send(changes, to: retry, home: &home)
                failed = failed.subtracting(retry.map(\.id)).union(stillFailed)
            }
        }
        // Double-check: ask each light how it looks now, and send again to any that didn't change.
        let answered = home.bulbs.filter { changes[$0.id] != nil && !failed.contains($0.id) }
        if !answered.isEmpty && !WizLink.offline {
            try? await Task.sleep(for: .milliseconds(250))
            let wrong = await mismatched(answered, comparedWith: changes)
            if !wrong.isEmpty { _ = await send(changes, to: home.bulbs.filter { wrong.contains($0.id) }, home: &home) }
        }
        for index in home.bulbs.indices where changes[home.bulbs[index].id] != nil {
            home.bulbs[index].reachable = !failed.contains(home.bulbs[index].id)
        }
        return home
    }

    /// The lights whose on/off or brightness isn't what was just asked for.
    private static func mismatched(_ bulbs: [Bulb], comparedWith changes: [String: LightChange]) async -> Set<String> {
        await withTaskGroup(of: String?.self) { group in
            for bulb in bulbs {
                guard let change = changes[bulb.id] else { continue }
                // The state was already recorded as the new one when the light answered.
                let wanted = bulb.state
                group.addTask {
                    guard let pilot = await WizLink.getPilot(bulb.address) else { return nil }
                    let now = LightState(pilot: pilot, fallback: wanted)
                    if now.on != wanted.on { return bulb.id }
                    if case .brightness = change, wanted.on, bulb.kind.hasBrightness, abs(now.brightness - wanted.brightness) > 2 { return bulb.id }
                    return nil
                }
            }
            var wrong: Set<String> = []
            for await id in group { if let id { wrong.insert(id) } }
            return wrong
        }
    }

    static func apply(_ change: LightChange, to ids: [String], in home: HomeSetup) async -> HomeSetup {
        await apply(Dictionary(ids.map { ($0, change) }, uniquingKeysWith: { first, _ in first }), in: home)
    }

    /// Returns the ids of lights that didn't answer.
    private static func send(_ changes: [String: LightChange], to bulbs: [Bulb], home: inout HomeSetup) async -> Set<String> {
        enum Result { case done, superseded, failed }
        let results = await withTaskGroup(of: (String, LightState, Result).self) { group in
            for bulb in bulbs {
                guard let change = changes[bulb.id] else { continue }
                let newState = change.applied(to: bulb.state)
                let params = change.params(for: bulb, newState: newState)
                group.addTask {
                    if WizLink.offline { return (bulb.id, newState, .done) }
                    // A light already known to be off at the wall gets a short try, so it can't hold others up.
                    let schedule = bulb.reachable ? WizLink.commandSchedule : [0.1, 0.15]
                    switch await WizLink.send("setPilot", params: params, to: bulb.address, schedule: schedule) {
                    case .answered: return (bulb.id, newState, .done)
                    case .superseded: return (bulb.id, newState, .superseded)
                    case .silent: return (bulb.id, newState, .failed)
                    }
                }
            }
            var collected: [(String, LightState, Result)] = []
            for await result in group { collected.append(result) }
            return collected
        }
        var failed: Set<String> = []
        for (id, state, result) in results {
            guard let index = home.bulbs.firstIndex(where: { $0.id == id }) else { continue }
            switch result {
            case .done: home.bulbs[index].state = state
            case .superseded: break // A newer change is on its way and will record itself.
            case .failed: failed.insert(id)
            }
        }
        return failed
    }

    private static let sweepLock = NSLock()
    nonisolated(unsafe) private static var lastSweep = Date.distantPast
    nonisolated(unsafe) private static var lastUrgentSweep = Date.distantPast

    /// Whether a network search is allowed now. Searching asks every address on the Wi-Fi, so it's kept
    /// rare: at most every 3 seconds when a light you just tapped didn't answer, every 30 seconds for
    /// background checks.
    private static func claimSweep(urgent: Bool) -> Bool {
        sweepLock.lock(); defer { sweepLock.unlock() }
        if urgent {
            guard Date().timeIntervalSince(lastUrgentSweep) >= 3 else { return false }
            lastUrgentSweep = Date()
        } else {
            guard Date().timeIntervalSince(lastSweep) >= 30 else { return false }
        }
        lastSweep = Date()
        return true
    }

    /// Finds lights whose address has changed, by their hardware address.
    static func relocate(_ home: HomeSetup, urgent: Bool = false) async -> HomeSetup {
        guard claimSweep(urgent: urgent) else { return home }
        var home = home
        let found = await WizLink.discover(rounds: 1)
        for light in found {
            if let index = home.bulbs.firstIndex(where: { $0.id == light.mac }) {
                home.bulbs[index].address = light.address
            }
        }
        return home
    }

    /// Asks every light how it looks right now.
    static func refresh(_ home: HomeSetup, allowSearch: Bool = true) async -> HomeSetup {
        var home = home
        let results = await withTaskGroup(of: (String, [String: Any]?).self) { group in
            for bulb in home.bulbs {
                group.addTask {
                    let reply = await WizLink.request("getPilot", to: bulb.address)
                    return (bulb.id, reply?["result"] as? [String: Any])
                }
            }
            var collected: [(String, [String: Any]?)] = []
            for await result in group { collected.append(result) }
            return collected
        }
        var missing = false
        for (id, pilot) in results {
            guard let index = home.bulbs.firstIndex(where: { $0.id == id }) else { continue }
            if let pilot {
                home.bulbs[index].state = LightState(pilot: pilot, fallback: home.bulbs[index].state)
                home.bulbs[index].signal = pilot["rssi"] as? Int
                home.bulbs[index].reachable = true
            } else {
                home.bulbs[index].reachable = false
                missing = true
            }
        }
        if missing && allowSearch {
            let before = home.bulbs.map(\.address)
            home = await relocate(home)
            if home.bulbs.map(\.address) != before { return await refresh(home, allowSearch: false) }
        }
        return home
    }

    /// Looks for lights on the network and adds any new ones. Returns the updated home and the new lights' ids.
    static func findLights(in home: HomeSetup, extraAddresses: [String] = [], rounds: Int = 2) async -> (HomeSetup, [String]) {
        var home = home
        let found = await WizLink.discover(extraAddresses: extraAddresses, rounds: rounds)
        sweepLock.lock(); lastSweep = Date(); sweepLock.unlock()
        var added: [String] = []
        for light in found.sorted(by: { $0.address.localizedStandardCompare($1.address) == .orderedAscending }) {
            var pilot: [String: Any] = [:]
            for (key, value) in light.pilot { pilot[key] = value.base }
            if let index = home.bulbs.firstIndex(where: { $0.id == light.mac }) {
                home.bulbs[index].address = light.address
                home.bulbs[index].reachable = true
                home.bulbs[index].state = LightState(pilot: pilot, fallback: home.bulbs[index].state)
                continue
            }
            let details = await WizLink.details(light.address)
            let model = details?.model ?? ""
            home.bulbs.append(Bulb(
                id: light.mac,
                name: freshName(in: home),
                address: light.address,
                kind: model.isEmpty ? .colour : LightKind(moduleName: model),
                model: model,
                minKelvin: details?.minKelvin ?? 2200,
                maxKelvin: details?.maxKelvin ?? 6500,
                roomID: nil,
                state: LightState(pilot: pilot),
                reachable: true,
                signal: pilot["rssi"] as? Int
            ))
            added.append(light.mac)
        }
        return (home, added)
    }

    /// "Light 1", "Light 2"... using the first number not already taken.
    static func freshName(in home: HomeSetup) -> String {
        let taken = Set(home.bulbs.map { $0.name.lowercased() })
        var number = 1
        while taken.contains("light \(number)") { number += 1 }
        return "Light \(number)"
    }

    /// Loads the saved home, changes it, saves it, and lets the open app know. One at a time.
    @discardableResult
    static func changeStore(waitingForWiFi seconds: Double = 5, _ job: @escaping @Sendable (HomeSetup) async -> HomeSetup) async -> HomeSetup {
        // Wait for Wi-Fi before queueing, so one wait can't hold up other taps.
        if !WizLink.offline { await LocalNetwork.waitForWiFi(upTo: seconds) }
        let updated = await storeQueue.run {
            let updated = await job(HomeStore.load())
            HomeStore.save(updated)
            return updated
        }
        #if LUMEN_APP
        await MainActor.run { LightsModel.shared.adoptLightStates(from: updated) }
        #endif
        return updated
    }

    // MARK: Handy group actions (used by widgets, Control Centre and shortcuts)

    /// Widgets set up with hand-picked lights use "lights:<id>,<id>" in place of a room.
    static let lightsPrefix = "lights:"

    static func ids(forRoom roomID: String, in home: HomeSetup) -> [String] {
        if roomID == RoomEntity.everywhereID { return home.bulbs.map(\.id) }
        if roomID.hasPrefix(lightsPrefix) {
            let picked = Set(roomID.dropFirst(lightsPrefix.count).split(separator: ",").map(String.init))
            return home.bulbs.filter { picked.contains($0.id) }.map(\.id)
        }
        return home.bulbs.filter { $0.roomID?.uuidString == roomID }.map(\.id)
    }

    static func isOn(roomID: String, in home: HomeSetup) -> Bool {
        let ids = Set(ids(forRoom: roomID, in: home))
        return home.bulbs.contains { ids.contains($0.id) && $0.state.on }
    }

    /// Average brightness of a room's lit lights (or of all its lights when it's off).
    static func brightness(roomID: String, in home: HomeSetup) -> Int {
        let ids = Set(ids(forRoom: roomID, in: home))
        let dimmable = home.bulbs.filter { ids.contains($0.id) && $0.kind.hasBrightness }
        let lit = dimmable.filter(\.state.on)
        let pool = lit.isEmpty ? dimmable : lit
        guard !pool.isEmpty else { return 100 }
        return pool.map(\.state.brightness).reduce(0, +) / pool.count
    }

    /// Makes a room brighter or dimmer by a step. Brighter switches it on if it's off; dimming
    /// below the lowest level switches it off.
    static func stepRoom(_ roomID: String, by step: Int) async {
        await changeStore { home in
            let ids = ids(forRoom: roomID, in: home)
            let change: LightChange
            if !isOn(roomID: roomID, in: home) {
                guard step > 0 else { return home }
                change = .power(true)
            } else {
                let current = brightness(roomID: roomID, in: home)
                // Snap to the step grid so repeated taps land on round numbers (10, 20, 30...).
                let size = max(1, abs(step))
                let target = step > 0 ? (current / size + 1) * size : ((current + size - 1) / size - 1) * size
                if step < 0 && current <= 10 {
                    change = .power(false)
                } else {
                    change = .brightness(min(100, max(10, target)))
                }
            }
            return await apply(change, to: ids, in: home)
        }
    }

    @discardableResult
    static func setRoom(_ roomID: String, _ change: LightChange) async -> HomeSetup {
        await changeStore { home in
            await apply(change, to: ids(forRoom: roomID, in: home), in: home)
        }
    }

    @discardableResult
    static func toggleRoom(_ roomID: String) async -> Bool {
        let updated = await changeStore { home in
            let turnOn = !isOn(roomID: roomID, in: home)
            return await apply(.power(turnOn), to: ids(forRoom: roomID, in: home), in: home)
        }
        return isOn(roomID: roomID, in: updated)
    }

    static func applyMood(_ moodID: String) async {
        await changeStore { home in
            guard let mood = home.moods.first(where: { $0.id.uuidString == moodID }) else { return home }
            return await apply(mood.settings.mapValues { LightChange.state($0) }, in: home)
        }
    }
}
