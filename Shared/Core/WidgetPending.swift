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

    private static func load() -> [String: Look] {
        if let demo { return demo }
        guard let data = SharedVault.read(service: service, account: account),
              let all = try? JSONDecoder().decode([String: Look].self, from: data) else { return [:] }
        return all.filter { $0.value.until > Date() }
    }

    private static func save(_ all: [String: Look]) {
        if demo != nil { demo = all; return }
        guard let data = try? JSONEncoder().encode(all) else { return }
        SharedVault.write(data, service: service, account: account)
    }

    /// Shows these on widgets now. Keys: a light's id, or "home:" + an Apple Home light's id.
    @discardableResult
    static func show(_ looks: [String: (on: Bool, brightness: Int?)]) -> UUID {
        let tap = UUID()
        guard !looks.isEmpty else { return tap }
        lock.lock()
        var all = load()
        let until = Date().addingTimeInterval(15)
        for (id, look) in looks { all[id] = Look(on: look.on, brightness: look.brightness, until: until, tap: tap) }
        save(all)
        lock.unlock()
        WidgetCenter.shared.reloadAllTimelines()
        return tap
    }

    /// The change has gone out: widgets show the real state again.
    static func clear(_ ids: some Sequence<String>, tap: UUID) {
        lock.lock()
        var all = load()
        for id in ids where all[id]?.tap == tap { all[id] = nil }
        save(all)
        lock.unlock()
        HomeStore.refreshSystemSurfaces()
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

    /// Runs a widget's change after the widget has been told to redraw: the tap returns at once, and the
    /// app is given time (up to about 30 s) to finish sending, even though no screen is open.
    static func finishInBackground(clearing ids: [String], tap: UUID, _ work: @escaping @Sendable () async -> Void) async {
        // Asked for before the tap returns, so the app isn't put to sleep before it starts.
        #if LUMEN_APP && canImport(UIKit)
        let token = await MainActor.run { () -> BackgroundToken in
            let token = BackgroundToken()
            token.id = UIApplication.shared.beginBackgroundTask(withName: "Lumen widget") {
                MainActor.assumeIsolated { token.end() }
            }
            return token
        }
        #endif
        // One after another, in the order tapped (a quick second tap must land after the first).
        enqueue { previous in
            Task.detached {
                await previous?.value
                await work()
                clear(ids, tap: tap)
                #if LUMEN_APP && canImport(UIKit)
                await MainActor.run { token.end() }
                #endif
            }
        }
    }

    private static func enqueue(_ make: (Task<Void, Never>?) -> Task<Void, Never>) {
        chainLock.lock()
        last = make(last)
        chainLock.unlock()
    }

    private static let chainLock = NSLock()
    nonisolated(unsafe) private static var last: Task<Void, Never>?

    #if LUMEN_APP && canImport(UIKit)
    @MainActor private final class BackgroundToken {
        var id: UIBackgroundTaskIdentifier = .invalid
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
