import Foundation
import SwiftUI
import UIKit

/// The app's live view of the home: lights, rooms and moods, kept in step with the real lights.
@MainActor
@Observable
final class LightsModel {
    static let shared = LightsModel()

    private(set) var home: HomeSetup
    private(set) var isSearching = false
    private(set) var lastSearchMessage: String?
    private(set) var hasSearchedOnce = false
    /// Lights found by the automatic search that haven't been named yet.
    private(set) var newLightIDs: [String] = []

    /// Goes up with every change made in the app, so a slow status check can't overwrite a newer tap.
    @ObservationIgnored private var changeCounter = 0
    @ObservationIgnored private var lastAutoSearch = Date.distantPast

    @ObservationIgnored private var pollTask: Task<Void, Never>?
    @ObservationIgnored private var quietUntil = Date.distantPast
    /// Slider values waiting to be sent: light id to (address, message).
    @ObservationIgnored private var pending: [String: (String, [String: Any])] = [:]
    @ObservationIgnored private var flushTask: Task<Void, Never>?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var flashing: Set<String> = []
    @ObservationIgnored private var misses: [String: Int] = [:]

    private init() {
        home = HomeStore.load()
    }

    // MARK: Reading

    var rooms: [Room] { home.rooms }
    var moods: [Mood] { home.moods }
    var bulbs: [Bulb] { home.bulbs }

    func bulbs(in room: Room?) -> [Bulb] { home.bulbs(in: room) }

    func bulb(_ id: String) -> Bulb? { home.bulbs.first { $0.id == id } }

    func bulbs(_ ids: [String]) -> [Bulb] { ids.compactMap(bulb) }

    var anyOn: Bool { home.bulbs.contains { $0.state.on } }

    /// Whether the lights currently look like this mood (brightness within a few per cent).
    func isShowing(_ mood: Mood) -> Bool {
        guard !mood.settings.isEmpty else { return false }
        return mood.settings.allSatisfy { id, wanted in
            guard let now = bulb(id)?.state else { return false }
            if !wanted.on || !now.on { return wanted.on == now.on }
            guard abs(now.brightness - wanted.brightness) <= 5 else { return false }
            switch (now.mode, wanted.mode) {
            case (.white(let a), .white(let b)): return abs(a - b) <= 150
            case (.colour(let r1, let g1, let b1), .colour(let r2, let g2, let b2)):
                return abs(r1 - r2) + abs(g1 - g2) + abs(b1 - b2) <= 30
            case (.scene(let a, _), .scene(let b, _)): return a == b
            default: return false
            }
        }
    }

    // MARK: Keeping in step with the lights

    func appBecameActive() {
        guard !Demo.isDemo else { return }
        let saved = HomeStore.load()
        if saved != home { home = saved }
        startPolling()
        if home.bulbs.isEmpty, !hasSearchedOnce {
            hasSearchedOnce = true
            if Router.shared.sheet == nil { Router.shared.sheet = .findLights }
        } else if Date().timeIntervalSince(lastAutoSearch) > 10 * 60 {
            // Quietly look for new lights a moment after opening, at most every ten minutes.
            lastAutoSearch = Date()
            Task {
                // After the first status check, so it never competes with your first tap.
                try? await Task.sleep(for: .seconds(4))
                await search(quietly: true)
            }
        }
    }

    /// Takes on how lights look after a widget, Control Centre button or shortcut changed them.
    func adoptLightStates(from saved: HomeSetup) {
        changeCounter += 1
        for bulb in saved.bulbs {
            guard let index = home.bulbs.firstIndex(where: { $0.id == bulb.id }) else { continue }
            home.bulbs[index].state = bulb.state
            home.bulbs[index].reachable = bulb.reachable
            home.bulbs[index].address = bulb.address
        }
    }

    func dismissNewLights() { newLightIDs = [] }

    // MARK: Finding lights to add

    /// Lights that answered the last search, in the order they answered.
    private(set) var found: [WizLink.Found] = []
    /// Found lights that aren't in Lumen yet.
    var waiting: [WizLink.Found] { found.filter { light in !home.bulbs.contains { $0.id == light.mac } } }
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    /// The quiet search's finds are only shown as a banner, until you look at them.
    private(set) var hasUnseenFinds = false

    func markFindsSeen() { hasUnseenFinds = false }

    /// Searches the Wi-Fi thoroughly (several rounds, about six seconds), listing each light as it answers.
    /// Lights already in Lumen get their address brought up to date on the way.
    func search(quietly: Bool = false, extraAddress: String? = nil) async {
        if isSearching { return }
        isSearching = true
        lastSearchMessage = nil
        if !quietly { found = [] }
        defer { isSearching = false; hasSearchedOnce = true }
        for await light in WizLink.search(extraAddresses: extraAddress.map { [$0] } ?? []) {
            if let index = home.bulbs.firstIndex(where: { $0.id == light.mac }) {
                home.bulbs[index].address = light.address
                home.bulbs[index].reachable = true
                misses[light.mac] = nil
            }
            if let index = found.firstIndex(where: { $0.mac == light.mac }) { found[index] = light } else { found.append(light) }
        }
        HomeStore.saveInBackground(home)
        if quietly {
            if !waiting.isEmpty {
                hasUnseenFinds = true
                UINotificationFeedbackGenerator().notificationOccurred(.success)
            }
        } else if found.isEmpty {
            lastSearchMessage = "No lights answered."
        }
    }

    /// Adds a found light to Lumen, reading what kind of light it is first.
    func add(_ light: WizLink.Found) async {
        guard !home.bulbs.contains(where: { $0.id == light.mac }) else { return }
        var pilot: [String: Any] = [:]
        for (key, value) in light.pilot { pilot[key] = value.base }
        let details = await WizLink.details(light.address)
        guard !home.bulbs.contains(where: { $0.id == light.mac }) else { return }
        let model = details?.model ?? ""
        home.bulbs.append(Bulb(
            id: light.mac,
            name: LightControl.freshName(in: home),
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
        newLightIDs.append(light.mac)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        HomeStore.saveInBackground(home)
    }

    func addAll() async {
        await withTaskGroup(of: Void.self) { group in
            for light in waiting { group.addTask { await self.add(light) } }
        }
    }

    /// Flashes a found light (not yet added) so you can tell which it is.
    func flash(_ light: WizLink.Found) {
        let temp = Bulb(id: light.mac, name: "", address: light.address, kind: .colour, model: "", minKelvin: 2200,
                        maxKelvin: 6500, roomID: nil, state: LightState(pilot: light.pilot.mapValues { $0.base }), reachable: true, signal: nil)
        identify(temp)
    }

    func appWentToBackground() {
        pollTask?.cancel()
        pollTask = nil
        flushNow()
        saveTask?.cancel()
        HomeStore.save(home)
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshIfQuiet()
                try? await Task.sleep(for: .seconds(4))
            }
        }
    }

    private func refreshIfQuiet() async {
        guard !home.bulbs.isEmpty, Date() > quietUntil, !WizLink.offline, !isSearching else { return }
        let before = home
        let counter = changeCounter
        let refreshed = await LightControl.refresh(before)
        // Ignore the answer if anything was changed meanwhile.
        guard Date() > quietUntil, counter == changeCounter else { return }
        var merged = home
        var visibleChange = false
        for bulb in refreshed.bulbs {
            guard let index = merged.bulbs.firstIndex(where: { $0.id == bulb.id }) else { continue }
            // One missed answer can just be Wi-Fi; only call a light "not responding" after two in a row.
            var reachable = bulb.reachable
            if reachable {
                misses[bulb.id] = nil
            } else {
                misses[bulb.id, default: 0] += 1
                if misses[bulb.id, default: 0] < 2 && merged.bulbs[index].reachable { reachable = true }
            }
            let old = merged.bulbs[index]
            if old.state != bulb.state || old.reachable != reachable || old.address != bulb.address { visibleChange = true }
            merged.bulbs[index].state = bulb.state
            merged.bulbs[index].reachable = reachable
            merged.bulbs[index].address = bulb.address
            merged.bulbs[index].signal = bulb.signal
        }
        if merged != home { home = merged }
        // Saving also refreshes the widgets, so only when something you'd see has changed.
        if visibleChange { HomeStore.saveInBackground(home) }
    }

    func refreshNow() async {
        quietUntil = .distantPast
        await refreshIfQuiet()
    }

    /// Looks for lights on the home Wi-Fi. The first time, iOS asks permission while the search runs,
    /// so if nothing turns up Lumen quietly tries again a few times. A quiet search (on opening the app)
    /// shows nothing unless it finds a new light.
    func findLights(extraAddress: String? = nil, quietly: Bool = false) async {
        if isSearching {
            // One search at a time: wait for the one already running.
            while isSearching { try? await Task.sleep(for: .milliseconds(100)) }
            if extraAddress == nil { return }
        }
        isSearching = true
        if !quietly { lastSearchMessage = nil }
        defer { isSearching = false; hasSearchedOnce = true }

        var added: [String] = []
        var attempts = 0
        repeat {
            let counter = changeCounter
            let (found, newIDs) = await LightControl.findLights(in: home, extraAddresses: extraAddress.map { [$0] } ?? [], rounds: quietly ? 1 : 2)
            merge(found, keepingStatesIfChangedSince: counter)
            added += newIDs
            attempts += 1
            if home.bulbs.isEmpty, attempts < 4 { try? await Task.sleep(for: .seconds(2.5)) }
        } while home.bulbs.isEmpty && attempts < 4 && !quietly

        HomeStore.saveInBackground(home)
        if !added.isEmpty {
            newLightIDs = Array(Set(newLightIDs + added))
            UINotificationFeedbackGenerator().notificationOccurred(.success)
        }
        if quietly { return }
        if let extraAddress, !home.bulbs.contains(where: { $0.address == extraAddress }) {
            lastSearchMessage = "No light answered at \(extraAddress)."
        } else if home.bulbs.isEmpty {
            lastSearchMessage = "No lights found yet."
        } else if added.isEmpty {
            lastSearchMessage = home.bulbs.count == 1 ? "No new lights. Your 1 light is here." : "No new lights. All \(home.bulbs.count) are here."
        } else {
            lastSearchMessage = added.count == 1 ? "Found 1 new light." : "Found \(added.count) new lights."
        }
    }

    /// Takes in a search result without losing anything changed in the app while the search ran
    /// (new rooms, names, or taps).
    private func merge(_ found: HomeSetup, keepingStatesIfChangedSince counter: Int) {
        let tapped = counter != changeCounter
        for bulb in found.bulbs {
            if let index = home.bulbs.firstIndex(where: { $0.id == bulb.id }) {
                home.bulbs[index].address = bulb.address
                home.bulbs[index].reachable = bulb.reachable
                if !tapped { home.bulbs[index].state = bulb.state }
            } else {
                var fresh = bulb
                fresh.name = LightControl.freshName(in: home)
                home.bulbs.append(fresh)
            }
        }
    }

    // MARK: Changing lights

    /// Shows the change straight away and sends it to the lights (used for taps).
    func apply(_ change: LightChange, to ids: [String]) {
        apply(Dictionary(ids.map { ($0, change) }, uniquingKeysWith: { first, _ in first }))
    }

    func apply(_ changes: [String: LightChange]) {
        guard !changes.isEmpty else { return }
        quietUntil = Date().addingTimeInterval(3)
        changeCounter += 1
        for index in home.bulbs.indices {
            if let change = changes[home.bulbs[index].id] {
                home.bulbs[index].state = change.applied(to: home.bulbs[index].state)
            }
        }
        let snapshot = home
        Task {
            let updated = await LightControl.apply(changes, in: snapshot)
            for bulb in updated.bulbs where changes[bulb.id] != nil {
                guard let index = home.bulbs.firstIndex(where: { $0.id == bulb.id }) else { continue }
                home.bulbs[index].reachable = bulb.reachable
                home.bulbs[index].address = bulb.address
            }
            scheduleSave()
        }
    }

    /// While a slider is being dragged: updates the screen and streams the change to the lights.
    func preview(_ change: LightChange, to ids: [String]) {
        quietUntil = Date().addingTimeInterval(3)
        changeCounter += 1
        for index in home.bulbs.indices where ids.contains(home.bulbs[index].id) {
            let bulb = home.bulbs[index]
            let next = change.applied(to: bulb.state)
            home.bulbs[index].state = next
            pending[bulb.id] = (bulb.address, change.params(for: bulb, newState: next))
        }
        if flushTask == nil {
            flushNow()
            // At most one message per light every 50 milliseconds: smooth to watch, without
            // swamping the light (which would make it lag behind your finger).
            flushTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(50))
                guard !Task.isCancelled, let self else { return }
                self.flushTask = nil
                self.flushNow()
            }
        }
    }

    private func flushNow() {
        for (_, (address, params)) in pending { WizLink.fire("setPilot", params: params, to: address) }
        pending.removeAll()
    }

    /// When a slider is let go: makes sure every light got the final value.
    func commit(_ change: LightChange, to ids: [String]) {
        flushTask?.cancel()
        flushTask = nil
        pending.removeAll()
        apply(change, to: ids)
    }

    func toggle(_ ids: [String]) {
        let lights = bulbs(ids)
        let turnOn = !lights.contains { $0.state.on }
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        apply(.power(turnOn), to: ids)
    }

    /// How the lights looked just before All off, so it can be undone for a few seconds.
    private(set) var undoAllOff: [String: LightState]?
    @ObservationIgnored private var undoTask: Task<Void, Never>?

    func allOff() {
        UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
        let lit = home.bulbs.filter(\.state.on)
        undoAllOff = Dictionary(lit.map { ($0.id, $0.state) }, uniquingKeysWith: { first, _ in first })
        apply(.power(false), to: home.bulbs.map(\.id))
        undoTask?.cancel()
        undoTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            self?.undoAllOff = nil
        }
    }

    func undoLastAllOff() {
        guard let saved = undoAllOff else { return }
        undoAllOff = nil
        undoTask?.cancel()
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        apply(saved.mapValues { LightChange.state($0) })
    }

    func applyMood(_ mood: Mood) {
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        apply(mood.settings.mapValues { LightChange.state($0) })
    }

    /// Flashes a light twice so you can tell which one it is.
    func identify(_ bulb: Bulb) {
        guard !flashing.contains(bulb.id) else { return }
        flashing.insert(bulb.id)
        let original = bulb.state
        let address = bulb.address
        let kind = bulb.kind
        let id = bulb.id
        quietUntil = Date().addingTimeInterval(5)
        changeCounter += 1
        Task {
            let bright: [String: Any] = kind.hasWhiteTuning ? ["state": true, "dimming": 100, "temp": 6500] : ["state": true, "dimming": 100]
            for _ in 0..<2 {
                await WizLink.setPilot(bright, on: address)
                try? await Task.sleep(for: .milliseconds(350))
                await WizLink.setPilot(["state": false], on: address)
                try? await Task.sleep(for: .milliseconds(350))
            }
            // Put it back as it was (or as you've set it since).
            let restore = self.bulb(id)?.state ?? original
            await WizLink.setPilot(restore.pilotParams(for: kind), on: address)
            self.flashing.remove(id)
        }
    }

    // MARK: Organising

    private func scheduleSave() {
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self else { return }
            HomeStore.saveInBackground(self.home)
        }
    }

    private func update(_ change: (inout HomeSetup) -> Void) {
        change(&home)
        HomeStore.saveInBackground(home)
    }

    func rename(_ bulb: Bulb, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        update { home in
            if let index = home.bulbs.firstIndex(where: { $0.id == bulb.id }) { home.bulbs[index].name = trimmed }
        }
    }

    func move(_ bulbID: String, to roomID: UUID?) {
        if roomID != nil { newLightIDs.removeAll { $0 == bulbID } }
        update { home in
            if let index = home.bulbs.firstIndex(where: { $0.id == bulbID }) { home.bulbs[index].roomID = roomID }
        }
    }

    func forget(_ bulb: Bulb) {
        newLightIDs.removeAll { $0 == bulb.id }
        misses[bulb.id] = nil
        update { home in
            home.bulbs.removeAll { $0.id == bulb.id }
            for index in home.moods.indices { home.moods[index].settings[bulb.id] = nil }
        }
    }

    @discardableResult
    func addRoom(name: String, symbol: String) -> Room {
        let room = Room(id: UUID(), name: name.trimmingCharacters(in: .whitespacesAndNewlines), symbol: symbol)
        update { $0.rooms.append(room) }
        return room
    }

    func updateRoom(_ room: Room) {
        update { home in
            if let index = home.rooms.firstIndex(where: { $0.id == room.id }) { home.rooms[index] = room }
        }
    }

    func deleteRoom(_ room: Room) {
        update { home in
            home.rooms.removeAll { $0.id == room.id }
            for index in home.bulbs.indices where home.bulbs[index].roomID == room.id { home.bulbs[index].roomID = nil }
        }
    }

    func moveRooms(from source: IndexSet, to destination: Int) {
        update { $0.rooms.move(fromOffsets: source, toOffset: destination) }
    }

    /// Saves how the chosen lights look right now as a mood.
    @discardableResult
    func saveMood(name: String, symbol: String, lightIDs: [String], replacing existing: Mood? = nil) -> Mood {
        var settings: [String: LightState] = [:]
        for bulb in bulbs(lightIDs) { settings[bulb.id] = bulb.state }
        let mood = Mood(id: existing?.id ?? UUID(), name: name.trimmingCharacters(in: .whitespacesAndNewlines), symbol: symbol, settings: settings)
        update { home in
            if let index = home.moods.firstIndex(where: { $0.id == mood.id }) {
                home.moods[index] = mood
            } else {
                home.moods.append(mood)
            }
        }
        return mood
    }

    func renameMood(_ mood: Mood, name: String, symbol: String) {
        update { home in
            if let index = home.moods.firstIndex(where: { $0.id == mood.id }) {
                home.moods[index].name = name
                home.moods[index].symbol = symbol
            }
        }
    }

    func deleteMood(_ mood: Mood) {
        update { $0.moods.removeAll { $0.id == mood.id } }
    }

    func moveMoods(from source: IndexSet, to destination: Int) {
        update { $0.moods.move(fromOffsets: source, toOffset: destination) }
    }

    func addFavourite(_ colour: RGB) {
        update { home in
            home.favouriteColours.removeAll { $0 == colour }
            home.favouriteColours.insert(colour, at: 0)
            if home.favouriteColours.count > 12 { home.favouriteColours.removeLast() }
        }
    }

    func removeFavourite(_ colour: RGB) {
        update { $0.favouriteColours.removeAll { $0 == colour } }
    }

    /// Replaces everything (used by demo mode).
    func replaceHome(_ newHome: HomeSetup) {
        home = newHome
        HomeStore.save(home, refreshWidgets: false)
    }
}
