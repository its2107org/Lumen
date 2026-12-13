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

    static func load() -> HomeSetup { loadChecked() ?? HomeSetup() }

    /// The saved home, or nil if it couldn't be read just now (keychain locked or busy, or a damaged
    /// copy). A brand-new install with nothing saved gets an empty home. Anything that saves after
    /// loading must use this, so a failed read can never be saved over the real rooms.
    static func loadChecked() -> HomeSetup? {
        if let demoHome { return demoHome }
        let data: Data
        switch SharedVault.readChecked(service: service, account: account) {
        case .found(let found): data = found
        case .unavailable: return nil
        case .missing:
            guard let url = backupURL, FileManager.default.fileExists(atPath: url.path) else { return HomeSetup() }
            guard let backup = try? Data(contentsOf: url) else { return nil }
            data = backup
        }
        return try? JSONDecoder().decode(HomeSetup.self, from: data)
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

    /// Set while the app is showing a stand-in because the saved home couldn't be read; nothing is
    /// saved until a read works, so the stand-in can't replace the real rooms.
    private static let holdLock = NSLock()
    nonisolated(unsafe) private static var holding = false
    static var holdSaves: Bool {
        get { holdLock.lock(); defer { holdLock.unlock() }; return holding }
        set { holdLock.lock(); holding = newValue; holdLock.unlock() }
    }

    private static func write(_ home: HomeSetup, refreshWidgets: Bool) {
        if holdSaves { return }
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

    var isPowerOnly: Bool { if case .power = self { true } else { false } }

    func applied(to state: LightState, kind: LightKind) -> LightState {
        var next = state
        switch self {
        case .power(let on): next.on = on
        case .brightness(let value):
            next.on = true
            // Scenes have no channels to turn down, so they stop at WiZ's 10%.
            var lowest = kind.lowestBrightness
            if case .scene = next.mode { lowest = max(10, lowest) }
            next.brightness = min(100, max(lowest, value))
        case .mode(let mode):
            next.on = true; next.mode = mode; next.mix = nil
            if case .scene = mode { next.brightness = max(10, next.brightness) }
        case .state(let full):
            // A saved look (a mood, a put-back) can't take a light lower than it goes.
            next = full
            var lowest = kind.lowestBrightness
            if case .scene = next.mode { lowest = max(10, lowest) }
            next.brightness = min(100, max(lowest, next.brightness))
        }
        return next
    }

    /// The same, also keeping to this light's own floor (a bulb that refused below 10% stops at 10).
    func applied(to bulb: Bulb) -> LightState {
        var next = applied(to: bulb.state, kind: bulb.kind)
        if bulb.kind.hasBrightness, next.brightness < bulb.lowestBrightness { next.brightness = bulb.lowestBrightness }
        // A white this bulb can't make is sent as its nearest (e.g. candlelight on a bulb that starts at 2700 K).
        if case .white(let kelvin) = next.mode, next.mix == nil, bulb.kind.hasWhiteTuning {
            let range = bulb.kelvinRange
            let nearest = min(range.upperBound, max(range.lowerBound, kelvin))
            if nearest != kelvin { next.mode = .white(kelvin: nearest) }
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
            // Only the dimmer changes: the light keeps its exact colour-and-white mix. The level is the one
            // worked out for this light (it already stops at what the light takes; a scene at 10).
            return ["state": true, "dimming": min(100, max(1, newState.brightness))]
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

    /// How a change went for one light.
    enum LightResult: Sendable, Equatable {
        case done
        case refused(LightIssue)
        case noAnswer
        /// A newer change to the same light took over.
        case superseded
    }

    /// What happened to a change across several lights, for Siri and shortcuts to report honestly.
    struct Report: Sendable {
        var results: [String: LightResult] = [:]
        var names: [String: String] = [:]
        /// Apple Home lights and plugs also set (not checked one by one).
        var homeCount = 0

        var done: [String] { results.filter { $0.value == .done }.map(\.key) }
        var failed: [String] {
            results.filter { if case .refused = $0.value { true } else { $0.value == .noAnswer } }.map(\.key)
        }
        var allDone: Bool { failed.isEmpty }
        var needsPermission: Bool {
            results.values.contains { if case .refused(let issue) = $0 { issue.isPermission } else { false } }
        }

        /// e.g. "Kitchen off." or "Kitchen: 3 of 4 off. Pendant didn't respond."
        func sentence(_ what: String, done verb: String) -> String {
            let total = results.count
            guard total + homeCount > 0 else { return "There are no lights in \(what)." }
            if allDone { return "\(what) \(verb)." }
            let failedNames = failed.compactMap { names[$0] }.sorted()
            let list = failedNames.count <= 2 ? failedNames.joined(separator: " and ") : "\(failedNames.count) lights"
            let reason = needsPermission ? (failedNames.count == 1 ? "needs WiZ permission" : "need WiZ permission")
                : (failedNames.count == 1 ? "didn't respond" : "didn't respond")
            let doneCount = total - failed.count
            if doneCount == 0 { return "\(what): \(list) \(reason). Open Lumen and tap Check my lights." }
            return "\(what): \(doneCount) of \(total) \(verb). \(list) \(reason)."
        }
    }

    /// Applies changes to lights and returns the updated home. Lights that don't answer are looked for
    /// again on the network (their address may have changed) and tried once more.
    static func apply(_ changes: [String: LightChange], in home: HomeSetup) async -> HomeSetup {
        await applyReporting(changes, in: home).0
    }

    /// The same, also saying what happened to each light.
    /// - `patient`: the app waits longer for dozing lights than widgets and Siri do.
    /// - `tickets`: each light's place in line, if the caller already took them (the app does, so
    ///   it can tell which tap an answer belongs to).
    /// - `onResult`: told about each light as soon as its outcome is known.
    static func applyReporting(_ changes: [String: LightChange], in home: HomeSetup, patient: Bool = false,
                               tickets: [String: Int] = [:], showFirst: Bool = false,
                               onResult: (@Sendable (String, LightResult) -> Void)? = nil) async -> (HomeSetup, Report) {
        var home = home
        var report = Report()
        // Bulbs combined into one light always get the same change (a scene only where it can play).
        let changes = home.playable(home.withPartners(changes))
        let targets = home.bulbs.filter { changes[$0.id] != nil }
        guard !targets.isEmpty else { return (home, report) }
        if showFirst {
            // Widgets and Control Centre show the change straight away; the final save afterwards
            // puts back any light that didn't do it.
            var shown = home
            for index in shown.bulbs.indices {
                if let change = changes[shown.bulbs[index].id] { shown.bulbs[index].state = change.applied(to: shown.bulbs[index]) }
            }
            HomeStore.saveInBackground(shown)
        }
        for bulb in targets { report.names[bulb.id] = bulb.name }
        // Each light's message is worked out once and reused for any resend.
        var planned: [String: (LightState, [String: Any])] = [:]
        for bulb in targets {
            guard let change = changes[bulb.id] else { continue }
            // (A light that once refused below 10% stops at its own floor.)
            let newState = change.applied(to: bulb)
            planned[bulb.id] = (newState, change.params(for: bulb, newState: newState))
        }
        var tickets = tickets
        for bulb in targets where tickets[bulb.id] == nil { tickets[bulb.id] = Sequencer.next(for: bulb.id) }
        let frozenTickets = tickets

        // Each light is reported the moment it answers, so one silent light can't hold up the rest.
        let first = await send(planned, to: targets, home: &home, patient: patient, tickets: frozenTickets, relay: true, onAnswer: onResult)
        // A light that just fell back to 10% gets 10% in any resend, not the level it refused.
        for bulb in home.bulbs where bulb.lowFloor != nil {
            guard let (state, params) = planned[bulb.id], let dimming = params["dimming"] as? Int, dimming < bulb.lowestBrightness else { continue }
            var raised = state
            raised.brightness = bulb.lowestBrightness
            var newParams = params
            newParams["dimming"] = bulb.lowestBrightness
            planned[bulb.id] = (raised, newParams)
        }
        var failed = Set(first.filter { $0.value == .noAnswer }.map(\.key))
        for (id, result) in first where result != .noAnswer { report.results[id] = result }
        if !failed.isEmpty {
            let before = Dictionary(home.bulbs.map { ($0.id, $0.address) }, uniquingKeysWith: { first, _ in first })
            // Search straight away only if a light that was working stopped answering.
            let urgent = targets.contains { $0.reachable && failed.contains($0.id) }
            home = await relocate(home, urgent: urgent)
            // Only try again for lights that turned up somewhere new.
            let retry = home.bulbs.filter { failed.contains($0.id) && before[$0.id] != $0.address }
            if !retry.isEmpty {
                let second = await send(planned, to: retry, home: &home, patient: false, tickets: frozenTickets, onAnswer: onResult)
                for (id, result) in second where result != .noAnswer {
                    failed.remove(id)
                    report.results[id] = result
                }
            }
        }
        for id in failed {
            report.results[id] = .noAnswer
            onResult?(id, .noAnswer)
            if let index = home.bulbs.firstIndex(where: { $0.id == id }) {
                home.bulbs[index].reachable = false
                home.bulbs[index].issue = .noAnswer
            }
        }

        // Double-check: ask each light that said yes how it looks now, and send again to any that
        // didn't change, but only if no newer change to it has been made since.
        let accepted = home.bulbs.filter { report.results[$0.id] == .done }
        // Widgets, Control Centre and Siri answer as soon as the lights have said yes; the app double-checks.
        if patient && !accepted.isEmpty && !WizLink.offline {
            try? await Task.sleep(for: .milliseconds(350))
            let wrong = await mismatched(accepted, comparedWith: changes)
            let stillCurrent = home.bulbs.filter { wrong.contains($0.id) && Sequencer.isCurrent(frozenTickets[$0.id] ?? -1, for: $0.id) }
            if !stillCurrent.isEmpty {
                let resent = await send(planned, to: stillCurrent, home: &home, patient: false, tickets: frozenTickets)
                // A light that refused the second try is reported, not left showing as done. (A missed
                // reply isn't: it already said yes once, and some bulbs report their old look for a few seconds.)
                for bulb in stillCurrent where Sequencer.isCurrent(frozenTickets[bulb.id] ?? -1, for: bulb.id) {
                    guard let result = resent[bulb.id], case .refused = result else { continue }
                    report.results[bulb.id] = result
                    onResult?(bulb.id, result)
                }
            }
        }
        return (home, report)
    }

    /// The lights that don't look the way they were just asked to (any setting that was sent).
    private static func mismatched(_ bulbs: [Bulb], comparedWith changes: [String: LightChange]) async -> Set<String> {
        await withTaskGroup(of: String?.self) { group in
            for bulb in bulbs {
                guard let change = changes[bulb.id] else { continue }
                // The state was already recorded as the new one when the light said yes.
                let wanted = bulb.state
                group.addTask {
                    guard let pilot = await LightLink.getPilot(id: bulb.id, address: bulb.address) else { return nil }
                    // A different light at this address: don't judge (the next check will find ours).
                    if let mac = pilot["mac"] as? String, WizKey.normalisedMac(mac) != bulb.id { return nil }
                    let now = LightState(pilot: pilot, fallback: wanted)
                    return matches(now, wanted, change: change, kind: bulb.kind) ? nil : bulb.id
                }
            }
            var wrong: Set<String> = []
            for await id in group { if let id { wrong.insert(id) } }
            return wrong
        }
    }

    /// Whether a light reads back as asked. Fades take a moment, so brightness and white are allowed a margin.
    static func matches(_ now: LightState, _ wanted: LightState, change: LightChange, kind: LightKind) -> Bool {
        if now.on != wanted.on { return false }
        guard wanted.on else { return true }
        let checkBrightness: Bool
        let checkMode: Bool
        switch change {
        case .power: return true
        case .brightness: checkBrightness = true; checkMode = false
        case .mode: checkBrightness = false; checkMode = true
        case .state: checkBrightness = true; checkMode = true
        }
        if checkBrightness, kind.hasBrightness, abs(now.brightness - wanted.brightness) > 3 { return false }
        guard checkMode, kind != .plug, kind != .dimmable else { return true }
        switch (now.mode, wanted.mode) {
        case (.white(let a), .white(let b)): return !kind.hasWhiteTuning || abs(a - b) <= 150
        case (.colour(let r1, let g1, let b1), .colour(let r2, let g2, let b2)):
            return abs(r1 - r2) + abs(g1 - g2) + abs(b1 - b2) <= 30
        case (.scene(let a, _), .scene(let b, _)): return a == b
        case (_, .colour): return !kind.hasColour
        case (_, .scene): return !kind.hasScenes
        case (_, .white): return !kind.hasWhiteTuning
        }
    }

    static func apply(_ change: LightChange, to ids: [String], in home: HomeSetup) async -> HomeSetup {
        await apply(Dictionary(ids.map { ($0, change) }, uniquingKeysWith: { first, _ in first }), in: home)
    }

    /// Sends to each light (2 milliseconds apart: together to the eye, gentler on the router than one burst)
    /// and records what each said. Lights that said yes get their new look recorded.
    private static func send(_ planned: [String: (LightState, [String: Any])], to bulbs: [Bulb], home: inout HomeSetup,
                             patient: Bool, tickets: [String: Int], relay: Bool = false,
                             onAnswer: (@Sendable (String, LightResult) -> Void)? = nil) async -> [String: LightResult] {
        let signed = WizKey.isSet
        // The Mac mini hub gets the same change at the same moment, and resends to any light that misses it.
        // Only the first time: a later retry could be older than a newer change already handed to the hub.
        #if targetEnvironment(macCatalyst)
        // Lumen on the hub Mac changed these itself: an older change from a phone mustn't undo it.
        if relay { HubService.shared.changedHere(bulbs.map(\.id)) }
        #endif
        if relay && !WizLink.offline {
            HubLink.relay(bulbs.compactMap { bulb in
                planned[bulb.id].map { HubLink.Item(id: bulb.id, address: bulb.address, params: $0.1) }
            })
        }
        // An address two answering lights claim is used for neither until a search sorts it out. (A light
        // that isn't answering doesn't count: it's asked who it is before anything is sent to it.)
        var claims: [String: Int] = [:]
        for bulb in home.bulbs where bulb.reachable { claims[bulb.address, default: 0] += 1 }
        let shared = Set(claims.filter { $0.value > 1 }.map(\.key))
        let results = await withTaskGroup(of: (String, LightState, LightResult, Bool).self) { group in
            for (position, bulb) in bulbs.enumerated() {
                guard let (newState, params) = planned[bulb.id] else { continue }
                let ticket = tickets[bulb.id]
                group.addTask {
                    if WizLink.offline { return (bulb.id, newState, .done, false) }
                    if shared.contains(bulb.address) { return (bulb.id, newState, .noAnswer, false) }
                    // A light that wasn't answering may have lost its address to another light (the router
                    // hands addresses out again), so it's asked who it is before being changed.
                    if !bulb.reachable && !LightLink.isGovee(bulb.id) {
                        guard let pilot = await WizLink.getPilot(bulb.address) else { return (bulb.id, newState, .noAnswer, false) }
                        guard let mac = pilot["mac"] as? String, WizKey.normalisedMac(mac) == bulb.id else { return (bulb.id, newState, .noAnswer, false) }
                    }
                    // All lights at practically the same moment, so a group switches together.
                    if position > 0 { try? await Task.sleep(for: .milliseconds(2 * min(position, 12))) }
                    // A light already known not to be answering gets a short try, so it can't hold others up.
                    let schedule = !bulb.reachable ? WizLink.briefSchedule : (patient ? WizLink.patientSchedule : WizLink.quickSchedule)
                    func result(_ outcome: WizLink.Outcome, _ state: LightState, floored: Bool) -> (String, LightState, LightResult, Bool) {
                        switch outcome {
                        case .succeeded: return (bulb.id, state, .done, floored)
                        case .rejected(let code, let message):
                            return (bulb.id, state, .refused(.rejected(code: code, message: message, signed: signed)), false)
                        case .superseded: return (bulb.id, state, .superseded, false)
                        case .timedOut: return (bulb.id, state, .noAnswer, false)
                        }
                    }
                    let outcome = await LightLink.setPilot(params, id: bulb.id, address: bulb.address, schedule: schedule, ticket: ticket)
                    // Firmware that doesn't take below 10% says no: send 10% instead and remember its floor.
                    if case .rejected = outcome, let dimming = params["dimming"] as? Int, dimming < 10, !LightLink.isGovee(bulb.id) {
                        var atTen = params
                        atTen["dimming"] = 10
                        var tenState = newState
                        tenState.brightness = 10
                        let second = await LightLink.setPilot(atTen, id: bulb.id, address: bulb.address, schedule: WizLink.quickSchedule, ticket: ticket)
                        if case .succeeded = second { return result(second, tenState, floored: true) }
                    }
                    return result(outcome, newState, floored: false)
                }
            }
            var collected: [(String, LightState, LightResult, Bool)] = []
            for await result in group {
                collected.append(result)
                if result.2 != .noAnswer { onAnswer?(result.0, result.2) }
            }
            return collected
        }
        var outcome: [String: LightResult] = [:]
        for (id, state, result, floored) in results {
            outcome[id] = result
            guard let index = home.bulbs.firstIndex(where: { $0.id == id }) else { continue }
            if floored { home.bulbs[index].lowFloor = 10 }
            switch result {
            case .done:
                home.bulbs[index].state = state
                home.bulbs[index].reachable = true
                home.bulbs[index].issue = nil
            case .refused(let issue):
                // It answered, so it's there; it just said no. Its look stays as it was.
                home.bulbs[index].reachable = true
                home.bulbs[index].issue = issue
            case .superseded, .noAnswer:
                break
            }
        }
        return outcome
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
        let found = await WizLink.discover(extraAddresses: home.bulbs.map(\.address), rounds: 1)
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
                    if LightLink.isGovee(bulb.id) { return (bulb.id, await GoveeLink.getPilot(bulb.address)) }
                    let reply = await WizLink.request("getPilot", to: bulb.address)
                    guard let pilot = reply?["result"] as? [String: Any] else { return (bulb.id, nil) }
                    // The light is identified by its hardware address. If a different light now has
                    // this network address, treat ours as missing so it's looked for.
                    if let mac = pilot["mac"] as? String, WizKey.normalisedMac(mac) != bulb.id { return (bulb.id, nil) }
                    return (bulb.id, pilot)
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
                if home.bulbs[index].issue?.kind == .noAnswer { home.bulbs[index].issue = nil }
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
        let found = await WizLink.discover(extraAddresses: extraAddresses, rounds: rounds)
        sweepLock.lock(); lastSweep = Date(); sweepLock.unlock()
        return await take(found, into: home)
    }

    /// Adds lights a search found (new ones get a fresh name) and updates known ones.
    static func take(_ found: [WizLink.Found], into home: HomeSetup) async -> (HomeSetup, [String]) {
        var home = home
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
        #if LUMEN_APP
        // Running inside the app: its own latest edits go in first.
        await MainActor.run { LightsModel.shared.saveWaitingNow() }
        #endif
        let updated = await storeQueue.run {
            HomeStore.finishSaving()
            // If the saved home can't be read just now, don't touch anything (saving would wipe the rooms).
            guard let saved = HomeStore.loadChecked() else { return HomeSetup() }
            let updated = await job(saved)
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
            return home.withPartners(home.bulbs.filter { picked.contains($0.id) }.map(\.id))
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

    private final class Box<Value>: @unchecked Sendable {
        var value: Value
        init(_ value: Value) { self.value = value }
    }

    /// Makes a room brighter or dimmer by a step. Brighter switches it on if it's off; dimming
    /// below the lowest level switches it off.
    @discardableResult
    static func stepRoom(_ roomID: String, by step: Int) async -> Report {
        let box = Box(Report())
        await changeStore { home in
            let ids = ids(forRoom: roomID, in: home)
            var changes: [String: LightChange] = [:]
            let lit = home.bulbs.filter { ids.contains($0.id) && $0.state.on }
            let dimmable = lit.filter { $0.kind.hasBrightness }
            if lit.isEmpty {
                guard step > 0 else { return home }
                for id in ids { changes[id] = .power(true) }
            } else if step < 0 && dimmable.allSatisfy({ $0.state.brightness <= 10 }) {
                // Everything is at the bottom already (or it's only plugs): "Dimmer" switches the room off.
                for id in ids { changes[id] = .power(false) }
            } else {
                // Each light moves one step from its own level (snapped to round numbers: 10, 20, 30...),
                // so "Dimmer" never makes a dim light brighter.
                let size = max(1, abs(step))
                for bulb in dimmable {
                    let current = bulb.state.brightness
                    if step < 0 && current <= 10 { continue }  // already at the bottom: left as it is
                    let target = step > 0 ? (current / size + 1) * size : ((current + size - 1) / size - 1) * size
                    changes[bulb.id] = .brightness(min(100, max(10, target)))
                }
            }
            let (updated, report) = await applyReporting(changes, in: home, showFirst: true)
            box.value = report
            return updated
        }
        return box.value
    }

    @discardableResult
    /// Lights shown from Apple Home (same room name, or all of them for "everywhere") switch with the room.
    private static func switchShownLights(_ roomID: String, on: Bool?, look: LightChange? = nil, in home: HomeSetup) async {
        #if LUMEN_APP
        guard !roomID.hasPrefix(lightsPrefix) else { return }
        let roomName = roomID == RoomEntity.everywhereID ? nil : home.rooms.first { $0.id.uuidString == roomID }?.name
        guard roomID == RoomEntity.everywhereID || roomName != nil else { return }
        if let on {
            await HomeHub.shared.setShownPower(inRoom: roomName, on: on)
        } else if let look {
            await HomeHub.shared.setShownLook(inRoom: roomName, look)
        }
        #endif
    }

    /// Sets a mood's Apple Home lights; how many it could send to.
    private static func sendHomeLooks(_ looks: [String: HomeLook]) async -> Int {
        #if LUMEN_APP
        if looks.isEmpty { return 0 }
        return await HomeHub.shared.applyWhenReady(looks)
        #else
        return 0
        #endif
    }

    static func setRoom(_ roomID: String, _ change: LightChange) async -> Report {
        let box = Box(Report())
        await changeStore { home in
            let ids = ids(forRoom: roomID, in: home)
            // Apple Home lights at the same time as the rest (a slow one mustn't hold up the WiZ lights).
            let power: Bool? = { if case .power(let on) = change { return on } else { return nil } }()
            async let shown: Void = switchShownLights(roomID, on: power, look: power == nil ? change : nil, in: home)
            let (updated, report) = await applyReporting(Dictionary(ids.map { ($0, change) }, uniquingKeysWith: { a, _ in a }), in: home, showFirst: true)
            await shown
            box.value = report
            return updated
        }
        return box.value
    }

    /// Switches a room on if any of it is off... or off if any is on. Returns which way it went.
    @discardableResult
    static func toggleRoom(_ roomID: String) async -> (on: Bool, report: Report) {
        let box = Box((false, Report()))
        await changeStore { home in
            let turnOn = !isOn(roomID: roomID, in: home)
            let ids = ids(forRoom: roomID, in: home)
            async let shown: Void = switchShownLights(roomID, on: turnOn, in: home)
            let (updated, report) = await applyReporting(Dictionary(ids.map { ($0, LightChange.power(turnOn)) }, uniquingKeysWith: { a, _ in a }), in: home, showFirst: true)
            await shown
            box.value = (turnOn, report)
            return updated
        }
        return box.value
    }

    @discardableResult
    static func applyMood(_ moodID: String) async -> Report {
        let box = Box(Report())
        await changeStore { home in
            guard let mood = home.moods.first(where: { $0.id.uuidString == moodID }) else { return home }
            let looks = mood.homeLooks ?? [:]
            // Apple Home lights at the same time as the rest (a slow one mustn't hold up the WiZ lights).
            async let homeSent: Int = sendHomeLooks(looks)
            var (updated, report) = await applyReporting(mood.settings.mapValues { LightChange.state($0) }, in: home, showFirst: true)
            report.homeCount = await homeSent
            box.value = report
            return updated
        }
        return box.value
    }
}
