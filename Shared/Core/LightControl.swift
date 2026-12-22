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
        guard var home = try? JSONDecoder().decode(HomeSetup.self, from: data) else { return nil }
        // Plugs can't be combined with a lamp any more: one combined before is separated again.
        let plugs = Set(home.bulbs.filter { $0.kind.switchOnly }.map(\.id))
        for index in home.bulbs.indices {
            if let lead = home.bulbs[index].joinedTo, plugs.contains(lead) || plugs.contains(home.bulbs[index].id) {
                home.bulbs[index].joinedTo = nil
            }
        }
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

    /// Reads the latest saved home, changes it and saves it, in one go on the save queue (no other save can
    /// land in between). Nothing is saved if the home can't be read just now.
    @discardableResult
    static func merge(refreshWidgets: Bool = true, _ change: @escaping (inout HomeSetup) -> Void) -> HomeSetup? {
        if var home = demoHome {
            change(&home)
            demoHome = home
            if refreshWidgets { refreshSystemSurfaces() }
            return home
        }
        return saveQueue.sync {
            guard var latest = loadChecked() else { return nil }
            change(&latest)
            write(latest, refreshWidgets: refreshWidgets)
            return latest
        }
    }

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

extension LightState {
    /// How a mood applies this saved look: an "off" only switches the light off. (It never carries the look
    /// the light last had when the mood was saved, which would bring the light back in that old look later.)
    var change: LightChange { on ? .state(self) : .power(false) }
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
        if next.on {
            next.lookPending = nil
        } else if case .state = self {
            // Off with a different look from the one the light was left in: it has to be sent at switch-on.
            let sameLook = next.mode == state.mode && next.mix == state.mix && next.brightness == state.brightness
            next.lookPending = state.lookPending == true || !sameLook ? true : nil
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

    /// The message to send. Switching on only says "on", so each light comes back exactly as it was,
    /// unless it was left owing a look (then the whole look goes with "on").
    func params(for bulb: Bulb, newState: LightState) -> [String: Any] {
        let owesLook = bulb.state.lookPending == true && !bulb.state.on && !bulb.kind.switchOnly && newState.on
        switch self {
        case .power(let on):
            if on && owesLook { return newState.pilotParams(for: bulb.kind) }
            return ["state": on]
        case .brightness(let value):
            if bulb.kind.switchOnly { return ["state": true] }
            if owesLook { return newState.pilotParams(for: bulb.kind) }
            // Only the dimmer changes: the light keeps its exact colour-and-white mix. The level is the one
            // worked out for this light (it already stops at what the light takes; a scene at 10).
            return ["state": true, "dimming": min(100, max(1, newState.brightness))]
        case .state where !newState.on && newState.lookPending == true && !LightLink.isGovee(bulb.id):
            // Put back off in another look: the light stores it while staying dark, so it comes on in it.
            return newState.presetParams(for: bulb.kind) ?? ["state": false]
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

/// Runs jobs so that two touching the same lights go one after another (two quick taps can't both read the
/// same starting point), while jobs on different lights run side by side: a dead bedroom bulb never holds up
/// the kitchen. A job with no list of lights waits for, and holds up, everything.
final class KeyedRunner: @unchecked Sendable {
    private let lock = NSLock()
    private var running: [(id: UUID, keys: Set<String>?, task: Task<Void, Never>)] = []

    func run<T: Sendable>(keys: Set<String>?, _ job: @escaping @Sendable () async -> T) async -> T {
        lock.lock()
        let earlier = running.filter { entry in
            guard let keys, let theirs = entry.keys else { return true }
            return !keys.isDisjoint(with: theirs)
        }.map(\.task)
        let id = UUID()
        let task = Task { () -> T in
            for previous in earlier { await previous.value }
            return await job()
        }
        let done = Task { _ = await task.value }
        running.append((id, keys, done))
        lock.unlock()
        let result = await task.value
        lock.lock()
        running.removeAll { $0.id == id }
        lock.unlock()
        return result
    }
}

/// Sends changes to lights and keeps track of how they look.
enum LightControl {
    /// Widgets, Control Centre and shortcuts change the saved home one at a time for the same lights.
    static let storeQueue = KeyedRunner()

    /// A widget tap's last moment to be sent (it's shown as asked only that long); nil for Siri and the app.
    @TaskLocal static var sendBy: Date?

    /// A Brighter (+1) or Dimmer (-1) step that only changes levels: each light is read first, and only a light
    /// that's on, and dimmer (Brighter) or brighter (Dimmer) than the step, is changed, with no on/off in the
    /// message (so a light that's off, or already past the step, is never touched). 0: not such a step.
    @TaskLocal static var levelOnly = 0
    /// Set while a widget tap's work runs (steps, levels, colours, moods): its own changes don't count as newer.
    @TaskLocal static var stepping = false
    /// When the widget step being sent was tapped.
    @TaskLocal static var tappedAt: Date?
    /// This change (from Siri, say) has already been noted as an outside change: its Apple Home fallback, coming
    /// a moment later, mustn't note it again (a widget tap in between would then give way to it wrongly).
    @TaskLocal static var noted = false
    /// When an outside change (Siri, Control Centre) was asked for: it's noted at that moment, not after
    /// waiting its turn, so a widget tap made after it isn't mistaken for an older one.
    @TaskLocal static var touchedAt: Date?
    /// A widget tap's lights (partners included) that it claimed: nothing outside them is changed, even a
    /// partner a lead would otherwise bring along.
    @TaskLocal static var onlyThese: Set<String>?

    /// For a widget tap: the lights it may change (partners included, minus any changed after the tap), and
    /// their places in line, decided in one step on the main thread, where the app takes its own.
    /// Also returns the changes themselves, partners expanded and filtered the same way (a partner kept while
    /// its lead gives way still gets its change).
    static func claimForTap(_ changes: [String: LightChange], in home: HomeSetup) async -> (Set<String>, [String: Int], [String: LightChange]) {
        let tapped = LightControl.tappedAt
        return await MainActor.run {
            let all = home.playable(home.withPartners(changes))
            let kept = all.filter { id, _ in tapped.map { !AppTouched.changed(id, since: $0) } ?? true }
            var tickets: [String: Int] = [:]
            for id in kept.keys { tickets[id] = Sequencer.next(for: id) }
            return (Set(kept.keys), tickets, kept)
        }
    }

    /// How a change went for one light.
    enum LightResult: Sendable, Equatable {
        case done
        case refused(LightIssue)
        case noAnswer
        /// A newer change to the same light took over.
        case superseded
        /// It said yes, but was then changed some other way (Apple Home, the wall): it looks like this now.
        case changedElsewhere(LightState)
    }

    /// How Apple Home lights took a change: how many were sent it, and the names of any that didn't take it.
    struct HomeOutcome: Sendable {
        var sent = 0
        var failed: [String] = []
    }

    /// An Apple Home light shown in a room, as widgets' steps and the room switch see it.
    struct ShownLight: Sendable {
        let id: String
        let on: Bool
        let dimmable: Bool
        let brightness: Int
    }

    /// What happened to a change across several lights, for Siri and shortcuts to report honestly.
    struct Report: Sendable {
        var results: [String: LightResult] = [:]
        var names: [String: String] = [:]
        /// Apple Home lights and plugs also set, and the names of any that didn't take it.
        var homeCount = 0
        var homeFailed: [String] = []
        /// The lights this change was sent to, with the ticket each was sent under.
        var tickets: [String: Int] = [:]

        mutating func add(_ home: HomeOutcome) {
            homeCount += home.sent
            homeFailed += home.failed
        }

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
            let total = results.count + homeCount
            guard total > 0 else { return "There are no lights in \(what)." }
            if allDone && homeFailed.isEmpty { return "\(what) \(verb)." }
            let failedNames = (failed.compactMap { names[$0] } + homeFailed).sorted()
            let list = failedNames.count <= 2 ? failedNames.joined(separator: " and ") : "\(failedNames.count) lights"
            let reason = needsPermission ? (failedNames.count == 1 ? "needs WiZ permission" : "need WiZ permission")
                : (failedNames.count == 1 ? "didn't respond" : "didn't respond")
            let doneCount = total - failed.count - homeFailed.count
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
                               baseline: [String: LightState] = [:],
                               onResult given: (@Sendable (String, LightResult) -> Void)? = nil) async -> (HomeSetup, Report) {
        // A change not from a widget tap's work (the app, Siri) is noted once, here (not on retries or resends),
        // so a widget tap made before it gives way.
        if !LightControl.stepping && !LightControl.noted { AppTouched.mark(home.playable(home.withPartners(changes)).keys) }
        var home = home
        var report = Report()
        // How each light was before: the caller's, if given (the look before a slider drag, not one it passed
        // through), else as saved.
        let before = Dictionary(home.bulbs.map { ($0.id, $0.state) }, uniquingKeysWith: { a, _ in a })
            .merging(baseline) { _, given in given }
        // The app double-checks each light the moment it says yes (see Checker), while others are still
        // being sent to or looked for.
        let checker = Checker(report: given)
        let onResult: (@Sendable (String, LightResult) -> Void)? = { id, result in
            if result == .done { checker.start(id) }
            given?(id, result)
        }
        // Bulbs combined into one light always get the same change (a scene only where it can play).
        var changes = home.playable(home.withPartners(changes))
        if let only = LightControl.onlyThese { changes = changes.filter { only.contains($0.key) } }
        // A light that's off owing its look is switched on with the whole look, and checked for it.
        for bulb in home.bulbs where bulb.state.lookPending == true && !bulb.state.on {
            guard let change = changes[bulb.id], change != .power(false) else { continue }
            if case .state = change { continue }
            var look = change.applied(to: bulb)
            look.on = true
            changes[bulb.id] = .state(look)
        }
        let targets = home.bulbs.filter { changes[$0.id] != nil }
        guard !targets.isEmpty else { return (home, report) }
        // Each light's place in line, taken before anything is shown, so a newer change always wins.
        var tickets = tickets
        for bulb in targets where tickets[bulb.id] == nil { tickets[bulb.id] = Sequencer.next(for: bulb.id) }
        let frozenTickets = tickets
        report.tickets = frozenTickets
        if showFirst {
            // Widgets and Control Centre show the change straight away; the final save afterwards
            // puts back any light that didn't do it.
            // Only these lights' looks are written, into the latest saved home (nothing else is touched).
            var looks: [String: LightState] = [:]
            for bulb in targets { if let change = changes[bulb.id] { looks[bulb.id] = change.applied(to: bulb) } }
            HomeStore.merge { latest in
                for index in latest.bulbs.indices {
                    let id = latest.bulbs[index].id
                    // Checked while the saved home is held, so a newer change saved meanwhile is never overwritten.
                    guard let look = looks[id], Sequencer.isCurrent(frozenTickets[id] ?? -1, for: id) else { continue }
                    latest.bulbs[index].state = look
                }
            }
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
        if patient && !WizLink.offline {
            checker.configure(home: home, planned: planned, changes: changes, before: before, tickets: frozenTickets)
        }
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
            // Only in the app: a widget or Siri tap never waits on a whole-network search (seconds); the app's
            // own checks find a moved light.
            let urgent = targets.contains { $0.reachable && failed.contains($0.id) }
            if patient { home = await relocate(home, urgent: urgent) }
            // Only try again for lights that turned up somewhere new.
            let retry = home.bulbs.filter { failed.contains($0.id) && before[$0.id] != $0.address }
            if !retry.isEmpty {
                checker.moved(retry, planned: planned)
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

        // Double-check (the app): a "yes" isn't the end of it. A reply carries nothing to say which message it
        // answers, and a light seen on a real bench said yes and stayed as it was. Each light that said yes was
        // read from that moment until it looked as asked (see Checker); here the outcomes are gathered.
        for (id, outcome) in await checker.outcomes() where Sequencer.isCurrent(frozenTickets[id] ?? -1, for: id) {
            guard let index = home.bulbs.firstIndex(where: { $0.id == id }) else { continue }
            switch outcome {
            case .asAsked: break
            case .refused(let issue):
                if let was = before[id] { home.bulbs[index].state = was }
                home.bulbs[index].issue = issue
                report.results[id] = .refused(issue)
            case .changedElsewhere(let seen):
                // Changed some other way: that's how it is now, and nothing went wrong.
                home.bulbs[index].state = seen
                home.bulbs[index].issue = nil
                report.results[id] = .changedElsewhere(seen)
            case .otherDevice, .unsure:
                if case .otherDevice = outcome { home.bulbs[index].reachable = false }
                if let was = before[id] { home.bulbs[index].state = was }
                home.bulbs[index].issue = .noAnswer
                report.results[id] = .noAnswer
            }
        }
        return (home, report)
    }

    enum ReadBack { case asAsked, asBefore, partWay, changedElsewhere, otherDevice, noReading }

    enum CheckOutcome { case asAsked, refused(LightIssue), changedElsewhere(LightState), otherDevice, unsure }

    /// Double-checks each light that said yes, each on its own clock from its own yes: read every 0.6 s until it
    /// looks as asked, sent the change again every 1.2 s while it still looks as before (or part way there),
    /// for up to 8 s. A light changed some other way meanwhile is left alone; a different device answering at
    /// its address gets nothing more. Each outcome other than "as asked" is reported the moment it's known.
    private final class Checker: @unchecked Sendable {
        private let lock = NSLock()
        private let report: (@Sendable (String, LightResult) -> Void)?
        private var configured = false
        private var home = HomeSetup()
        private var planned: [String: (LightState, [String: Any])] = [:]
        private var changes: [String: LightChange] = [:]
        private var before: [String: LightState] = [:]
        private var tickets: [String: Int] = [:]
        private var tasks: [String: Task<CheckOutcome, Never>] = [:]

        init(report: (@Sendable (String, LightResult) -> Void)?) { self.report = report }

        func configure(home: HomeSetup, planned: [String: (LightState, [String: Any])], changes: [String: LightChange],
                       before: [String: LightState], tickets: [String: Int]) {
            lock.lock(); defer { lock.unlock() }
            self.home = home; self.planned = planned; self.changes = changes; self.before = before; self.tickets = tickets
            configured = true
        }

        /// Lights found at a new address (and the latest message for each) before they're sent to again.
        func moved(_ bulbs: [Bulb], planned: [String: (LightState, [String: Any])]) {
            lock.lock(); defer { lock.unlock() }
            for bulb in bulbs {
                if let index = home.bulbs.firstIndex(where: { $0.id == bulb.id }) { home.bulbs[index] = bulb }
            }
            self.planned = planned
        }

        func start(_ id: String) {
            lock.lock(); defer { lock.unlock() }
            guard configured, tasks[id] == nil, let bulb = home.bulbs.first(where: { $0.id == id }),
                  let change = changes[id], let plan = planned[id], let ticket = tickets[id] else { return }
            let snapshot = home
            let was = before[id]
            let report = report
            Verifying.add([id])
            tasks[id] = Task {
                // Only while this light is being checked (a fast one isn't held up by a slow one's check).
                defer { Verifying.remove([id]) }
                let outcome = await LightControl.check(bulb, change: change, plan: plan, was: was, ticket: ticket, home: snapshot)
                if Sequencer.isCurrent(ticket, for: id) {
                    switch outcome {
                    case .asAsked: break
                    case .refused(let issue): report?(id, .refused(issue))
                    case .changedElsewhere(let seen): report?(id, .changedElsewhere(seen))
                    case .otherDevice, .unsure: report?(id, .noAnswer)
                    }
                }
                return outcome
            }
        }

        func outcomes() async -> [String: CheckOutcome] {
            let running = { lock.lock(); defer { lock.unlock() }; return tasks }()
            var all: [String: CheckOutcome] = [:]
            for (id, task) in running {
                all[id] = await task.value
            }
            return all
        }
    }

    private static func check(_ bulb: Bulb, change: LightChange, plan: (LightState, [String: Any]), was: LightState?,
                              ticket: Int, home: HomeSetup) async -> CheckOutcome {
        let id = bulb.id
        var plan = plan
        var bulb = bulb
        // It just said yes: it's answering (sent again with the usual quick tries, not the short ones).
        bulb.reachable = true
        var checked = bulb
        checked.state = plan.0
        var home = home
        if let index = home.bulbs.firstIndex(where: { $0.id == id }) { home.bulbs[index].reachable = true }
        let started = Date()
        let deadline = started.addingTimeInterval(8)
        var lastSent = started
        var elsewhereOnce = false
        var lastPartWay: Int?
        try? await Task.sleep(for: .milliseconds(350))
        while Date() < deadline {
            guard Sequencer.isCurrent(ticket, for: id) else { return .asAsked }
            let wanted = plan.0
            let readings = await readBack([checked], comparedWith: [id: change], before: was.map { [id: $0] } ?? [:])
            guard let value = readings[id] else { return .unsure }
            let (reading, seen) = value
            var kind = reading
            // Back where it started after being seen part way: someone else put it back.
            if kind == .asBefore, lastPartWay != nil { kind = .changedElsewhere }
            if kind == .partWay, let seen {
                if let last = lastPartWay, abs(wanted.brightness - seen.brightness) > abs(wanted.brightness - last) + 3 {
                    kind = .changedElsewhere
                } else {
                    lastPartWay = seen.brightness
                }
            }
            if kind != .changedElsewhere { elsewhereOnce = false }
            switch kind {
            case .asAsked: return .asAsked
            case .otherDevice:
                AddressProof.forget(id)
                return .otherDevice
            case .changedElsewhere:
                // Twice in a row (once could be mid-fade).
                if elsewhereOnce, let seen { return .changedElsewhere(seen) }
                elsewhereOnce = true
            case .asBefore, .partWay:
                // A plug isn't switched again on its own (whatever is plugged in could be switched twice).
                // A resend's own tries take up to 3.5 s, so none starts that close to the end.
                if !bulb.kind.switchOnly, Date().timeIntervalSince(lastSent) >= 1.2, deadline.timeIntervalSinceNow >= 3.5,
                   Sequencer.isCurrent(ticket, for: id) {
                    lastSent = Date()
                    let resent = await send([id: plan], to: [bulb], home: &home, patient: false, tickets: [id: ticket])
                    if case .superseded? = resent[id] { return .asAsked }
                    if case .refused(let issue)? = resent[id] {
                        // Below 10% refused (it took 10% the first time): 10% from now on, not a failure.
                        if let dimming = plan.1["dimming"] as? Int, dimming < 10 {
                            plan.1["dimming"] = 10
                            plan.0.brightness = 10
                            checked.state = plan.0
                        } else {
                            return .refused(issue)
                        }
                    }
                }
            case .noReading: break
            }
            try? await Task.sleep(for: .milliseconds(600))
        }
        return Sequencer.isCurrent(ticket, for: id) ? .unsure : .asAsked
    }

    private static func isBrightnessChange(_ change: LightChange) -> Bool {
        switch change { case .brightness, .state: true; default: false }
    }

    /// How each light reads back after saying yes, compared with what was asked and how it was before,
    /// with the reading itself.
    private static func readBack(_ bulbs: [Bulb], comparedWith changes: [String: LightChange],
                                 before: [String: LightState]) async -> [String: (ReadBack, LightState?)] {
        await withTaskGroup(of: (String, ReadBack, LightState?).self) { group in
            for bulb in bulbs {
                guard let change = changes[bulb.id] else { continue }
                // The state was already recorded as the new one when the light said yes.
                let wanted = bulb.state
                let was = before[bulb.id]
                group.addTask {
                    guard let pilot = await LightLink.getPilot(id: bulb.id, address: bulb.address) else { return (bulb.id, .noReading, nil) }
                    if let mac = pilot["mac"] as? String, WizKey.normalisedMac(mac) != bulb.id { return (bulb.id, .otherDevice, nil) }
                    let now = LightState(pilot: pilot, fallback: wanted)
                    if matches(now, wanted, change: change, kind: bulb.kind) { return (bulb.id, .asAsked, now) }
                    // (Some lights report their old look for a few seconds: that counts as "as before".)
                    if let was, matches(now, was, change: .state(was), kind: bulb.kind) { return (bulb.id, .asBefore, now) }
                    // Part way between the old and the new brightness, in the same look (mid-fade, or left at a
                    // value a slider passed through): the final value is sent again.
                    if let was, now.on, wanted.on, isBrightnessChange(change), bulb.kind.hasBrightness,
                       min(was.brightness, wanted.brightness) - 3 <= now.brightness,
                       now.brightness <= max(was.brightness, wanted.brightness) + 3,
                       bulb.kind == .dimmable || matches(now, wanted, change: .mode(wanted.mode), kind: bulb.kind)
                        || matches(now, was, change: .mode(was.mode), kind: bulb.kind) {
                        return (bulb.id, .partWay, now)
                    }
                    return (bulb.id, .changedElsewhere, now)
                }
            }
            var all: [String: (ReadBack, LightState?)] = [:]
            for await (id, reading, seen) in group { all[id] = (reading, seen) }
            return all
        }
    }

    /// Lights whose "yes" is still being checked (the bench waits for these before judging).
    /// Counted, so one change's check finishing doesn't clear a newer check of the same light.
    enum Verifying {
        private static let lock = NSLock()
        nonisolated(unsafe) private static var counts: [String: Int] = [:]
        static func add(_ new: Set<String>) { lock.lock(); for id in new { counts[id, default: 0] += 1 }; lock.unlock() }
        static func remove(_ old: Set<String>) {
            lock.lock()
            for id in old { counts[id] = (counts[id] ?? 1) > 1 ? counts[id]! - 1 : nil }
            lock.unlock()
        }
        static func contains(_ id: String) -> Bool { lock.lock(); defer { lock.unlock() }; return counts[id] != nil }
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
        // (A light that stops at 10% shows 10 for anything below: that's as asked, as far as it goes.)
        if checkBrightness, kind.hasBrightness, abs(now.brightness - wanted.brightness) > 3,
           !(wanted.brightness < 10 && now.brightness == 10) { return false }
        guard checkMode, !kind.switchOnly, kind != .dimmable else { return true }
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
        // Decided once: lights proven at their address (or the Govee lamp, which has no hardware-address
        // check) go to the hub now; any other light only once it has proven itself below.
        let relayedFirst = Set(bulbs.filter { LightLink.isGovee($0.id) || ($0.reachable && AddressProof.proven($0.id, at: $0.address)) }.map(\.id))
        let levelOnly = LightControl.levelOnly
        let dimOnly = levelOnly != 0
        // (A Dimmer step is relayed per light, once its own reading has cleared it below.)
        if relay && !WizLink.offline && !dimOnly {
            // (Not a light whose change has already been overtaken: the hub would make the older one land.)
            // Only lights proven to be at their address lately: the hub mustn't drive another device there.
            HubLink.relay(bulbs.filter { bulb in
                (tickets[bulb.id].map { Sequencer.isCurrent($0, for: bulb.id) } ?? true) && relayedFirst.contains(bulb.id)
            }.compactMap { bulb in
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
                    // So is any light not yet seen at this address on this Wi-Fi (once per network).
                    var provenNow = false
                    if !LightLink.isGovee(bulb.id) && (!relayedFirst.contains(bulb.id) || !AddressProof.proven(bulb.id, at: bulb.address)) {
                        // From the app, a light that wasn't answering is asked patiently (it may be dozing), so it
                        // isn't written off without a real try.
                        let asked = await WizLink.send("getPilot", to: bulb.address, schedule: patient ? WizLink.patientSchedule : WizLink.quickSchedule,
                                                       stopIf: { ticket.map { !Sequencer.isCurrent($0, for: bulb.id) } ?? false })
                        if case .superseded = asked { return (bulb.id, newState, .superseded, false) }
                        guard let pilot = asked.reply?["result"] as? [String: Any] else { return (bulb.id, newState, .noAnswer, false) }
                        // Some bulbs leave their hardware address out of this reply: asked for it separately then.
                        var mac = pilot["mac"] as? String
                        if mac == nil {
                            let system = await WizLink.send("getSystemConfig", to: bulb.address, schedule: patient ? WizLink.patientSchedule : WizLink.quickSchedule,
                                                            stopIf: { ticket.map { !Sequencer.isCurrent($0, for: bulb.id) } ?? false })
                            if case .superseded = system { return (bulb.id, newState, .superseded, false) }
                            mac = (system.reply?["result"] as? [String: Any])?["mac"] as? String
                        }
                        guard let mac, WizKey.normalisedMac(mac) == bulb.id else {
                            // Another device answered there: nothing goes to that address until this light is found again.
                            AddressProof.forget(bulb.id)
                            return (bulb.id, newState, .noAnswer, false)
                        }
                        AddressProof.record(bulb.id, at: bulb.address)
                        provenNow = true
                    }
                    // All lights at practically the same moment, so a group switches together.
                    if position > 0 { try? await Task.sleep(for: .milliseconds(5 * min(position, 12))) }
                    // From widgets and Siri, a light already known not to be answering gets a short try, so it
                    // can't hold the others up. In the app (which never waits on it) every light keeps being
                    // sent the change until it takes it: one that missed the last change mustn't get only a
                    // few tries at the next, or a flaky light falls further and further behind.
                    // The Govee lamp's Wi-Fi naps for about two seconds at a time: from the app it gets the long, patient
                    // run of resends (each round wakes it and checks it took the change); widgets get the quick one,
                    // which still outlasts a nap.
                    let schedule = LightLink.isGovee(bulb.id) ? (patient ? WizLink.patientSchedule : WizLink.quickSchedule)
                        : patient ? (bulb.reachable ? WizLink.steadySchedule : WizLink.patientSchedule)
                        : WizLink.quickSchedule
                    func result(_ outcome: WizLink.Outcome, _ state: LightState, floored: Bool) -> (String, LightState, LightResult, Bool) {
                        switch outcome {
                        case .succeeded: return (bulb.id, state, .done, floored)
                        case .rejected(let code, let message):
                            return (bulb.id, state, .refused(.rejected(code: code, message: message, signed: signed)), false)
                        case .superseded: return (bulb.id, state, .superseded, false)
                        case .timedOut: return (bulb.id, state, .noAnswer, false)
                        }
                    }
                    var params = params
                    // A level change to a light just read as on (sent with no on/off): what it leaves is certain.
                    var leavesOn: (dimming: Int, mac: String?)?
                    // (Dimmer's bottom-step Off is checked too: a light really brighter than the bottom isn't switched off.)
                    if dimOnly, levelOnly < 0 || params["state"] as? Bool != false {
                        // Read the light now: only one that's on, and not already past the step, is changed.
                        let stop: @Sendable () -> Bool = { ticket.map { !Sequencer.isCurrent($0, for: bulb.id) } ?? false }
                        var reading: [String: Any]?
                        // (A recorded reading is used for one tap only: the next is checked on the light itself.)
                        var fromRecord = false
                        if !LightLink.isGovee(bulb.id), let recent = WizLink.Recent.reading(bulb.address),
                           recent.mac.map({ WizKey.normalisedMac($0) == bulb.id }) ?? AddressProof.proven(bulb.id, at: bulb.address) {
                            // Certain within the last two seconds (a quick second tap): not asked again.
                            reading = ["state": recent.on]
                            if let level = recent.dimming { reading?["dimming"] = level }
                            fromRecord = true
                        } else if LightLink.isGovee(bulb.id) {
                            reading = await GoveeLink.getPilot(bulb.address, schedule: WizLink.quickSchedule)
                        } else {
                            let asked = await WizLink.send("getPilot", to: bulb.address, schedule: WizLink.quickSchedule, stopIf: stop)
                            if case .superseded = asked { return (bulb.id, newState, .superseded, false) }
                            reading = asked.reply?["result"] as? [String: Any]
                            if let mac = reading?["mac"] as? String, WizKey.normalisedMac(mac) != bulb.id {
                                AddressProof.forget(bulb.id)
                                return (bulb.id, newState, .noAnswer, false)
                            }
                        }
                        if params["state"] as? Bool == false, fromRecord {
                            // The bottom-step Off goes only on the light's own answer, not a recorded one: it may
                            // have been raised meanwhile. Asked now.
                            let asked = await WizLink.send("getPilot", to: bulb.address, schedule: WizLink.quickSchedule, stopIf: stop)
                            if case .superseded = asked { return (bulb.id, newState, .superseded, false) }
                            guard let fresh = asked.reply?["result"] as? [String: Any] else { return (bulb.id, newState, .noAnswer, false) }
                            if let mac = fresh["mac"] as? String, WizKey.normalisedMac(mac) != bulb.id {
                                AddressProof.forget(bulb.id)
                                return (bulb.id, newState, .noAnswer, false)
                            }
                            reading = fresh
                        }
                        guard let reading else { return (bulb.id, newState, .noAnswer, false) }
                        if params["state"] as? Bool == false {
                            // On/off unknown (a Govee status without it), or a dimmable light on with no level in the
                            // reading: no telling it's at the bottom, so it's left as it is. (A plug reports no level.)
                            if reading["state"] as? Bool == nil
                                || (bulb.kind.hasBrightness && reading["state"] as? Bool == true && reading["dimming"] as? Int == nil) {
                                return (bulb.id, newState, .superseded, false)
                            }
                            if bulb.kind.hasBrightness, reading["state"] as? Bool == true, let now = reading["dimming"] as? Int, now > 10 {
                                // Really brighter than the bottom: left on, and its real level saved, so the next
                                // Dimmer tap steps down from there (not another refused Off).
                                var real = bulb.state
                                real.on = true
                                real.brightness = now
                                real.lookPending = nil
                                return (bulb.id, real, .done, false)
                            }
                        } else {
                            let target = params["dimming"] as? Int ?? 0
                            guard reading["state"] as? Bool == true, let now = reading["dimming"] as? Int,
                                  levelOnly < 0 ? now > target : now < target else {
                                return (bulb.id, newState, .superseded, false)
                            }
                            params.removeValue(forKey: "state")
                            // (Not a scene or anything else whose level could differ from what's sent.)
                            if !fromRecord, let level = params["dimming"] as? Int, params["sceneId"] == nil { leavesOn = (level, bulb.id) }
                        }
                    }
                    // A widget tap whose time ran out while this light was being identified isn't sent.
                    if let sendBy = LightControl.sendBy, Date() >= sendBy { return (bulb.id, newState, .superseded, false) }
                    // A Dimmer step goes to the hub per light, once cleared above and still in time.
                    if dimOnly, relay, !WizLink.offline, !params.isEmpty,
                       LightLink.isGovee(bulb.id) || AddressProof.proven(bulb.id, at: bulb.address),
                       ticket.map({ Sequencer.isCurrent($0, for: bulb.id) }) ?? true {
                        HubLink.relay([HubLink.Item(id: bulb.id, address: bulb.address, params: params)])
                    }
                    // Proven just now (it wasn't in the first relay), so the hub may help with it too.
                    if !dimOnly, provenNow, !relayedFirst.contains(bulb.id), relay, !WizLink.offline, ticket.map({ Sequencer.isCurrent($0, for: bulb.id) }) ?? true {
                        HubLink.relay([HubLink.Item(id: bulb.id, address: bulb.address, params: params)])
                    }
                    // A widget tap's resends stop when its time is up (it's no longer shown as asked by then).
                    let deadline = LightControl.sendBy
                    let outcome = await LightLink.setPilot(params, id: bulb.id, address: bulb.address, schedule: schedule, ticket: ticket,
                                                           allowLonger: patient, stopIf: deadline.map { end in { Date() >= end } },
                                                           leavesOn: leavesOn)
                    // Firmware that doesn't take below 10% says no: send 10% instead and remember its floor.
                    if case .rejected = outcome, let dimming = params["dimming"] as? Int, dimming < 10, !LightLink.isGovee(bulb.id) {
                        var atTen = params
                        atTen["dimming"] = 10
                        var tenState = newState
                        tenState.brightness = 10
                        if let sendBy = LightControl.sendBy, Date() >= sendBy { return (bulb.id, newState, .superseded, false) }
                        let tenEnd = LightControl.sendBy
                        let second = await LightLink.setPilot(atTen, id: bulb.id, address: bulb.address, schedule: WizLink.quickSchedule, ticket: ticket,
                                                              stopIf: tenEnd.map { end in { Date() >= end } })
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
            case .superseded, .noAnswer, .changedElsewhere:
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
    /// `onAnswer`: told as soon as any light answers.
    static func refresh(_ home: HomeSetup, allowSearch: Bool = true, onAnswer: (@Sendable () -> Void)? = nil) async -> HomeSetup {
        var home = home
        let results = await withTaskGroup(of: (String, [String: Any]?).self) { group in
            for bulb in home.bulbs {
                group.addTask {
                    if LightLink.isGovee(bulb.id) { return (bulb.id, await GoveeLink.getPilot(bulb.address)) }
                    let reply = await WizLink.request("getPilot", to: bulb.address)
                    guard let pilot = reply?["result"] as? [String: Any] else { return (bulb.id, nil) }
                    // The light is identified by its hardware address. If a different light now has
                    // this network address, treat ours as missing so it's looked for.
                    if let mac = pilot["mac"] as? String, WizKey.normalisedMac(mac) != bulb.id {
                        AddressProof.forget(bulb.id)
                        return (bulb.id, nil)
                    }
                    if let mac = pilot["mac"] as? String, WizKey.normalisedMac(mac) == bulb.id { AddressProof.record(bulb.id, at: bulb.address) }
                    return (bulb.id, pilot)
                }
            }
            var collected: [(String, [String: Any]?)] = []
            for await result in group {
                collected.append(result)
                if result.1 != nil { onAnswer?() }
            }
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
                kind: model.isEmpty ? .unknown : LightKind(moduleName: model),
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

    private static var away: Bool {
        get async {
            #if LUMEN_APP
            return await LightsModel.shared.isAway
            #else
            return false
            #endif
        }
    }

    /// Loads the saved home, changes it, saves it, and lets the open app know. One at a time.
    @discardableResult
    static func changeStore(hasLocalTargets: (HomeSetup) -> Bool, targets: ((HomeSetup) -> [String])? = nil,
                            _ job: @escaping @Sendable (HomeSetup) async -> (HomeSetup, [String: Int])) async -> HomeSetup {
        // Wait for Wi-Fi before queueing, so one wait can't hold up other taps.
        if !WizLink.offline, LocalNetwork.wifiInterface() == nil,
           let home = HomeStore.loadChecked(), hasLocalTargets(home) {
            // Half a second at a time, stopping as soon as Lumen knows it's away (just after launch it may not yet).
            for _ in 0..<10 {
                if await away || LocalNetwork.wifiInterface() != nil { break }
                await LocalNetwork.waitForWiFi(upTo: 0.5)
            }
        }
        #if LUMEN_APP
        // Running inside the app: its own latest edits go in first.
        await MainActor.run { LightsModel.shared.saveWaitingNow() }
        #endif
        // Which lights this job touches (with combined partners), so it only waits for jobs on those.
        // (No lights of Lumen's own, e.g. a room with only Apple Home lights: waits for everything.)
        let keys: Set<String>? = targets.flatMap { targets in
            HomeStore.loadChecked().map { home in Set(home.withPartners(targets(home))) }
        }.flatMap { $0.isEmpty ? nil : $0 }
        let sendBy = Self.sendBy
        let (updated, sentTickets) = await storeQueue.run(keys: keys) { () -> (HomeSetup, [String: Int]) in
            HomeStore.finishSaving()
            // If the saved home can't be read just now, don't touch anything (saving would wipe the rooms).
            guard let saved = HomeStore.loadChecked() else { return (HomeSetup(), [:]) }
            // A widget tap that waited past the time it's shown as asked isn't sent (it would surprise).
            if let sendBy, Date() >= sendBy { return (saved, [:]) }
            let (changed, sent) = await job(saved)
            guard !sent.isEmpty else { return (HomeStore.loadChecked() ?? saved, [:]) }
            // The job took a while (lights answering): anything saved meanwhile (a mood, a room, a rename)
            // is kept. Each light this change was sent to gets its outcome written as is (a light that said
            // no goes back to how it was, over the look shown first), unless a newer change to it was made.
            let outcome = Dictionary(changed.bulbs.filter { sent[$0.id] != nil }.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            return (HomeStore.merge { latest in
                for index in latest.bulbs.indices {
                    let id = latest.bulbs[index].id
                    guard let bulb = outcome[id], let ticket = sent[id] else { continue }
                    guard ticket == 0 || Sequencer.latest(for: id) == ticket else { continue }
                    latest.bulbs[index].state = bulb.state
                    latest.bulbs[index].reachable = bulb.reachable
                    latest.bulbs[index].address = bulb.address
                    latest.bulbs[index].issue = bulb.issue
                    latest.bulbs[index].lowFloor = bulb.lowFloor
                }
            } ?? changed, sent)
        }
        #if LUMEN_APP
        // Lights this change reached, with no newer change since, show it even if the app was holding an
        // older look of its own on screen.
        // (Judged on the main thread, together with the adopting, so an app tap in between always wins.)
        await MainActor.run {
            let newest = Set(sentTickets.filter { $0.value != 0 && Sequencer.latest(for: $0.key) == $0.value }.keys)
            LightsModel.shared.adoptLightStates(from: updated, newer: newest)
        }
        #endif
        return updated
    }

    // MARK: Handy group actions (used by widgets, Control Centre and shortcuts)

    /// Widgets set up with hand-picked lights use "lights:<id>,<id>" in place of a room.
    static let lightsPrefix = "lights:"

    static func ids(forRoom roomID: String, in home: HomeSetup) -> [String] {
        // "All lights" leaves out plugs not chosen for All off, switching on as well as off.
        if roomID == RoomEntity.everywhereID { return home.bulbs.filter(\.includedInAllOff).map(\.id) }
        if roomID.hasPrefix(lightsPrefix) {
            let picked = Set(roomID.dropFirst(lightsPrefix.count).split(separator: ",").map(String.init))
            return home.withPartners(home.bulbs.filter { picked.contains($0.id) }.map(\.id))
        }
        // A room leaves out plugs not chosen to switch with it (a plug could be running anything).
        return home.bulbs.filter { $0.roomID?.uuidString == roomID && $0.includedInAllOff }.map(\.id)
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

    // Only the store queue uses these times. After a restart, treat every saved power as old.
    private static let confirmed = LockedBox<[String: (on: Bool, at: ContinuousClock.Instant)]>([:])

    /// Read and written by jobs on different lights at the same time, so behind a lock.
    private final class LockedBox<Value>: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: Value
        init(_ value: Value) { stored = value }
        func update(_ change: (inout Value) -> Void) { lock.lock(); change(&stored); lock.unlock() }
        var value: Value {
            get { lock.lock(); defer { lock.unlock() }; return stored }
            set { lock.lock(); stored = newValue; lock.unlock() }
        }
    }

    private static func applyFromWidget(_ changes: [String: LightChange], in home: HomeSetup,
                                        tickets: [String: Int] = [:]) async -> (HomeSetup, Report) {
        let (updated, report) = await routeWidgetChange(changes, in: home, tickets: tickets)
        for bulb in updated.bulbs where report.results[bulb.id] == .done {
            confirmed.update { $0[bulb.id] = (bulb.state.on, .now) }
        }
        return (updated, report)
    }

    /// For widgets, Control Centre and Siri: sends directly at home; away, through Apple Home (as the app does).
    /// Just after launch, before any light has answered on this Wi-Fi, lights that don't answer directly
    /// are tried through Apple Home too (it may be a Wi-Fi away from home not yet noticed).
    private static func routeWidgetChange(_ changes: [String: LightChange], in home: HomeSetup,
                                          tickets: [String: Int] = [:]) async -> (HomeSetup, Report) {
        // Noted once, at the start, whichever way it then goes (direct, then perhaps Apple Home).
        if !LightControl.stepping && !LightControl.noted {
            // (Only lights that really get a command: not a white-only bulb sent a colour, say.)
            AppTouched.mark(home.playable(home.withPartners(changes)).keys)
            return await $noted.withValue(true) { await routeWidgetChange(changes, in: home, tickets: tickets) }
        }
        #if LUMEN_APP
        let (away, home_) = await MainActor.run { (LightsModel.shared.isAway, LightsModel.shared.isHome) }
        // A Dimmer step never takes the Apple Home fallback at home (a light that didn't answer says so);
        // away it goes through Apple Home only light by light, from a fresh reading.
        if LightControl.levelOnly != 0 {
            if away && !changes.isEmpty { return await dimAway(changes, in: home, tickets: tickets) }
            return await applyReporting(changes, in: home, tickets: tickets, showFirst: true)
        }
        if away && !changes.isEmpty { return await sendAway(changes, in: home, force: false, tickets: tickets.isEmpty ? nil : tickets) }
        var (updated, report) = await applyReporting(changes, in: home, tickets: tickets, showFirst: true)
        // (Never the Govee lamp: at home it's direct only, and its naps look like missed answers.)
        let missed = report.results.filter { $0.value == .noAnswer && !LightLink.isGovee($0.key) }.map(\.key)
        if !home_ && !missed.isEmpty && missed.count == report.results.filter({ !LightLink.isGovee($0.key) }).count {
            // Under the same tickets: a light changed again since (a newer tap) is left to that change.
            let (viaHome, homeReport) = await sendAway(changes.filter { missed.contains($0.key) }, in: updated, force: true, tickets: report.tickets)
            updated = viaHome
            for (id, result) in homeReport.results { report.results[id] = result }
        }
        return (updated, report)
        #else
        return await applyReporting(changes, in: home, tickets: tickets, showFirst: true)
        #endif
    }

    #if LUMEN_APP
    /// A Dimmer step away from home: each light's Apple Home twin is read fresh, and only one that's on and
    /// brighter than the step is lowered (never switched on, never brighter, no colour). The bottom step's
    /// "off" is sent as it is.
    private static func dimAway(_ changes: [String: LightChange], in home: HomeSetup,
                                tickets given: [String: Int]) async -> (HomeSetup, Report) {
        var home = home
        var report = Report()
        var tickets = given
        let started = LightControl.tappedAt ?? Date()
        let all = home.withPartners(changes).filter { id, _ in LightControl.onlyThese.map { $0.contains(id) } ?? true }
        for id in all.keys where tickets[id] == nil { tickets[id] = Sequencer.next(for: id) }
        report.tickets = tickets
        let frozen = tickets
        let bulbs = home.bulbs
        // (Apple Home must have loaded first, or no light would have a twin yet.)
        await HomeHub.shared.ensureReady()
        let (targets, offs, twinOf) = await MainActor.run { () -> ([String: Int], [String: String], [String: String]) in
            var targets: [String: Int] = [:], offs: [String: String] = [:], twinOf: [String: String] = [:]
            let hub = HomeHub.shared
            for (id, change) in all {
                guard frozen[id].map({ Sequencer.isCurrent($0, for: id) }) ?? true,
                      let bulb = bulbs.first(where: { $0.id == id }), let twin = hub.twin(for: bulb), !twin.isPlug else { continue }
                switch change {
                case .power(false): offs[id] = twin.id
                case .brightness(let level): targets[twin.id] = level; twinOf[twin.id] = id
                case .state(let look) where look.on: targets[twin.id] = look.brightness; twinOf[twin.id] = id
                default: break
                }
            }
            return (targets, offs, twinOf)
        }
        for id in all.keys { report.results[id] = .noAnswer }
        let (lowered, left) = await HomeHub.shared.dimIfLit(targets, raising: LightControl.levelOnly > 0)
        for (twin, id) in twinOf {
            guard let index = home.bulbs.firstIndex(where: { $0.id == id }) else { continue }
            if lowered.contains(twin) {
                report.results[id] = .done
                home.bulbs[index].state.brightness = targets[twin] ?? home.bulbs[index].state.brightness
                // (Only a twin read on is lowered, so it's on, and owes no look.)
                home.bulbs[index].state.on = true
                home.bulbs[index].state.lookPending = nil
            } else if left.contains(twin) {
                report.results[id] = .superseded
            }
        }
        if !offs.isEmpty {
            // (Not a light Lumen changed since this step began.)
            // Only twins just read at the bottom (or already off): one really brighter is left on.
            let offsAll = offs
            let (low, readTwins) = await HomeHub.shared.atBottom(Array(offs.values))
            let offs = await MainActor.run { () -> [String: String] in
                let current = offs.filter { low.contains($0.value) && HomeHub.shared.untouched($0.value, since: started) }
                // (Not once the widget tap's time is up; an earlier failure doesn't count against this one.)
                if let end = LightControl.sendBy, Date() >= end { return [:] }
                HomeHub.shared.clearFailures(Array(current.values))
                for twin in current.values { HomeHub.shared.setPower(twin, on: false) }
                return current
            }
            await HomeHub.shared.waitForWrites()
            let failed = await MainActor.run { HomeHub.shared.failedOrPending(Array(offs.values)) }
            for (id, twin) in offs where !failed.contains(twin) {
                report.results[id] = .done
                if let index = home.bulbs.firstIndex(where: { $0.id == id }) { home.bulbs[index].state.on = false }
            }
            // A twin read really brighter than the bottom stays on, with its real level saved, so the next Dimmer
            // tap steps down from there.
            let brighter = await MainActor.run { () -> [String: Int] in
                var levels: [String: Int] = [:]
                for (id, twin) in offsAll where !low.contains(twin) && readTwins.contains(twin) {
                    if let light = HomeHub.shared.light(twin), light.isOn, light.dimmable, light.brightness > 10 { levels[id] = light.brightness }
                }
                return levels
            }
            for (id, level) in brighter {
                guard let index = home.bulbs.firstIndex(where: { $0.id == id }) else { continue }
                home.bulbs[index].state.on = true
                home.bulbs[index].state.brightness = level
                home.bulbs[index].state.lookPending = nil
                report.results[id] = .done
            }
        }
        return (home, report)
    }

    /// Through Apple Home, with each light's real outcome (a twin that didn't take it, or a change Apple Home
    /// can't make, like a scene, is reported as not done).
    private static func sendAway(_ changes: [String: LightChange], in home: HomeSetup, force: Bool,
                                 tickets given: [String: Int]?) async -> (HomeSetup, Report) {
        let hub = await HomeHub.shared
        // Each light's place in line (a newer change from the app or another widget wins over this one).
        var tickets = given ?? [:]
        // Only lights this change really goes to take a place in line (not a plug that can't take it).
        // (A widget tap's claim holds here too: no light outside it gets a place.)
        for id in home.playable(home.withPartners(changes)).keys where tickets[id] == nil && (LightControl.onlyThese.map { $0.contains(id) } ?? true) {
            tickets[id] = Sequencer.next(for: id)
        }
        await hub.ensureReady()
        let frozen = tickets
        let (states, unreached, twins) = await MainActor.run { () -> ([String: LightState], Set<String>, [String: String]) in
            // Checked right before sending (on the same thread as the app's taps), so a newer tap wins.
            let current = changes.filter { id, _ in frozen[id].map { Sequencer.isCurrent($0, for: id) } ?? true }
            guard !current.isEmpty else { return ([:], [], [:]) }
            return LightsModel.shared.applyAway(current, force: force)
        }
        await hub.waitForWrites()
        let failedTwins = await MainActor.run { HomeHub.shared.failedOrPending(Array(twins.values)) }
        var home = home
        var report = Report()
        for index in home.bulbs.indices {
            let id = home.bulbs[index].id
            guard states[id] != nil || unreached.contains(id) else { continue }
            report.names[id] = home.bulbs[index].name
            report.tickets[id] = tickets[id] ?? 0
            if let state = states[id], let twin = twins[id], !failedTwins.contains(twin) {
                home.bulbs[index].state = state
                home.bulbs[index].reachable = true
                home.bulbs[index].issue = nil
                report.results[id] = .done
            } else {
                report.results[id] = .noAnswer
            }
        }
        return (home, report)
    }
    #endif

    /// Makes a room brighter or dimmer by a step, its Apple Home lights included. Brighter switches it on
    /// if it's all off; Dimmer at the bottom switches it off. Each light steps from its own level.
    @discardableResult
    /// `reserved`: places in line a widget tap already took for the lights it showed changing (at the tap,
    /// before any waiting), so a change made after the tap (Off in the app) wins.
    /// `tappedAt`: when the tap happened; a light Lumen changed after that (outside a step) is left to that change.
    /// `seen`: each light's place in line at the tap; one changed since then stops the step switching the room on.
    static func stepRoom(_ roomID: String, by step: Int, reserved given: [String: Int] = [:], tappedAt: Date = Date(),
                         seen: [String: Int?]? = nil) async -> Report {
        await $stepping.withValue(true) { await stepRoomNow(roomID, by: step, reserved: given, tappedAt: tappedAt, seen: seen) }
    }

    private static func stepRoomNow(_ roomID: String, by step: Int, reserved given: [String: Int], tappedAt: Date,
                                    seen: [String: Int?]?) async -> Report {
        let box = Box(Report())
        await changeStore(hasLocalTargets: { !ids(forRoom: roomID, in: $0).isEmpty }, targets: { ids(forRoom: roomID, in: $0) }) { home in
            let ids = ids(forRoom: roomID, in: home)
            // Apple Home lights are read live (the remembered tiles can lag behind), and only lights actually
            // read are stepped. When a WiZ light that dims is on (Brighter), or on above the bottom (Dimmer),
            // the WiZ part can't depend on them, so it's sent at once and Apple Home is stepped alongside;
            // otherwise (the room may be all off, or all at the bottom) the reading is waited for.
            var shown: [ShownLight] = []
            var homeComplete = true
            var homeAlongside = false
            var wizLit = false
            #if LUMEN_APP
            homeAlongside = await MainActor.run {
                let lit = ids.compactMap { LightsModel.shared.bulb($0) }.filter { $0.joinedTo == nil && $0.state.on && $0.kind.hasBrightness }
                // (A lit partner of a lead that's off counts as its lamp being lit.)
                let litPartners = ids.filter { id in LightsModel.shared.bulb(id).map { $0.joinedTo == nil && !$0.state.on } ?? false }
                    .flatMap { LightsModel.shared.home.partners(of: $0) }.filter { $0.state.on && $0.kind.hasBrightness }
                if step > 0 { return !(lit + litPartners).isEmpty }
                return (lit + litPartners).contains { $0.state.brightness > 10 }
            }
            // Brighter that may switch the room on also asks every WiZ and Govee light (partners too) at the
            // same time: one that's really on (switched on elsewhere) means the room isn't all off, so nothing
            // is switched on and the app catches up (the next tap raises what's lit).
            if !homeAlongside {
                // (Away, Wi-Fi can't reach them: Apple Home's own readings decide, as the app shows them.)
                let away = await MainActor.run { LightsModel.shared.isAway }
                async let anyLit: Bool = step > 0 && !away ? anyReadsOn(home.withPartners(ids), in: home) : false
                (shown, homeComplete) = await liveShown(roomID, in: home)
                wizLit = await anyLit
                // The app shows them off but one is on: it catches up, so the next tap steps from where they are.
                if wizLit { Task { @MainActor in await LightsModel.shared.refreshNow() } }
            }
            #endif
            let decidedShown = shown, complete = homeComplete, litElsewhere = wizLit
            // Decided from how the app shows each light right now (a tap in the app takes its place in line at
            // once but is saved a moment later), and places taken in the same step on the main thread, where
            // the app's taps happen: an Off tapped in the app is always either seen here or newer than this.
            func decide(_ looks: HomeSetup, homeTouched: Bool = false) -> ([String: LightChange], [String: LightChange], [String: Int], Bool) {
                let (changes, homeChanges) = stepDecision(by: step, ids: ids, in: looks, shown: decidedShown, homeComplete: complete)
                // Switching the room on (or its lights on) after a light here was changed since the tap (an Off in
                // the app while Apple Home was being read): that newer change stands.
                let switchesOn = changes.values.contains { if case .power(true) = $0 { true } else if case .state(let s) = $0 { s.on } else { false } }
                    || homeChanges.contains { id, change in
                        if case .power(true) = change { return true }
                        // (Brighter with only plugs on switches the off Apple Home lights on at the first step.)
                        if step > 0, case .brightness = change, decidedShown.contains(where: { $0.id == id && !$0.on }) { return true }
                        return false
                    }
                if switchesOn, litElsewhere || homeTouched { return ([:], [:], given, false) }
                if switchesOn, let seen, ids.contains(where: { Sequencer.latest(for: $0) != seen[$0] ?? nil }) { return ([:], [:], given, false) }
                var reserved = given
                for id in looks.withPartners(Array(changes.keys)) where reserved[id] == nil { reserved[id] = Sequencer.next(for: id) }
                return (changes, homeChanges, reserved, switchesOn)
            }
            #if LUMEN_APP
            // The app's live looks are also what the step is applied to (a colour just changed in the app and
            // not yet saved is kept, not replaced by the saved one).
            let (live, decided, pendingPromotion) = await MainActor.run { () -> (HomeSetup, ([String: LightChange], [String: LightChange], [String: Int], Bool), Set<String>) in
                var live = home
                var unsettled: Set<String> = []
                for index in live.bulbs.indices {
                    let id = live.bulbs[index].id
                    guard let shownHere = LightsModel.shared.bulb(id) else { continue }
                    // A look changed in the app and not yet saved, or one a light still owes: the step carries the
                    // whole look, not just the level (it takes over that change's place in line).
                    if shownHere.state != live.bulbs[index].state || LightsModel.shared.needsFullLook.contains(id) { unsettled.insert(id) }
                    live.bulbs[index].state = shownHere.state
                }
                // (An Apple Home light here changed in the app since the tap: a room switch-on gives way to it.)
                let homeTouched = decidedShown.contains { !HomeHub.shared.untouched($0.id, since: tappedAt) }
                var (changes, homeChanges, reserved, switching) = decide(live, homeTouched: homeTouched)
                // Per light, partners included (each with its own look): a light with an unsaved or owed look
                // gets that whole look at the new level; any other gets just the level. A scene look stays a
                // plain level (a scene can't be sent with a level, and Apple Home can't do scenes).
                var expanded = live.withPartners(changes)
                // A level step never switches a light on: any light that's off (a lead whose partner is lit, or a
                // partner) is left out, so it isn't shown on or asked. Dimmer also never brightens: a partner
                // dimmer than its lead goes no higher than it is.
                for (id, change) in expanded {
                    guard case .brightness(let level) = change, let bulb = live.bulbs.first(where: { $0.id == id }) else { continue }
                    if !bulb.state.on { expanded[id] = nil; continue }
                    if step < 0, changes[id] == nil, bulb.state.brightness <= level { expanded[id] = nil }
                }
                var promoted: Set<String> = []
                for (id, change) in expanded {
                    guard unsettled.contains(id), case .brightness(let level) = change,
                          let bulb = live.bulbs.first(where: { $0.id == id }), bulb.state.on else { continue }
                    if case .scene = bulb.state.mode { continue }
                    var look = bulb.state
                    look.on = true
                    look.brightness = level
                    expanded[id] = .state(look)
                    promoted.insert(id)
                }
                changes = expanded
                return (live, (changes, homeChanges, reserved, switching), promoted)
            }
            var (changes, homeChanges, reserved, wasSwitching) = decided
            #else
            // (Widget intents run in the app; this is only the extension's own fallback.)
            let live = home
            var (changes, homeChanges, reserved, wasSwitching) = decide(home)
            #endif
            // A light changed since its place was taken is left to that newer change.
            changes = changes.filter { Sequencer.latest(for: $0.key) == reserved[$0.key] }
            if changes.isEmpty && homeChanges.isEmpty { return (home, [:]) }
            // Apple Home lights side by side with the WiZ ones (decided from the live reading above; Dimmer never switches one on).
            // Only levels changing (no light switched on or off): each light is read first and sent no on/off.
            let levelsOnly = changes.values.allSatisfy { change in
                switch change {
                case .brightness: true
                case .state(let look): look.on
                default: false
                }
            } && !wasSwitching
            async let homeSent: HomeOutcome = homeAlongside
                ? stepHomeAlongside(roomID, by: step, in: live, tappedAt: tappedAt)
                : sendShown(homeChanges, keepPower: step < 0 || levelsOnly, readSince: tappedAt)
            var (updated, report) = await LightControl.$levelOnly.withValue(step < 0 ? -1 : levelsOnly ? 1 : 0) {
                await LightControl.$tappedAt.withValue(tappedAt) {
                    await applyFromWidget(changes, in: live, tickets: reserved)
                }
            }
            #if LUMEN_APP
            // A whole look that landed settles what the light owed.
            // (Not away: Apple Home was sent only the level, not the look.)
            let wentAway = await MainActor.run { LightsModel.shared.isAway }
            let landed = wentAway ? [] : pendingPromotion.filter { report.results[$0] == .done }
            if !landed.isEmpty {
                await MainActor.run {
                    // Only if nothing newer was sent since (a newer colour change keeps its own mark).
                    for id in landed where reserved[id].map({ Sequencer.isCurrent($0, for: id) }) ?? false {
                        LightsModel.shared.needsFullLook.remove(id)
                    }
                }
            }
            #endif
            report.add(await homeSent)
            box.value = report
            return (updated, report.tickets)
        }
        return box.value
    }

    /// `homeComplete`: false when some Apple Home light couldn't be read (it might be on): then nothing is
    /// switched on or off as a room, and only lights known to be on are stepped.
    static func stepDecision(by step: Int, ids: [String], in home: HomeSetup, shown: [ShownLight], homeComplete: Bool = true)
        -> (changes: [String: LightChange], homeChanges: [String: LightChange]) {
        var changes: [String: LightChange] = [:]
        var homeChanges: [String: LightChange] = [:]
        // Combined bulbs follow their lead, so only leads are stepped.
        // A lead that's off while a combined partner is still lit (it dropped out at the bottom step, say) steps
        // from that partner, so the lamp counts as lit: Brighter raises the lit part (never switching on the rest
        // of the room), Dimmer lowers it. The off lead itself stays off (only levels are sent).
        let members = home.bulbs.filter { ids.contains($0.id) && $0.joinedTo == nil }.map { lead -> Bulb in
            guard !lead.state.on, let lit = home.partners(of: lead.id).filter({ $0.state.on && $0.kind.hasBrightness })
                .max(by: { $0.state.brightness < $1.state.brightness }) else { return lead }
            var stand = lead
            stand.state = lit.state
            return stand
        }
        let lit = members.filter { $0.state.on }
        let dimmable = lit.filter { $0.kind.hasBrightness }
        let homeLit = shown.filter(\.on)
        let homeDimmable = homeLit.filter(\.dimmable)
        let size = max(1, abs(step))
        func next(_ current: Int, floor: Int) -> Int? {
            if step < 0 && current <= floor { return nil }  // already at the bottom: left as it is
            let target = step > 0 ? (current / size + 1) * size : ((current + size - 1) / size - 1) * size
            return min(100, max(floor, target))
        }
        if lit.isEmpty && homeLit.isEmpty {
            // All off: Brighter switches the room on (Dimmer leaves it).
            guard step > 0, homeComplete else { return ([:], [:]) }
            for id in ids { changes[id] = .power(true) }
            for light in shown { homeChanges[light.id] = .power(true) }
        } else if !homeComplete && ((step < 0 && dimmable.allSatisfy({ $0.state.brightness <= 10 }) && homeDimmable.allSatisfy({ $0.brightness <= 10 }))
                                    || (step > 0 && dimmable.isEmpty && homeDimmable.isEmpty)) {
            // Would switch the room off, or its lights on, but a light that couldn't be read may be on: left as it is.
            return ([:], [:])
        } else if step < 0 && dimmable.allSatisfy({ $0.state.brightness <= 10 }) && homeDimmable.allSatisfy({ $0.brightness <= 10 }) {
            // Everything lit is at the bottom already (or it's only plugs): Dimmer switches the room off.
            for id in ids { changes[id] = .power(false) }
            for light in homeLit { homeChanges[light.id] = .power(false) }
        } else if step > 0 && dimmable.isEmpty && homeDimmable.isEmpty {
            // Only plugs are on: Brighter switches on the lights that dim, at the first step.
            for bulb in members where bulb.kind.hasBrightness { changes[bulb.id] = .state(LightState(on: true, brightness: size, mode: bulb.state.mode)) }
            for light in shown where light.dimmable { homeChanges[light.id] = .brightness(size) }
        } else {
            for bulb in dimmable {
                if let level = next(bulb.state.brightness, floor: 10) { changes[bulb.id] = .brightness(level) }
            }
            for light in homeDimmable {
                if let level = next(light.brightness, floor: 10) { homeChanges[light.id] = .brightness(level) }
            }
        }
        return (changes, homeChanges)
    }

    /// For a widget or Control Centre Brighter/Dimmer tap: how it looks straight away, worked out from what
    /// the widgets show now (so a quick second tap shows the next step), plus the work that does the step.
    static func plannedStep(_ roomID: String, by step: Int) -> (looks: [String: (on: Bool, brightness: Int?)], work: @Sendable () async -> Void)? {
        let home = HomeStore.loadForWidget()
        let targets = ids(forRoom: roomID, in: home)
        let shown = cachedShown(roomID, in: home, tiles: HomeTileStore.loadForWidget())
        let (changes, homeChanges) = stepDecision(by: step, ids: targets, in: home, shown: shown)
        // Nothing to show changing from the widget's picture (e.g. it shows all off) still goes on to be worked
        // out from the app's live view: the app may have just switched a light on.
        var looks: [String: (on: Bool, brightness: Int?)] = [:]
        func look(_ change: LightChange) -> (on: Bool, brightness: Int?) {
            switch change {
            case .power(let on): return (on, nil)
            case .brightness(let level): return (true, level)
            case .state(let state): return (state.on, state.on ? state.brightness : nil)
            case .mode: return (true, nil)
            }
        }
        for (id, change) in changes {
            // (A level step on a lamp whose lead is off and partner lit: the lead keeps showing off.)
            var levelOnOff = false
            if case .brightness = change, home.bulbs.first(where: { $0.id == id })?.state.on == false { levelOnOff = true }
            if !levelOnOff { looks[id] = look(change) }
            // A combined partner shows what its lead does (a level step never switches it on; Dimmer never makes
            // it brighter).
            for partner in home.bulbs where partner.joinedTo == id {
                if case .brightness(let level) = change {
                    guard partner.state.on, step > 0 || partner.state.brightness > level else { continue }
                }
                looks[partner.id] = look(change)
            }
        }
        for (id, change) in homeChanges { looks["home:" + id] = look(change) }
        // The real step is worked out again when it's sent, from the app's live view (and, for Dimmer, Apple Home
        // read fresh), not from the widget's picture: taps on the same lights run one after another and each saves
        // its result, so quick taps still add up, but a light changed meanwhile elsewhere is stepped from where
        // it really is (never switched on by Dimmer, never jumped back).
        // (Places in line are taken when the step is worked out for real, not here: taking them now would stop
        // an earlier tap still on its way to the same lights, and this one would then step from the wrong level.
        // The app saves its own changes before the step is worked out, so an Off made meanwhile is seen.)
        let tapped = Date()
        let seen = Dictionary(uniqueKeysWithValues: home.withPartners(targets).map { ($0, Sequencer.latest(for: $0)) })
        return (looks, { _ = await stepRoom(roomID, by: step, tappedAt: tapped, seen: seen) })
    }

    /// The Apple Home lights shown with a room, as last saved for widgets (no Apple Home read).
    static func cachedShown(_ roomID: String, in home: HomeSetup, tiles: [HomeTile] = HomeTileStore.load()) -> [ShownLight] {
        let picked: [HomeTile]
        switch shownRoom(roomID, in: home) {
        case .some(nil): picked = tiles.filter(\.withRoom)
        case .some(let name?): picked = tiles.filter { $0.withRoom && $0.room.lowercased() == name.lowercased() }
        case .none: picked = []
        }
        return picked.map { ShownLight(id: $0.id, on: $0.isOn, dimmable: $0.dimmable, brightness: $0.brightness) }
    }

    /// The name of the room whose Apple Home lights go with it (nil for "everywhere"); none for picked lights.
    private static func shownRoom(_ roomID: String, in home: HomeSetup) -> String?? {
        guard !roomID.hasPrefix(lightsPrefix) else { return .none }
        if roomID == RoomEntity.everywhereID { return .some(nil) }
        guard let name = home.rooms.first(where: { $0.id.uuidString == roomID })?.name else { return .none }
        return .some(name)
    }

    /// Lights shown from Apple Home (same room name, or all of them for "everywhere") switch with the room.
    private static func switchShownLights(_ roomID: String, on: Bool?, look: LightChange? = nil, in home: HomeSetup,
                                          unchangedSince: [String: Int]? = nil) async -> HomeOutcome {
        #if LUMEN_APP
        guard case .some(let roomName) = shownRoom(roomID, in: home) else { return HomeOutcome() }
        if let on {
            return await HomeHub.shared.setShownPower(inRoom: roomName, on: on, unchangedSince: unchangedSince)
        } else if let look {
            return await HomeHub.shared.setShownLook(inRoom: roomName, look)
        }
        #endif
        return HomeOutcome()
    }

    /// The Apple Home lights shown in a room (all of them for "everywhere"), read fresh; none for picked lights.
    private static func shownSnapshot(_ roomID: String, in home: HomeSetup, freshOnly: Bool = false) async -> [ShownLight] {
        #if LUMEN_APP
        guard case .some(let roomName) = shownRoom(roomID, in: home) else { return [] }
        return await HomeHub.shared.shownSnapshot(inRoom: roomName, freshOnly: freshOnly)
        #else
        return []
        #endif
    }

    /// A step's Apple Home part while the WiZ part goes at once: read live, and only lights read as on are
    /// stepped (no light switched on or off, no power sent).
    private static func stepHomeAlongside(_ roomID: String, by step: Int, in home: HomeSetup, tappedAt: Date) async -> HomeOutcome {
        let (read, _) = await liveShown(roomID, in: home)
        let size = max(1, abs(step))
        var changes: [String: LightChange] = [:]
        for light in read where light.on && light.dimmable {
            if step < 0 && light.brightness <= 10 { continue }
            let target = step > 0 ? (light.brightness / size + 1) * size : ((light.brightness + size - 1) / size - 1) * size
            let level = min(100, max(10, target))
            if level != light.brightness { changes[light.id] = .brightness(level) }
        }
        return await sendShown(changes, keepPower: true, readSince: tappedAt)
    }

    /// Whether the room can't be taken as all off: one of these WiZ or Govee lights says it's on, or one that's
    /// been answering lately couldn't be confirmed off. (One already known not to be answering doesn't hold
    /// Brighter up; a different device answering at a light's address loses that light its proof.)
    private static func anyReadsOn(_ ids: [String], in home: HomeSetup) async -> Bool {
        let bulbs = home.bulbs.filter { ids.contains($0.id) && $0.kind != .plug }
        return await withTaskGroup(of: Bool.self) { group in
            for bulb in bulbs {
                group.addTask {
                    // nil: couldn't be confirmed either way.
                    let on: Bool?
                    if LightLink.isGovee(bulb.id) {
                        // Long enough to outlast one of its Wi-Fi naps (about two seconds).
                        on = await GoveeLink.getPilot(bulb.address, schedule: [0.5, 0.8, 1.0, 1.0])?["state"] as? Bool
                    } else if let recent = WizLink.Recent.reading(bulb.address), recent.mac.map({ WizKey.normalisedMac($0) == bulb.id }) ?? false {
                        on = recent.on
                    } else {
                        let asked = await WizLink.send("getPilot", to: bulb.address, schedule: [0.4, 0.5, 0.6])
                        if let pilot = asked.reply?["result"] as? [String: Any] {
                            if let mac = pilot["mac"] as? String {
                                if WizKey.normalisedMac(mac) == bulb.id {
                                    AddressProof.record(bulb.id, at: bulb.address)
                                    on = pilot["state"] as? Bool
                                } else {
                                    AddressProof.forget(bulb.id)
                                    on = nil
                                }
                            } else {
                                // Some replies leave the hardware address out: trusted only for a light proven there.
                                on = AddressProof.proven(bulb.id, at: bulb.address) ? pilot["state"] as? Bool : nil
                            }
                        } else {
                            on = nil
                        }
                    }
                    return on ?? bulb.reachable
                }
            }
            for await on in group where on { group.cancelAll(); return true }
            return false
        }
    }

    /// The room's Apple Home lights read now, and whether every one of them could be.
    private static func liveShown(_ roomID: String, in home: HomeSetup) async -> ([ShownLight], Bool) {
        #if LUMEN_APP
        guard case .some(let roomName) = shownRoom(roomID, in: home) else { return ([], true) }
        return await HomeHub.shared.liveSnapshot(inRoom: roomName)
        #else
        return ([], true)
        #endif
    }

    private static func sendShown(_ changes: [String: LightChange], keepPower: Bool = false, readSince: Date? = nil) async -> HomeOutcome {
        #if LUMEN_APP
        return await HomeHub.shared.sendShown(changes, keepPower: keepPower, readSince: readSince)
        #else
        return HomeOutcome()
        #endif
    }

    /// Sets a mood's Apple Home lights, and says how it went.
    private static func sendHomeLooks(_ looks: [String: HomeLook]) async -> HomeOutcome {
        #if LUMEN_APP
        if looks.isEmpty { return HomeOutcome() }
        return await HomeHub.shared.applyWhenReady(looks)
        #else
        return HomeOutcome()
        #endif
    }

    /// `tappedAt`: a widget tap's time; a light changed since (in the app, by Siri) is left to that change.
    static func setRoom(_ roomID: String, _ change: LightChange, tappedAt: Date?) async -> Report {
        guard let tappedAt else { return await setRoom(roomID, change) }
        return await $stepping.withValue(true) {
            await $tappedAt.withValue(tappedAt) { await setRoom(roomID, change) }
        }
    }

    static func setRoom(_ roomID: String, _ change: LightChange) async -> Report {
        if !stepping && touchedAt == nil { return await $touchedAt.withValue(Date()) { await setRoom(roomID, change) } }
        let box = Box(Report())
        await changeStore(hasLocalTargets: { home in
            let changes = Dictionary(ids(forRoom: roomID, in: home).map { ($0, change) }, uniquingKeysWith: { a, _ in a })
            return !home.playable(home.withPartners(changes)).isEmpty
        }, targets: { ids(forRoom: roomID, in: $0) }) { home in
            let ids = ids(forRoom: roomID, in: home)
            // Apple Home lights at the same time as the rest (a slow one mustn't hold up the WiZ lights).
            let power: Bool? = { if case .power(let on) = change { return on } else { return nil } }()
            async let shown: HomeOutcome = switchShownLights(roomID, on: power, look: power == nil ? change : nil, in: home)
            let changes = Dictionary(ids.map { ($0, change) }, uniquingKeysWith: { a, _ in a })
            var (updated, report): (HomeSetup, Report)
            if LightControl.tappedAt != nil {
                let (kept, tickets, claimed) = await claimForTap(changes, in: home)
                (updated, report) = await $onlyThese.withValue(kept) { await applyFromWidget(claimed, in: home, tickets: tickets) }
            } else {
                (updated, report) = await applyFromWidget(changes, in: home)
            }
            report.add(await shown)
            box.value = report
            return (updated, report.tickets)
        }
        return box.value
    }

    /// Lumen's count of changes sent to each Apple Home light so far.
    private static func homeActionCounts() async -> [String: Int] {
        #if LUMEN_APP
        return await HomeHub.shared.allActionCounts
        #else
        return [:]
        #endif
    }

    /// Ask just the lights being switched, together. A missed reply leaves that light as it was.
    private static func powerForToggle(_ ids: [String], in home: HomeSetup) async -> HomeSetup {
        guard !ids.isEmpty, !WizLink.offline else { return home }
        #if LUMEN_APP
        let remote = await away
        if remote { await HomeHub.shared.ensureReady() }
        #endif
        let wanted = Set(ids)
        return await withTaskGroup(of: (Int, Bool?).self) { group in
            for (index, bulb) in home.bulbs.enumerated() where wanted.contains(bulb.id) {
                // Some lights still report their old power just after accepting a change.
                if let last = confirmed.value[bulb.id], last.on == bulb.state.on,
                   last.at.duration(to: .now) < .seconds(2) { continue }
                group.addTask {
                    #if LUMEN_APP
                    if remote {
                        let hub = await HomeHub.shared
                        guard let twin = await hub.twin(for: bulb) else { return (index, nil) }
                        return (index, await hub.powerNow(twin.id))
                    }
                    #endif
                    var pilot: [String: Any]?
                    if LightLink.isGovee(bulb.id) {
                        pilot = await GoveeLink.getPilot(bulb.address, schedule: [0.25])
                    } else {
                        pilot = await WizLink.request("getPilot", to: bulb.address, schedule: [0.25])?["result"] as? [String: Any]
                        if let mac = pilot?["mac"] as? String, WizKey.normalisedMac(mac) == bulb.id {
                            AddressProof.record(bulb.id, at: bulb.address)
                        } else {
                            if pilot?["mac"] is String { AddressProof.forget(bulb.id) }
                            pilot = nil
                        }
                    }
                    if let on = pilot?["state"] as? Bool { return (index, on) }
                    #if LUMEN_APP
                    // No answer directly on a Wi-Fi that isn't known to be home (perhaps away, not yet noticed):
                    // ask Apple Home. At home a light that doesn't answer is just left as Lumen last knew it.
                    if await !LightsModel.shared.isHome {
                        let hub = await HomeHub.shared
                        await hub.ensureReady()
                        if let twin = await hub.twin(for: bulb) { return (index, await hub.powerNow(twin.id)) }
                    }
                    #endif
                    return (index, nil)
                }
            }
            var current = home
            for await (index, on) in group {
                if let on { current.bulbs[index].state.on = on }
            }
            return current
        }
    }

    /// For a widget tap: which way a room's switch goes, judged from what the widget shows (any light on,
    /// Apple Home's included, means off), and what to show straight away. Keys as WidgetPending's.
    static func plannedToggle(_ roomID: String) -> (turnOn: Bool, looks: [String: (on: Bool, brightness: Int?)]) {
        let home = HomeStore.loadForWidget()
        let tiles = HomeTileStore.loadForWidget()
        let lights = home.withPartners(ids(forRoom: roomID, in: home))
        let shown: [HomeTile]
        switch shownRoom(roomID, in: home) {
        case .some(nil): shown = tiles.filter(\.withRoom)
        case .some(let name?): shown = tiles.filter { $0.withRoom && $0.room.lowercased() == name.lowercased() }
        case .none: shown = []
        }
        let lit = home.bulbs.contains { lights.contains($0.id) && $0.state.on } || shown.contains(where: \.isOn)
        var looks: [String: (on: Bool, brightness: Int?)] = [:]
        for id in lights { looks[id] = (!lit, nil) }
        for tile in shown { looks["home:" + tile.id] = (!lit, nil) }
        return (!lit, looks)
    }

    /// For a widget tap: what a room's new brightness looks like straight away.
    /// (nil level: a look change that switches them on at the level they had.)
    static func plannedBrightness(_ roomID: String, _ level: Int?) -> [String: (on: Bool, brightness: Int?)] {
        let home = HomeStore.loadForWidget()
        var looks: [String: (on: Bool, brightness: Int?)] = [:]
        for id in home.withPartners(ids(forRoom: roomID, in: home)) {
            guard let bulb = home.bulbs.first(where: { $0.id == id }), bulb.kind.hasBrightness else { continue }
            looks[id] = (true, level.map { max(bulb.lowestBrightness, $0) })
        }
        return looks
    }

    /// For a widget tap: how a mood looks straight away.
    static func plannedMood(_ moodID: String) -> [String: (on: Bool, brightness: Int?)] {
        let home = HomeStore.loadForWidget()
        guard let mood = home.moods.first(where: { $0.id.uuidString == moodID }) else { return [:] }
        var looks: [String: (on: Bool, brightness: Int?)] = [:]
        for (id, look) in mood.settings { looks[id] = (look.on, look.on ? look.brightness : nil) }
        for (id, look) in mood.homeLooks ?? [:] { looks["home:" + id] = (look.on, look.on ? look.brightness : nil) }
        return looks
    }

    /// Switches a room off if any light is on, including those shown from Apple Home.
    @discardableResult
    /// `decided`: the direction a widget already showed (it isn't asked again; the lights aren't read first).
    static func toggleRoom(_ roomID: String, decided: Bool? = nil) async -> (on: Bool, report: Report) {
        if !stepping && touchedAt == nil { return await $touchedAt.withValue(Date()) { await toggleRoom(roomID, decided: decided) } }
        let box = Box((false, Report()))
        await changeStore(hasLocalTargets: { !ids(forRoom: roomID, in: $0).isEmpty }, targets: { ids(forRoom: roomID, in: $0) }) { saved in
            // A widget tap leaves alone a light changed after it (in the app, by Siri or Control Centre), and takes
            // no place in line for it: that would stop the newer change still being resent.
            let ids = ids(forRoom: roomID, in: saved)
            // Each light's place in line is taken before asking it, so a newer change made while it's being
            // asked (All off from the app or another widget) wins, and this tap leaves that light alone.
            let claimed: Set<String>?
            let reserved: [String: Int]
            if LightControl.tappedAt != nil {
                let (kept, tickets, _) = await claimForTap(Dictionary(ids.map { ($0, LightChange.power(true)) }, uniquingKeysWith: { a, _ in a }), in: saved)
                (claimed, reserved) = (kept, tickets)
            } else {
                claimed = nil
                reserved = Dictionary(saved.withPartners(ids).map { ($0, Sequencer.next(for: $0)) }, uniquingKeysWith: { a, _ in a })
            }
            let homeCounts = await homeActionCounts()
            let home = decided == nil ? await powerForToggle(ids, in: saved) : saved
            let turnOn: Bool
            if let decided {
                turnOn = decided
            } else {
                let lit = isOn(roomID: roomID, in: home)
                turnOn = lit ? false : await !shownSnapshot(roomID, in: home).contains(where: \.on)
            }
            // (Every reserved place is passed on, stale ones too: a light overtaken meanwhile is then skipped,
            // never given a fresh place that would let this older tap win.)
            let still = ids.filter { reserved[$0] != nil && Sequencer.latest(for: $0) == reserved[$0] }
            async let shown: HomeOutcome = switchShownLights(roomID, on: turnOn, in: home, unchangedSince: homeCounts)
            var (updated, report) = await $onlyThese.withValue(claimed) {
                await applyFromWidget(Dictionary(still.map { ($0, LightChange.power(turnOn)) }, uniquingKeysWith: { a, _ in a }),
                                      in: home, tickets: reserved)
            }
            report.add(await shown)
            box.value = (turnOn, report)
            return (updated, report.tickets)
        }
        return box.value
    }

    @discardableResult
    /// `tappedAt`: a widget tap's time; a light changed since is left to that change.
    static func applyMood(_ moodID: String, tappedAt: Date?) async -> Report {
        guard let tappedAt else { return await applyMood(moodID) }
        return await $stepping.withValue(true) {
            await $tappedAt.withValue(tappedAt) { await applyMood(moodID) }
        }
    }

    static func applyMood(_ moodID: String) async -> Report {
        if !stepping && touchedAt == nil { return await $touchedAt.withValue(Date()) { await applyMood(moodID) } }
        let box = Box(Report())
        await changeStore(hasLocalTargets: { home in
            guard let mood = home.moods.first(where: { $0.id.uuidString == moodID }) else { return false }
            return home.bulbs.contains { mood.settings[$0.id] != nil }
        }, targets: { home in Array(home.moods.first { $0.id.uuidString == moodID }?.settings.keys ?? [:].keys) }) { home in
            guard let mood = home.moods.first(where: { $0.id.uuidString == moodID }) else { return (home, [:]) }
            let looks = mood.homeLooks ?? [:]
            // Apple Home lights at the same time as the rest (a slow one mustn't hold up the WiZ lights).
            async let homeSent: HomeOutcome = sendHomeLooks(looks)
            let changes = mood.settings.mapValues(\.change)
            var (updated, report): (HomeSetup, Report)
            if LightControl.tappedAt != nil {
                let (kept, tickets, claimed) = await claimForTap(changes, in: home)
                (updated, report) = await $onlyThese.withValue(kept) { await applyFromWidget(claimed, in: home, tickets: tickets) }
            } else {
                (updated, report) = await applyFromWidget(changes, in: home)
            }
            report.add(await homeSent)
            box.value = report
            return (updated, report.tickets)
        }
        return box.value
    }
}

/// When each light was last changed other than by a widget tap's own work (the app, Siri, automations): a widget
/// tap made before that gives way to it.
enum AppTouched {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var at: [String: Date] = [:]
    static func mark<S: Sequence>(_ ids: S) where S.Element == String {
        let now = LightControl.touchedAt ?? Date()
        // Never moved back (an older Siri time mustn't hide a newer app tap).
        lock.lock(); for id in ids { at[id] = max(at[id] ?? .distantPast, now) }; lock.unlock()
    }
    static func changed(_ id: String, since date: Date) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return at[id].map { $0 >= date } ?? false
    }
}

/// Which lights have shown, on the current Wi-Fi, that they're really at their saved address (their own
/// hardware address answered from it). Forgotten when the phone's own address changes (a new network).
enum AddressProof {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var network: String?
    nonisolated(unsafe) private static var proven: [String: String] = [:]
    nonisolated(unsafe) private static var provenAt: [String: Date] = [:]
    /// Proof lasts ten minutes (polls renew it every few seconds while the app is open); after that a light
    /// proves itself again before a change, in case the router has given its address to another device.
    private static let lifetime: TimeInterval = 600

    private static func sync() {
        let now = LocalNetwork.ownAddress()
        if now != network { network = now; proven = [:] }
    }

    static func proven(_ id: String, at address: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        sync()
        guard proven[id] == address, let at = provenAt[id], Date().timeIntervalSince(at) < lifetime else { return false }
        return true
    }

    /// The phone moved to another network: every light proves itself again.
    static func reset() {
        lock.lock(); defer { lock.unlock() }
        proven = [:]
    }

    static func record(_ id: String, at address: String) {
        lock.lock(); defer { lock.unlock() }
        sync()
        proven[id] = address
        provenAt[id] = Date()
    }

    /// Another device answered at this light's address: it must prove itself again before anything is sent.
    static func forget(_ id: String) {
        lock.lock(); defer { lock.unlock() }
        proven[id] = nil
    }
}
