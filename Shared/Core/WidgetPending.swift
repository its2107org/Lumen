import Foundation
import WidgetKit
#if LUMEN_APP && canImport(UIKit)
import UIKit
#endif

/// What a widget tap asked for, shown on widgets straight away (before the lights answer), for a few
/// seconds at most. Once the change has gone out, the entries are cleared and widgets show the real
/// outcome (a light that didn't take it goes back to how it was).
enum WidgetPending {
    struct Look: Codable {
        var on: Bool
        var brightness: Int?
        var until: Date
        /// Which tap asked for it (a later tap's entry isn't cleared when an earlier one finishes).
        var tap: UUID?
    }

    private static let service = "lumen.home"
    private static let account = "widgetPending"
    private static let lock = NSLock()
    nonisolated(unsafe) static var demo: [String: Look]?

    private static func load() -> [String: Look] { loadChecked() ?? [:] }

    /// nil if it couldn't be read just now (so a write doesn't wipe other taps' entries).
    private static func loadChecked() -> [String: Look]? {
        if let demo { return demo }
        switch SharedVault.readChecked(service: service, account: account) {
        case .found(let data):
            let all = (try? JSONDecoder().decode([String: Look].self, from: data)) ?? [:]
            return all.filter { $0.value.until > Date() }
        case .missing: return [:]
        case .unavailable: return nil
        }
    }

    private static func save(_ all: [String: Look]) {
        if demo != nil { demo = all; return }
        guard let data = try? JSONEncoder().encode(all) else { return }
        SharedVault.write(data, service: service, account: account)
    }

    typealias Looks = [String: (on: Bool, brightness: Int?)]

    /// How long a tap is shown as asked, and how long its change may wait to be sent (no longer than it's
    /// shown: a change sent after the widget has gone back would surprise).
    static let life: TimeInterval = 15

    /// Writes a tap's looks (already holding `lock`).
    private static func write(_ looks: Looks, tap: UUID) {
        guard !looks.isEmpty, var all = loadChecked() else { return }
        let until = Date().addingTimeInterval(life)
        for (id, look) in looks { all[id] = Look(on: look.on, brightness: look.brightness, until: until, tap: tap) }
        save(all)
    }

    /// The change has gone out (or was dropped): widgets show the real state again.
    /// `expired`: the tap ran out before it finished, so widgets are redrawn even if its entries already lapsed.
    static func clear(_ ids: some Sequence<String>, tap: UUID, expired: Bool = false) {
        lock.lock()
        var removed = false
        if var all = loadChecked() {
            for id in ids where all[id]?.tap == tap { all[id] = nil; removed = true }
            if removed { save(all) }
        }
        lock.unlock()
        if removed || expired { HomeStore.refreshSystemSurfaces() }
    }

    /// When the soonest shown tap runs out, if any is shown.
    static func soonestExpiry() -> Date? { load().values.map(\.until).min() }

    /// When widgets should next be drawn again by themselves: as a shown tap runs out, or in half an hour.
    static func nextRefresh() -> Date {
        let later = Date().addingTimeInterval(30 * 60)
        guard let soonest = load().values.map(\.until).min() else { return later }
        return min(later, soonest.addingTimeInterval(0.5))
    }

    static func apply(to home: inout HomeSetup) {
        let all = load()
        guard !all.isEmpty else { return }
        for index in home.bulbs.indices {
            guard let look = all[home.bulbs[index].id] else { continue }
            home.bulbs[index].state.on = look.on
            if let level = look.brightness { home.bulbs[index].state.brightness = level }
            if look.on { home.bulbs[index].reachable = true }
        }
    }

    static func apply(to tiles: inout [HomeTile]) {
        let all = load()
        guard !all.isEmpty else { return }
        for index in tiles.indices {
            guard let look = all["home:" + tiles[index].id] else { continue }
            tiles[index].isOn = look.on
            if let level = look.brightness, tiles[index].dimmable { tiles[index].brightness = level }
        }
    }

    /// A widget tap: works out what it does from what the widgets show now (a quick second tap starts from
    /// the first one's result), shows that at once, and queues the real change behind any earlier tap's,
    /// all in one step. The tap then returns, and the app is given time to finish sending. If iOS won't
    /// give it that time, the tap waits for the change itself.
    static func tap(_ plan: () -> (looks: Looks, work: @Sendable () async -> Void)?) async {
        guard let queued = enqueue(plan) else { return }
        let (begin, work) = queued
        WidgetCenter.shared.reloadAllTimelines()
        ControlCenter.shared.reloadAllControls()
        #if LUMEN_APP && canImport(UIKit)
        if await begin.value.isInvalid { await work.value }
        #else
        _ = begin
        await work.value
        #endif
    }

    #if LUMEN_APP && canImport(UIKit)
    private typealias Token = BackgroundToken
    #else
    private final class Token: Sendable {}
    #endif

    private static func enqueue(_ plan: () -> (looks: Looks, work: @Sendable () async -> Void)?) -> (Task<Token, Never>, Task<Void, Never>)? {
        chainLock.lock()
        defer { chainLock.unlock() }
        lock.lock()
        guard let planned = plan() else { lock.unlock(); return nil }
        let (looks, job) = planned
        let tap = UUID()
        write(looks, tap: tap)
        lock.unlock()
        let ids = Array(looks.keys)
        // A change still waiting this long after its tap is dropped (the phone may have been asleep).
        let deadline = Date().addingTimeInterval(life)
        #if LUMEN_APP && canImport(UIKit)
        let begin = Task { @MainActor () -> Token in
            let token = BackgroundToken()
            token.id = UIApplication.shared.beginBackgroundTask(withName: "Lumen widget") {
                // Out of time: what was shown goes back to the real state.
                MainActor.assumeIsolated { token.end() }
                clear(ids, tap: tap, expired: true)
            }
            return token
        }
        #else
        let begin = Task { Token() }
        #endif
        // Waits only for earlier taps on the same lights (a slow room never holds up another room).
        var earlier = ids.compactMap { lastByID[$0] }
        if ids.isEmpty, let last { earlier.append(last) }
        let previous = earlier
        let tapTime = Date()
        let work = Task.detached {
            let token = await begin.value
            for task in previous { await task.value }
            // The deadline goes with the job, so it's checked again right before sending (after any queue).
            // Marked as a widget tap's work, with its tap time: its own changes don't count as newer ones, and a
            // light changed after the tap in the app or by Siri is left to that change.
            if Date() < deadline {
                await LightControl.$stepping.withValue(true) {
                    await LightControl.$tappedAt.withValue(tapTime) {
                        await LightControl.$sendBy.withValue(deadline) { await job() }
                    }
                }
            }
            clear(ids, tap: tap, expired: Date() >= deadline)
            #if LUMEN_APP && canImport(UIKit)
            await MainActor.run { token.end() }
            #else
            _ = token
            #endif
        }
        last = work
        for id in ids { lastByID[id] = work }
        return (begin, work)
    }

    private static let chainLock = NSLock()
    nonisolated(unsafe) private static var last: Task<Void, Never>?
    nonisolated(unsafe) private static var lastByID: [String: Task<Void, Never>] = [:]

    /// Waits until every tap so far has been sent (for the self-test, which checks the light afterwards).
    static func finished() async {
        chainLock.lock()
        let tasks = Array(lastByID.values) + (last.map { [$0] } ?? [])
        chainLock.unlock()
        for task in tasks { await task.value }
    }

    #if LUMEN_APP && canImport(UIKit)
    @MainActor final class BackgroundToken {
        var id: UIBackgroundTaskIdentifier = .invalid
        var isInvalid: Bool { id == .invalid }
        func end() {
            guard id != .invalid else { return }
            UIApplication.shared.endBackgroundTask(id)
            id = .invalid
        }
    }
    #endif
}

extension HomeStore {
    /// The saved home with any widget taps still on their way shown as asked.
    static func loadForWidget() -> HomeSetup {
        var home = load()
        WidgetPending.apply(to: &home)
        return home
    }
}

extension HomeTileStore {
    static func loadForWidget() -> [HomeTile] {
        var tiles = load()
        WidgetPending.apply(to: &tiles)
        return tiles
    }
}
