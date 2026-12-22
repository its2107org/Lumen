import AppIntents
import Foundation
import Network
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
    /// Lights with a change on its way that they haven't confirmed yet.
    private(set) var sending: Set<String> = []
    /// Something wrong with the phone's connection rather than with a light.
    enum NetworkProblem: Equatable { case offWiFi, localNetworkBlocked }
    private(set) var networkProblem: NetworkProblem?

    /// How each light last confirmed it looked, while a change to it is unconfirmed. If the light
    /// refuses, the screen goes back to this.
    @ObservationIgnored private var confirmed: [String: LightState] = [:]
    /// Which change each "sending" mark belongs to.
    @ObservationIgnored private var sendingTicket: [String: Int] = [:]
    @ObservationIgnored private var pathMonitor: NWPathMonitor?
    @ObservationIgnored private var onHomeNetwork = true

    /// Goes up with every change made in the app, so a slow status check can't overwrite a newer tap.
    @ObservationIgnored private(set) var changeCounter = 0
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
        if let saved = HomeStore.loadChecked() {
            home = saved
        } else {
            // Couldn't read the saved home (phone still locked after a restart, say): show nothing
            // and save nothing until a later read works.
            home = HomeSetup()
            HomeStore.holdSaves = true
        }
        watchNetwork()
    }


    /// Re-checks every light the moment Wi-Fi changes (e.g. arriving home, or the router restarting).
    private func watchNetwork() {
        guard !Demo.isDemo else { return }
        let monitor = NWPathMonitor()
        monitor.pathUpdateHandler = { path in
            let local = path.status == .satisfied && (path.usesInterfaceType(.wifi) || path.usesInterfaceType(.wiredEthernet))
            // The router(s) the phone goes through: a different one means a different network, even when
            // the phone happens to get the same address there.
            let gateways = path.gateways.map { "\($0)" }.sorted().joined(separator: ",")
            Task { @MainActor in
                let model = LightsModel.shared
                if model.lastGateways == nil {
                    // The first report at launch: nothing has changed yet, so nothing is reset.
                    model.lastGateways = gateways
                } else if gateways != model.lastGateways {
                    model.lastGateways = gateways
                    AddressProof.reset()
                    model.answeredOnThisNetwork = false
                }
                let changed = model.onHomeNetwork != local
                model.onHomeNetwork = local
                if changed || path.status != .satisfied { model.answeredOnThisNetwork = false; model.allMissedInARow = 0 }
                model.updateNetworkProblem()
                if changed && local && model.pollTask != nil {
                    // Give the phone a moment to get its address, then look again.
                    try? await Task.sleep(for: .seconds(1.5))
                    await model.refreshNow()
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "lumen.network.watch", qos: .utility))
        pathMonitor = monitor
    }

    private func updateNetworkProblem() {
        let problem: NetworkProblem?
        if Demo.isDemo || WizLink.offline {
            problem = nil
        } else if !onHomeNetwork {
            problem = .offWiFi
        } else if LinkHealth.looksBlocked {
            problem = .localNetworkBlocked
        } else {
            problem = nil
        }
        if problem != networkProblem { networkProblem = problem }
    }

    /// Away from home, changes go through Apple Home for lights that are also in Apple Home.
    /// At home Lumen always talks to the lights directly and never falls back to Apple Home, however slow a
    /// light is. "Away" means: off Wi-Fi, or on a Wi-Fi where not one light has answered since joining it
    /// (for example the office), after several checks.
    var isAway: Bool {
        Self.routesThroughHome(offWiFi: networkProblem == .offWiFi, answeredHere: answeredOnThisNetwork, missedInARow: allMissedInARow)
    }

    /// The rule, on its own so the self-test can check it: never through Apple Home once a light has
    /// answered on this Wi-Fi, however many checks are missed afterwards.
    nonisolated static func routesThroughHome(offWiFi: Bool, answeredHere: Bool, missedInARow: Int) -> Bool {
        if offWiFi { return true }
        return !answeredHere && missedInARow >= 3
    }
    /// Definitely at home: a light has answered over this Wi-Fi.
    var isHome: Bool { networkProblem == nil && answeredOnThisNetwork }
    /// Status checks in a row (2 seconds apart) where not one light answered.
    @ObservationIgnored private var allMissedInARow = 0
    /// Once any light answers on the current Wi-Fi, this is home until the Wi-Fi changes.
    @ObservationIgnored private var answeredOnThisNetwork = false
    @ObservationIgnored private var lastOwnAddress: String?
    @ObservationIgnored private var lastGateways: String?
    /// Lights whose last look change was replaced before it arrived (see `apply`).
    @ObservationIgnored var needsFullLook: Set<String> = []
    /// The change that marked each light in `needsFullLook` (cleared when that one, or a later one, lands).
    @ObservationIgnored private var lookTicket: [String: Int] = [:]
    /// Until when each light's screen look is kept as sent, whatever a status check says (see `refreshIfQuiet`).
    @ObservationIgnored private var holdLook: [String: Date] = [:]
    /// True while nothing has been changed for a few seconds (for background jobs that mustn't get in the way).
    var isIdle: Bool { Date() > quietUntil && sending.isEmpty && !checkRunning }
    /// While Check my lights runs, status checks and background searches pause so they don't skew its timings.
    @ObservationIgnored var checkRunning = false

    /// The same light in Apple Home, if it's there under the same name.
    private func twin(_ bulb: Bulb) -> HomeHub.Light? {
        // A napping Govee lamp only ever goes through the Apple Home light that is that lamp (linked, and
        // made by Govee), never another light that happens to share its name.
        if LightLink.isGovee(bulb.id) && !isAway { return goveeTwin(bulb) }
        return HomeHub.shared.twin(for: bulb)
    }

    private func goveeTwin(_ bulb: Bulb) -> HomeHub.Light? {
        guard let linked = HomeHub.shared.links[bulb.id], !linked.isEmpty,
              let light = HomeHub.shared.light(linked), light.isGovee, !light.isPlug else { return nil }
        return light
    }

    /// Sends changes through Apple Home and returns the ones it couldn't take.
    /// `takeTicket`: false when the caller (widgets, Siri away) already took this change's ticket.
    private func sendThroughHome(_ changes: [String: LightChange], showOnly: Bool = false, takeTicket: Bool = true) -> [String: LightChange] {
        guard isAway || forceHome || !goveeViaHome.isEmpty, !Demo.isDemo else { return changes }
        // The app's own change through Apple Home counts as newer than any widget tap still queued.
        if !showOnly && !LightControl.stepping && !LightControl.noted { AppTouched.mark(home.playable(home.withPartners(changes)).keys) }
        var rest = changes
        let hub = HomeHub.shared
        for index in home.bulbs.indices {
            let bulb = home.bulbs[index]
            guard isAway || forceHome || goveeViaHome.contains(bulb.id) else { continue }
            guard let change = changes[bulb.id], let twin = twin(bulb) else { continue }
            rest[bulb.id] = nil
            // Apple Home has no WiZ scenes: away, a scene isn't sent and isn't shown as if it were.
            if case .mode(.scene) = change { continue }
            if case .state(let look) = change, look.on, case .scene = look.mode { continue }
            // A Dimmer step only lowers a light that's on, and never switches one on.
            let dimOnly = LightControl.levelOnly != 0
            if dimOnly {
                if case .power(let on) = change {
                    if on { continue }
                } else if !bulb.state.on {
                    continue
                }
            }
            // A change the twin can't make (brightness on one that only switches, colour on a white one)
            // would just switch it on: left alone.
            guard Self.twin(twin, canTake: change) else { continue }
            // Going through Apple Home: any direct resend of an older change to this light stops.
            if takeTicket { _ = Sequencer.next(for: bulb.id) }
            // Switching on a light that owes its look: Apple Home gets the whole look too.
            let owesLook = bulb.state.lookPending == true && !bulb.state.on
            home.bulbs[index].state = change.applied(to: bulb)
            if case .scene = home.bulbs[index].state.mode { home.bulbs[index].state.mode = bulb.state.mode }
            // Apple Home takes a moment to report it back: keep showing what was asked meanwhile.
            holdLook[bulb.id] = Date().addingTimeInterval(6)
            let state = home.bulbs[index].state
            let asLook: Bool = switch change {
            case .mode, .state: true
            case .power, .brightness: owesLook && state.on
            }
            switch change {
            case .power(let on) where !asLook: hub.setPower(twin.id, on: on)
            case .brightness where !asLook: hub.setBrightness(twin.id, state.brightness, switchOn: !dimOnly)
            default:
                guard state.on else { hub.setPower(twin.id, on: false); continue }
                if twin.dimmable { hub.setBrightness(twin.id, state.brightness, switchOn: !dimOnly) }
                else if !dimOnly { hub.setPower(twin.id, on: true) }
                switch state.mode {
                case .white(let kelvin) where twin.warmth: hub.setWarmth(twin.id, kelvin: kelvin)
                case .colour(let red, let green, let blue) where twin.colour:
                    let point = Color.hueSaturation(red: red, green: green, blue: blue)
                    hub.setColour(twin.id, hue: point.hue * 360, saturation: point.saturation * 100)
                default: break
                }
            }
        }
        if rest.count != changes.count && !showOnly { scheduleSave() }
        return rest
    }

    /// Widgets, Control Centre and Siri while away: their change goes through Apple Home as the app's
    /// own would. Returns each light's new look, and which lights couldn't be reached that way.
    /// `force`: send this way even though the phone isn't known to be away (a widget at cold launch whose
    /// lights didn't answer directly and no light has answered on this Wi-Fi yet).
    func applyAway(_ changes: [String: LightChange], force: Bool = false) -> (states: [String: LightState], unreached: Set<String>, twins: [String: String]) {
        updateNetworkProblem()
        // The app's own change through Apple Home counts as newer than any widget tap still queued.
        if !LightControl.stepping && !LightControl.noted { AppTouched.mark(home.playable(home.withPartners(changes)).keys) }
        // A Govee lamp combined with a WiZ bulb isn't pulled in through its partner: it's direct only at home,
        // and it may already have taken this change directly. (Named itself while away, it goes as asked.)
        let expanded = home.playable(home.withPartners(changes)).filter { id, _ in
            (changes[id] != nil || !LightLink.isGovee(id) || isAway) && (LightControl.onlyThese.map { $0.contains(id) } ?? true)
        }
        // Only these lights' earlier Apple Home failures are forgotten (others may be being tracked).
        HomeHub.shared.clearFailures(expanded.keys.compactMap { id in bulb(id).flatMap { twin($0) }?.id })
        if force { forceHome = true }
        let rest = sendThroughHome(expanded, takeTicket: false)
        forceHome = false
        var states: [String: LightState] = [:]
        var twins: [String: String] = [:]
        for id in expanded.keys where rest[id] == nil {
            // A scene isn't sent this way (Apple Home has none): not counted as done (a mood's scene included).
            if case .mode(.scene) = expanded[id] { continue }
            if case .state(let look) = expanded[id], case .scene = look.mode, look.on { continue }
            guard let bulb = bulb(id), let twin = twin(bulb) else { continue }
            if let change = expanded[id], !Self.twin(twin, canTake: change) { continue }
            states[id] = bulb.state
            twins[id] = twin.id
        }
        return (states, Set(expanded.keys).subtracting(states.keys), twins)
    }

    @ObservationIgnored private var forceHome = false

    /// Whether an Apple Home twin can make this change (switching and saved looks always can).
    static func twin(_ twin: HomeHub.Light, canTake change: LightChange) -> Bool {
        switch change {
        case .power: return true
        // A saved look: its colour or white must be one the twin can make (switching off always can).
        case .state(let look):
            guard look.on else { return true }
            switch look.mode {
            case .white: return twin.warmth || !twin.colour
            case .colour: return twin.colour
            case .scene: return false
            }
        case .brightness: return twin.dimmable
        case .mode(.white): return twin.warmth
        case .mode(.colour): return twin.colour
        case .mode(.scene): return false
        }
    }

    /// A room's controls change the Apple Home lights in that room too, the way they change the room's
    /// Wi-Fi lights (a brightness or colour switches an off light on; Apple Home's remembered on/off can
    /// be stale just after launch). Brightness is a level per light, so a room keeps its proportions.
    /// Returns the lights actually sent something (a light that can't do the change, such as brightness on
    /// an on/off-only lamp, is left alone, not switched on at full).
    @discardableResult
    func applyToHomeLights(_ change: LightChange, ids: [String], levels: [String: Int] = [:], keepPower: Bool = false) -> [String] {
        guard !Demo.isDemo, !ids.isEmpty else { return [] }
        let hub = HomeHub.shared
        var sent: [String] = []
        for id in ids {
            guard let light = hub.light(id) else { continue }
            switch change {
            case .power(let on): hub.setPower(id, on: on)
            case .brightness(let level):
                guard light.dimmable else { continue }
                hub.setBrightness(id, levels[id] ?? level, switchOn: !keepPower)
            case .mode(let mode):
                switch mode {
                case .white(let kelvin) where light.warmth: hub.setWarmth(id, kelvin: kelvin)
                case .colour(let red, let green, let blue) where light.colour:
                    let point = Color.hueSaturation(red: red, green: green, blue: blue)
                    hub.setColour(id, hue: point.hue * 360, saturation: point.saturation * 100)
                default: continue
                }
            case .state(let state):
                guard !state.on else { continue }
                hub.setPower(id, on: false)
            }
            sent.append(id)
        }
        return sent
    }

    /// Govee lamps whose Wi-Fi is napping: until they answer again, they're switched through Apple Home
    /// (the only lights ever sent that way at home).
    @ObservationIgnored private(set) var goveeViaHome: Set<String> = []
    /// Off (Ian, 18 Dec: direct only at home). A napping lamp gets more direct tries instead.
    static let goveeFallsBackToHome = false

    /// While away, shows what Apple Home says about lights that are in both.
    private func takeHomeStates(into merged: inout HomeSetup) {
        for index in merged.bulbs.indices {
            guard let twin = twin(merged.bulbs[index]) else { continue }
            // Just changed from here: keep showing it until Apple Home has caught up.
            if let until = holdLook[merged.bulbs[index].id], Date() < until { continue }
            merged.bulbs[index].state.on = twin.isOn
            if twin.dimmable && twin.isOn { merged.bulbs[index].state.brightness = max(merged.bulbs[index].lowestBrightness, twin.brightness); merged.bulbs[index].state.mix = nil }
            // Its colour or white too, so a change made in Apple Home while away shows here.
            if twin.isOn {
                // On in Apple Home: whatever look it owed no longer applies.
                merged.bulbs[index].state.lookPending = nil
                let kind = merged.bulbs[index].kind
                if twin.colour && twin.showsColour && kind.hasColour {
                    let rgb = Color.rgb(hue: twin.hue / 360, saturation: twin.saturation / 100)
                    merged.bulbs[index].state.mode = .colour(red: rgb.red, green: rgb.green, blue: rgb.blue)
                    merged.bulbs[index].state.mix = nil
                } else if twin.warmth, twin.mireds != nil, kind.hasWhiteTuning {
                    merged.bulbs[index].state.mode = .white(kelvin: twin.kelvin)
                    merged.bulbs[index].state.mix = nil
                }
            }
            merged.bulbs[index].reachable = true
            merged.bulbs[index].issue = nil
        }
    }

    /// Lights whose last change was refused because of WiZ's security settings.
    var lightsNeedingPermission: [Bulb] { home.bulbs.filter { $0.issue?.isPermission == true } }

    // MARK: Reading

    var rooms: [Room] { home.rooms }
    var moods: [Mood] { home.moods }
    var bulbs: [Bulb] { home.bulbs }

    func bulbs(in room: Room?) -> [Bulb] { home.bulbs(in: room) }

    func bulb(_ id: String) -> Bulb? { home.bulbs.first { $0.id == id } }

    func bulbs(_ ids: [String]) -> [Bulb] { ids.compactMap(bulb) }

    var anyOn: Bool { home.bulbs.contains { $0.state.on } || (HomeHub.shared.homeOnlyLights + HomeHub.shared.shownPlugs).contains(where: \.isOn) }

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
        // A failed read keeps what's on screen (never swap in an empty home).
        if let saved = HomeStore.loadChecked() {
            HomeStore.holdSaves = false
            if saveTask != nil {
                // A change made here just before is newer than the saved copy: it's saved now instead.
                saveWaitingNow()
            } else if saved != home {
                // Lights being changed here right now keep what's on screen (the saved copy may predate the tap).
                var merged = saved
                for index in merged.bulbs.indices where isBusy(merged.bulbs[index].id) {
                    if let mine = bulb(merged.bulbs[index].id) { merged.bulbs[index].state = mine.state }
                }
                home = merged
            }
        }
        startPolling()
        // Automations that couldn't be read while the phone was locked are read now.
        HomeHub.shared.reloadAutomationsIfHeld()
        identifyUnknown()
        Task {
            // After the first status check has answered (up to 5 s), so it's known this is home and the
            // network search doesn't compete with the first reads.
            await self.waitForFirstAnswer()
            await findGovee()
            // Match any lights still showing twice (it waits until nothing is being changed).
            try? await Task.sleep(for: .seconds(4))
            await HomeMatcher.run()
        }
        if home.bulbs.isEmpty, !hasSearchedOnce {
            hasSearchedOnce = true
            if Router.shared.sheet == nil { Router.shared.sheet = .findLights }
        } else if Date().timeIntervalSince(lastAutoSearch) > 10 * 60 {
            // Quietly look for new lights a moment after opening, at most every ten minutes.
            lastAutoSearch = Date()
            Task {
                // After the first status check, so it never competes with your first tap.
                // Every 2 seconds: keeps the status fresh and the lights' Wi-Fi from dozing off between taps.
                await self.waitForFirstAnswer()
                try? await Task.sleep(for: .seconds(1))
                await search(quietly: true)
            }
        }
    }

    // MARK: Govee lights

    @ObservationIgnored private var lastGoveeScan = Date.distantPast

    /// Looks for Govee lights (with LAN Control on) and adds any new one, named and placed as in Apple Home.
    /// Skipped when every Govee light is already answering, and at most once a minute unless forced.
    /// Looks for a Govee lamp that stopped answering, at most every 20 seconds.
    private func lookForGoveeSoon() {
        guard Date().timeIntervalSince(lastGoveeScan) > 20, !goveeSearching else { return }
        Task { await findGovee(force: true) }
    }
    @ObservationIgnored private var goveeSearching = false

    func findGovee(force: Bool = false) async {
        // On Wi-Fi it keeps looking even when "away" (a router restart can renumber every light, which looks
        // just like being somewhere else); the 60-second gap keeps it light.
        guard !Demo.isDemo, onHomeNetwork, networkProblem != .offWiFi else { return }
        let known = home.bulbs.filter { LightLink.isGovee($0.id) }
        if !force {
            guard Date().timeIntervalSince(lastGoveeScan) > 60 else { return }
            // (Away, "reachable" can come from Apple Home, so it doesn't mean the lamp was found here.)
            if !known.isEmpty && known.allSatisfy(\.reachable) && isHome {
                if nameGoveeFromHome() { HomeStore.saveInBackground(home) }
                return
            }
        }
        guard !goveeSearching else { return }
        goveeSearching = true
        defer { goveeSearching = false }
        lastGoveeScan = Date()
        let found = await GoveeLink.scan(knownAddresses: known.map(\.address))
        var changed = false
        for lamp in found {
            if let index = home.bulbs.firstIndex(where: { $0.id == lamp.id }) {
                if home.bulbs[index].address != lamp.address || !home.bulbs[index].reachable {
                    home.bulbs[index].address = lamp.address
                    home.bulbs[index].reachable = true
                    changed = true
                }
                continue
            }
            // Not sure this is home (someone else's Wi-Fi, or nothing has answered here yet), a lamp never seen
            // before isn't added: it may not be ours. (A first setup with no lights at all still finds it.)
            if !isHome && !home.bulbs.isEmpty { continue }
            let pilot = await GoveeLink.getPilot(lamp.address, schedule: WizLink.patientSchedule)
            home.bulbs.append(Bulb(id: lamp.id, name: "Lamp", address: lamp.address, kind: .lamp, model: lamp.sku,
                                   minKelvin: 2200, maxKelvin: 6500, roomID: nil,
                                   state: pilot.map { LightState(pilot: $0) } ?? .default, reachable: pilot != nil, signal: nil))
            newLightIDs.append(lamp.id)
            changed = true
        }
        // (Linking to Apple Home only at home, where the lamp found is known to be ours.)
        if isHome || home.bulbs.isEmpty, nameGoveeFromHome() { changed = true }
        if changed { HomeStore.saveInBackground(home) }
    }

    /// A Govee light still called "Lamp" takes its name and room from Apple Home, so it shows once and
    /// works away from home through Apple Home.
    @discardableResult
    /// Pairs the Govee light with its Apple Home record (once Apple Home has loaded).
    func linkGoveeToHome() {
        if nameGoveeFromHome() { HomeStore.saveInBackground(home) }
    }

    @discardableResult
    private func nameGoveeFromHome() -> Bool {
        // Only when it's clear which is which: one Govee light in Apple Home and one in Lumen.
        let twins = HomeHub.shared.lights.filter { !$0.isPlug && $0.isGovee }
        let lamps = home.bulbs.indices.filter { LightLink.isGovee(home.bulbs[$0].id) }
        guard twins.count == 1, lamps.count == 1, let twin = twins.first, let index = lamps.first else { return false }
        var changed = false
        if HomeHub.shared.links[home.bulbs[index].id] != twin.id {
            HomeHub.shared.link(home.bulbs[index].id, to: twin.id)
            changed = true
        }
        if home.bulbs[index].name == "Lamp" {
            home.bulbs[index].name = twin.name
            changed = true
        }
        if home.bulbs[index].roomID == nil && !twin.room.isEmpty {
            if let room = home.rooms.first(where: { $0.name.lowercased() == twin.room.lowercased() }) {
                home.bulbs[index].roomID = room.id
            } else {
                let room = Room(id: UUID(), name: twin.room, symbol: HomeMatcher.symbol(for: twin.room))
                home.rooms.append(room)
                home.bulbs[index].roomID = room.id
            }
            changed = true
        }
        newLightIDs.removeAll { $0 == home.bulbs[index].id }
        return changed
    }

    /// Takes on how lights look after a widget, Control Centre button or shortcut changed them.
    /// `newer`: lights whose saved state comes from a change made after any of the app's own (a widget or
    /// Siri just now): shown even while the app holds its own older look on screen.
    func adoptLightStates(from saved: HomeSetup, newer: Set<String> = []) {
        changeCounter += 1
        for bulb in saved.bulbs {
            guard let index = home.bulbs.firstIndex(where: { $0.id == bulb.id }) else { continue }
            if newer.contains(bulb.id) {
                holdLook[bulb.id] = nil
                confirmed[bulb.id] = nil
            }
            // A light changed here a moment ago keeps all of that (the widget's or Siri's copy may be older).
            if isBusy(bulb.id) && !newer.contains(bulb.id) { continue }
            home.bulbs[index].state = bulb.state
            home.bulbs[index].reachable = bulb.reachable
            home.bulbs[index].address = bulb.address
            home.bulbs[index].issue = bulb.issue
            home.bulbs[index].lowFloor = bulb.lowFloor
        }
    }

    /// Being changed here: still being sent, or just changed (its look is held while it settles).
    private func isBusy(_ id: String) -> Bool {
        sending.contains(id) || LightControl.Verifying.contains(id) || (holdLook[id].map { $0 > Date() } ?? false)
    }

    func dismissNewLights() { newLightIDs = [] }

    /// Brings addresses up to date from a search (lights are matched by hardware address).
    func takeAddresses(from found: [WizLink.Found]) {
        var changed = false
        for light in found {
            guard let index = home.bulbs.firstIndex(where: { $0.id == light.mac }) else { continue }
            if home.bulbs[index].address != light.address { home.bulbs[index].address = light.address; changed = true }
            if !home.bulbs[index].reachable { home.bulbs[index].reachable = true; changed = true }
            misses[light.mac] = nil
        }
        if changed { HomeStore.saveInBackground(home) }
    }

    /// Takes on what "Check my lights" learned: the real model and firmware, and each light's status.
    func takeCheckResults(_ results: [LightCheck.LightResult]) {
        for result in results {
            guard let index = home.bulbs.firstIndex(where: { $0.id == result.id }), let verdict = result.verdict else { continue }
            if !result.model.isEmpty {
                home.bulbs[index].model = result.model
                // What the light can do follows its model (a light first saved without one was taken for colour).
                if !LightLink.isGovee(result.id), !result.model.isEmpty {
                    // (A model name Lumen doesn't recognise never takes away what a light could already do.)
                    let kind = LightKind(moduleName: result.model)
                    if kind != .unknown || home.bulbs[index].kind == .unknown { home.bulbs[index].kind = kind }
                }
            }
            switch verdict {
            case .works, .slow, .worksWithKey:
                home.bulbs[index].issue = nil
                home.bulbs[index].reachable = true
            case .needsPermission:
                home.bulbs[index].issue = LightIssue(kind: .needsPermission, code: -32602)
                home.bulbs[index].reachable = true
            case .keyRejected:
                home.bulbs[index].issue = LightIssue(kind: .keyRejected, code: -32605)
                home.bulbs[index].reachable = true
            case .refused(let code):
                home.bulbs[index].issue = LightIssue(kind: .refused, code: code)
                home.bulbs[index].reachable = true
            case .notReachable, .wrongLight:
                home.bulbs[index].issue = .noAnswer
                home.bulbs[index].reachable = false
            }
        }
        HomeStore.saveInBackground(home)
    }

    /// Sets how long the lights take to fade on and off (WiZ's default is half a second).
    /// Returns how many lights took the new setting.
    func setFade(milliseconds: Int) async -> (done: Int, total: Int) {
        let lights = home.bulbs.filter { !LightLink.isGovee($0.id) }
        let done = await withTaskGroup(of: Bool.self) { group in
            for bulb in lights {
                group.addTask {
                    let params: [String: Any] = ["fadeIn": milliseconds, "fadeOut": milliseconds]
                    guard await WizLink.send("setUserConfig", params: params, to: bulb.address, schedule: WizLink.patientSchedule).succeeded else { return false }
                    let user = await WizLink.request("getUserConfig", to: bulb.address, schedule: WizLink.patientSchedule)?["result"] as? [String: Any]
                    return (user?["fadeOut"] as? Int) == milliseconds
                }
            }
            var count = 0
            for await ok in group where ok { count += 1 }
            return count
        }
        return (done, lights.count)
    }

    /// After a WiZ key is added or removed: clear the permission problems so the next tap tries again.
    func keyChanged() {
        WizKey.reload()
        for index in home.bulbs.indices where home.bulbs[index].issue?.isPermission == true { home.bulbs[index].issue = nil }
        HomeStore.saveInBackground(home)
    }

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
        if isSearching || (quietly && (relocating || checkRunning)) { return }
        isSearching = true
        // A full search also finds lights that moved, so the separate look-for-missing waits its turn.
        lastRelocate = Date()
        lastSearchMessage = nil
        if !quietly { found = [] }
        defer { isSearching = false; hasSearchedOnce = true }
        Task { await findGovee(force: !quietly) }
        let known = home.bulbs.map(\.address) + (extraAddress.map { [$0] } ?? [])
        for await light in WizLink.search(extraAddresses: known, minimumDuration: quietly ? 6 : 24) {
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

    /// Lights added before they said what they are (no model): asked again, so a plug is known as one
    /// (and never flashed). Once per launch per light.
    @ObservationIgnored private var askedWhatItIs: Set<String> = []
    private func identifyUnknown() {
        let unknown = home.bulbs.filter { $0.model.isEmpty && !LightLink.isGovee($0.id) && !askedWhatItIs.contains($0.id) }
        guard !unknown.isEmpty else { return }
        askedWhatItIs.formUnion(unknown.map(\.id))
        Task {
            for bulb in unknown {
                guard let system = await WizLink.request("getSystemConfig", to: bulb.address)?["result"] as? [String: Any],
                      let mac = system["mac"] as? String, WizKey.normalisedMac(mac) == bulb.id,
                      let model = system["moduleName"] as? String, !model.isEmpty,
                      let index = home.bulbs.firstIndex(where: { $0.id == bulb.id }), home.bulbs[index].model.isEmpty else {
                    askedWhatItIs.remove(bulb.id)
                    continue
                }
                home.bulbs[index].model = model
                home.bulbs[index].kind = LightKind(moduleName: model)
                scheduleSave()
            }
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
            kind: model.isEmpty ? .unknown : LightKind(moduleName: model),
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
        // A plug isn't flashed (that would switch whatever is plugged in): it's asked what it is first.
        guard !Self.looksLikePlug(light) else { return }
        Task {
            // Only flashed once it says it's a WiZ light (colour, white or dimmable bulb) from the same
            // hardware address: no answer, or anything else (a plug, an unknown device), isn't touched.
            guard let system = await WizLink.request("getSystemConfig", to: light.address)?["result"] as? [String: Any],
                  let mac = system["mac"] as? String, WizKey.normalisedMac(mac) == light.mac,
                  let model = system["moduleName"] as? String, Self.isKnownLight(model) else { return }
            self.flashChecked(light, model: model)
        }
    }

    static func isKnownLight(_ moduleName: String) -> Bool { Bulb.isKnownLight(moduleName) }

    private func flashChecked(_ light: WizLink.Found, model: String) {
        let temp = Bulb(id: light.mac, name: "", address: light.address, kind: LightKind(moduleName: model), model: model, minKelvin: 2200,
                        maxKelvin: 6500, roomID: nil, state: LightState(pilot: light.pilot.mapValues { $0.base }), reachable: true, signal: nil)
        identify(temp)
    }

    /// A light already known to be a plug (one not yet added is asked what it is when Flash is tapped).
    static func looksLikePlug(_ light: WizLink.Found) -> Bool {
        LightsModel.shared.bulb(light.mac)?.kind == .plug
    }

    func appWentToBackground() {
        // On the Mac (the hub) the status check keeps going: it's what keeps the lights awake.
        if !Self.isHub {
            pollTask?.cancel()
            pollTask = nil
        }
        flushNow()
        dragSuperseded.removeAll()
        saveTask?.cancel()
        saveTask = nil
        HomeStore.save(home)
    }

    #if targetEnvironment(macCatalyst)
    static let isHub = true
    #else
    static let isHub = false
    #endif

    @ObservationIgnored private var hubActivity: NSObjectProtocol?
    @ObservationIgnored private var lastKeyTry = Date()

    /// The Mac mini hub: listens for changes from phones and keeps the lights awake with the regular status check.
    func runHub() async {
        guard Self.isHub, !Demo.isDemo else { return }
        HubLink.ensureKey()
        // Stops macOS from napping a window-less Lumen (which would slow the hub and the keep-awake checks).
        hubActivity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                                                            reason: "Lumen light hub")
        ensurePolling()
        while !Task.isCancelled {
            // If the port couldn't be opened (e.g. just after waking), keep trying.
            HubService.shared.start()
            // Only lights answering at their address right now (each answer is checked against the light's
            // hardware address), so a light whose old address another device has taken is never driven.
            HubService.shared.update(lights: home.bulbs.filter { !$0.kind.switchOnly && $0.reachable }.map { (id: $0.id, address: $0.address) })
            if HubLink.key == nil, Date().timeIntervalSince(lastKeyTry) > 60 { lastKeyTry = Date(); HubLink.ensureKey() }
            try? await Task.sleep(for: .seconds(1))
        }
    }

    /// Waits until a light has answered on this Wi-Fi (at most 5 seconds).
    private func waitForFirstAnswer() async {
        for _ in 0..<20 where !answeredOnThisNetwork { try? await Task.sleep(for: .milliseconds(250)) }
    }

    /// Makes sure the every-2-seconds status check is running (the app can open already active, in which
    /// case "became active" never fires).
    func ensurePolling() {
        guard !Demo.isDemo, pollTask == nil else { return }
        startPolling()
    }

    private func startPolling() {
        pollTask?.cancel()
        pollTask = Task { [weak self] in
            while !Task.isCancelled {
                let busy = await self?.refreshIfQuiet() ?? false
                // Every 2 seconds: keeps the status fresh and the lights' Wi-Fi from dozing off between taps.
                // (An earlier check still finishing, as just after opening: looked at again in a moment.)
                try? await Task.sleep(for: .milliseconds(busy ? 250 : 2000))
            }
        }
    }

    /// Lights the hub has been told to stop resending to during the current drag (cleared when it ends).
    @ObservationIgnored private var dragSuperseded: Set<String> = []
    @ObservationIgnored private var relocating = false
    @ObservationIgnored private var refreshing = false
    @ObservationIgnored private var lastRelocate = Date.distantPast

    /// Looks for lights that didn't answer at their usual address (at most every 30 seconds).
    /// How long to wait between searches for missing lights. A light switched off at the wall won't turn
    /// up, so each search that finds nothing doubles the wait (up to 5 minutes); a newly missing light
    /// starts it again at 30 seconds.
    @ObservationIgnored private var relocateGap: TimeInterval = 30
    @ObservationIgnored private var relocateMissing: Set<String> = []

    private func relocateSoon() {
        let missing = Set(home.bulbs.filter { !$0.reachable && !LightLink.isGovee($0.id) }.map(\.id))
        if !missing.isSubset(of: relocateMissing) { relocateGap = 30 }
        relocateMissing = missing
        // (Also when "away" but on Wi-Fi: every light renumbered by a router restart looks the same as being
        // elsewhere; the growing gap keeps it light at the office.)
        guard !relocating, !isSearching, !checkRunning, onHomeNetwork, networkProblem != .offWiFi,
              Date().timeIntervalSince(lastRelocate) > relocateGap else { return }
        relocating = true
        lastRelocate = Date()
        Task {
            defer { relocating = false }
            let start = home
            let moved = await LightControl.relocate(start)
            var changed = false
            for bulb in moved.bulbs {
                // Only lights this search actually found somewhere new.
                guard let old = start.bulbs.first(where: { $0.id == bulb.id }), old.address != bulb.address,
                      let index = home.bulbs.firstIndex(where: { $0.id == bulb.id }),
                      home.bulbs[index].address == old.address else { continue }
                home.bulbs[index].address = bulb.address
                changed = true
            }
            relocateGap = changed ? 30 : min(relocateGap * 2, 300)
            // A normal status check, which waits for any drag or change in progress.
            if changed { HomeStore.saveInBackground(home); await refreshIfQuiet() }
        }
    }

    /// Lights already repaired (once each per launch, so a light that keeps reading this way can't loop).
    @ObservationIgnored private var lowRepaired: Set<String> = []
    @ObservationIgnored private var lowRepairs: [String: LightChange] = [:]
    /// Tries per light (at most 3 per launch); a light counts as repaired once it says yes.
    @ObservationIgnored private var lowRepairTries: [String: Int] = [:]

    /// A colour bulb saved below 10% that reads as the previous version left it: on, dimmer at 10, a
    /// colour-and-white mix no stronger than the saved level allows.
    private func needsLowRepair(saved: Bulb, read: Bulb) -> Bool {
        guard saved.kind == .colour, (lowRepairTries[saved.id] ?? 0) < 3, !lowRepaired.contains(saved.id), read.state.on,
              saved.state.brightness < 10, saved.lowestBrightness < 10, read.state.brightness == 10,
              let mix = read.state.mix, mix.count == 5 else { return false }
        if case .scene = saved.state.mode { return false }
        if case .scene = read.state.mode { return false }
        return Double(mix.max() ?? 255) <= 255 * Double(saved.state.brightness) / 10 + 3
    }

    /// A light answered during a status check that began on `address` (and router `gateways`): this Wi-Fi is home.
    private func firstAnswer(address: String, gateways: String?) {
        guard !answeredOnThisNetwork, LocalNetwork.ownAddress() == address, gateways == nil || lastGateways == gateways else { return }
        if lastOwnAddress != address { lastOwnAddress = address }
        answeredOnThisNetwork = true
        allMissedInARow = 0
        updateNetworkProblem()
    }

    /// Returns true when it didn't run because an earlier check is still going.
    @discardableResult
    private func refreshIfQuiet() async -> Bool {
        // Keeps going during a search: a search can take 20 seconds, and the screen must show the truth sooner.
        // Opened before the saved home could be read (e.g. at login): keep trying until it can.
        if HomeStore.holdSaves, let saved = HomeStore.loadChecked() {
            HomeStore.holdSaves = false
            if saved != home { home = saved }
        }
        if refreshing { return true }
        guard !home.bulbs.isEmpty, Date() > quietUntil, !WizLink.offline, !checkRunning else { return false }
        refreshing = true
        defer { refreshing = false }
        let before = home
        let counter = changeCounter
        // Quick reads only; looking for a light that moved address happens separately, so the lights that
        // did answer show straight away.
        // The first light to answer marks this Wi-Fi as home straight away (not after the slowest one).
        // Only counted when the phone is still on the same Wi-Fi (same own address and router) as when the
        // check started, so a late reply from the last network can't mark a new one as home.
        let startAddress = LocalNetwork.ownAddress()
        let startGateways = lastGateways
        var onAnswer: (@Sendable () -> Void)?
        if !answeredOnThisNetwork, let startAddress {
            onAnswer = { [weak self] in
                Task { @MainActor () -> Void in self?.firstAnswer(address: startAddress, gateways: startGateways) }
            }
        }
        let refreshed = await LightControl.refresh(before, allowSearch: false, onAnswer: onAnswer)
        if refreshed.bulbs.contains(where: { !$0.reachable && !LightLink.isGovee($0.id) }) {
            relocateSoon()
        } else {
            // All found: the next light to go missing is looked for promptly.
            relocateMissing = []
            relocateGap = 30
        }
        // Ignore the answer if anything was changed meanwhile.
        guard Date() > quietUntil, counter == changeCounter else { return false }
        var merged = home
        var visibleChange = false
        let missedAll = !refreshed.bulbs.isEmpty && refreshed.bulbs.allSatisfy { !$0.reachable }
        // A different Wi-Fi (the phone's own address changed) starts afresh.
        let address = LocalNetwork.ownAddress()
        if address != lastOwnAddress { lastOwnAddress = address; answeredOnThisNetwork = false; allMissedInARow = 0 }
        allMissedInARow = missedAll ? allMissedInARow + 1 : 0
        if !missedAll { answeredOnThisNetwork = true }
        updateNetworkProblem()
        for bulb in refreshed.bulbs {
            guard let index = merged.bulbs.firstIndex(where: { $0.id == bulb.id }) else { continue }
            // A light with a change on its way keeps showing that change.
            // Still being sent, or its yes still being checked: the check decides what's shown.
            if sending.contains(bulb.id) || LightControl.Verifying.contains(bulb.id) { continue }
            // Real WiZ lights can report their old look for a few seconds after saying yes to a change, so
            // for a while after a change the screen keeps what was sent (only reachability is updated).
            if let until = holdLook[bulb.id], Date() < until {
                if !merged.bulbs[index].reachable && bulb.reachable { merged.bulbs[index].reachable = true; visibleChange = true }
                continue
            }
            // A missed answer or two can just be Wi-Fi; only call a light "not responding" after three in a row.
            // A Govee lamp's Wi-Fi dozes, so it gets longer (about 12 seconds), and Lumen goes looking for it
            // (it may also have moved address).
            var reachable = bulb.reachable
            if reachable {
                misses[bulb.id] = nil
            } else {
                misses[bulb.id, default: 0] += 1
                let govee = LightLink.isGovee(bulb.id)
                // A light that drops a lot of what it's sent (some bulbs lose a quarter) gets three checks.
                let allowed = govee ? 6 : LossyLights.answersLate(bulb.address) ? 4 : 3
                if misses[bulb.id, default: 0] < allowed && merged.bulbs[index].reachable { reachable = true }
                if govee { lookForGoveeSoon() }
            }
            if LightLink.isGovee(bulb.id) {
                if bulb.reachable {
                    goveeViaHome.remove(bulb.id)
                } else if !reachable, Self.goveeFallsBackToHome, let twin = goveeTwin(merged.bulbs[index]) {
                    // Napping on Wi-Fi: show and switch it through Apple Home until it answers again.
                    goveeViaHome.insert(bulb.id)
                    if merged.bulbs[index].state.on != twin.isOn || !merged.bulbs[index].reachable { visibleChange = true }
                    merged.bulbs[index].state.on = twin.isOn
                    if twin.dimmable && twin.isOn { merged.bulbs[index].state.brightness = max(1, twin.brightness) }
                    merged.bulbs[index].reachable = true
                    merged.bulbs[index].issue = nil
                    continue
                }
            }
            if needsLowRepair(saved: merged.bulbs[index], read: bulb) {
                // Set below 10% by the previous version (dimmer 10, channels turned down): sent its saved
                // look again the new way instead of taking the turned-down channels as its colour.
                // (Also a light switched on from outside Lumen: it's on now, with its saved look.)
                lowRepairTries[bulb.id, default: 0] += 1
                var look = merged.bulbs[index].state
                look.on = true
                lowRepairs[bulb.id] = .state(look)
                continue
            }
            let old = merged.bulbs[index]
            if old.state != bulb.state || old.reachable != reachable || old.address != bulb.address { visibleChange = true }
            merged.bulbs[index].state = bulb.state
            merged.bulbs[index].reachable = reachable
            // (The address isn't copied: a status check never changes it, and a light found at a new address
            // meanwhile must keep it.)
            // Signal strength wobbles every check; only a real change is copied (each copy redraws the screen).
            if let new = bulb.signal, abs(new - (merged.bulbs[index].signal ?? -999)) >= 6 { merged.bulbs[index].signal = new }
            if reachable && merged.bulbs[index].issue?.kind == .noAnswer { merged.bulbs[index].issue = nil; visibleChange = true }
        }
        if isAway { takeHomeStates(into: &merged); visibleChange = visibleChange || merged != home }
        if !lowRepairs.isEmpty {
            let repairs = lowRepairs
            lowRepairs = [:]
            Task { @MainActor in self.apply(repairs) }
        }
        if merged != home { home = merged }
        // Saving also refreshes the widgets, so only when something you'd see has changed.
        if visibleChange { HomeStore.saveInBackground(home) }
        return false
    }

    func refreshNow() async {
        // Wait for a check already running, so this one really reads the lights now.
        while refreshing && !Task.isCancelled { try? await Task.sleep(for: .milliseconds(50)) }
        guard !Task.isCancelled else { return }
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
        Task { await findGovee(force: !quietly) }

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
        // Bulbs combined into one light always get the same change.
        var changes = sendThroughHome(home.playable(home.withPartners(changes)))
        guard !changes.isEmpty else { return }
        // A light that's off owing its look gets the whole look with whatever switches it on, and keeps
        // owing it until a change carrying it is confirmed (the mark below is cleared only then).
        for (id, change) in changes where change != .power(false) && bulb(id)?.state.lookPending == true { needsFullLook.insert(id) }
        // A light whose last brightness or colour change never reached it (a newer tap replaced it in
        // flight) gets its whole look when switched on, not just "on", so it can't come back as it was before.
        // The same goes for a brightness change straight after a colour one (dragging right after picking
        // a colour): it carries the whole look, so the colour isn't lost.
        for (id, change) in changes where needsFullLook.contains(id) && change != .power(false) {
            if case .state = change { needsFullLook.remove(id); continue }
            if let bulb = bulb(id) {
                var look = change.applied(to: bulb)
                look.on = true
                changes[id] = .state(look)
            }
            needsFullLook.remove(id)
        }
        // Noted as an outside change at the tap itself, before any place in line is taken, so a widget tap made
        // after it isn't mistaken for an older one, and one made before it sees it when claiming its lights.
        AppTouched.mark(changes.keys)
        quietUntil = Date().addingTimeInterval(3)
        changeCounter += 1
        dragSuperseded.subtract(changes.keys)
        var tickets: [String: Int] = [:]
        var intended: [String: LightState] = [:]
        // What's sent is worked out from how each light was before this change.
        let snapshot = home
        for index in home.bulbs.indices {
            let bulb = home.bulbs[index]
            guard let change = changes[bulb.id] else { continue }
            if confirmed[bulb.id] == nil { confirmed[bulb.id] = bulb.state }
            let next = change.applied(to: bulb)
            home.bulbs[index].state = next
            intended[bulb.id] = next
            let ticket = Sequencer.next(for: bulb.id)
            tickets[bulb.id] = ticket
            sendingTicket[bulb.id] = ticket
            sending.insert(bulb.id)
            // A look change is marked straight away, until the light confirms it: a quick brightness change
            // after it (before it lands) then carries the whole look, so the colour can't be lost.
            switch change {
            case .mode, .state: needsFullLook.insert(bulb.id); lookTicket[bulb.id] = ticket
            default: break
            }
        }
        let frozen = tickets
        let wanted = intended
        // How each light really was before (not a drag's look shown meanwhile), for a refusal to go back to.
        let pre = confirmed.filter { changes[$0.key] != nil }
        Task {
            let (updated, _) = await LightControl.$noted.withValue(true) { await LightControl.applyReporting(changes, in: snapshot, patient: true, tickets: frozen, baseline: pre) { id, result in
                Task { @MainActor in
                    if case .superseded = result, let change = changes[id], !change.isPowerOnly {
                        LightsModel.shared.needsFullLook.insert(id)
                    }
                    LightsModel.shared.settle(id, result, ticket: frozen[id] ?? -1, intended: wanted[id],
                                              before: pre[id] ?? snapshot.bulbs.first { $0.id == id }?.state, change: changes[id])
                }
            } }
            for bulb in updated.bulbs where changes[bulb.id] != nil {
                // A light that refused below 10% keeps that floor, and shows the 10% it went to.
                if bulb.lowFloor != nil, let index = home.bulbs.firstIndex(where: { $0.id == bulb.id }), home.bulbs[index].lowFloor == nil {
                    home.bulbs[index].lowFloor = bulb.lowFloor
                    if home.bulbs[index].state.brightness < bulb.lowestBrightness { home.bulbs[index].state.brightness = bulb.lowestBrightness }
                }
                // Only a light this change found somewhere new, and only if nothing else has moved it since.
                guard let index = home.bulbs.firstIndex(where: { $0.id == bulb.id }),
                      let started = snapshot.bulbs.first(where: { $0.id == bulb.id })?.address,
                      bulb.address != started, home.bulbs[index].address == started else { continue }
                home.bulbs[index].address = bulb.address
            }
            scheduleSave()
        }
    }

    /// Records how a change went for one light. Only the newest change to a light gets to update
    /// what's shown, so a slow answer to an older tap can never undo a newer one.
    private func settle(_ id: String, _ result: LightControl.LightResult, ticket: Int, intended: LightState?, before original: LightState? = nil,
                        change: LightChange? = nil) {
        guard let index = home.bulbs.firstIndex(where: { $0.id == id }) else { return }
        let latest = Sequencer.isCurrent(ticket, for: id)
        // The "sending" mark goes once the change it belongs to is settled, whichever way.
        if sendingTicket[id] == ticket {
            sendingTicket[id] = nil
            sending.remove(id)
        }
        switch result {
        case .done:
            if lowRepairTries[id] != nil { lowRepaired.insert(id) }
            // The whole look has landed (only the change that carried it clears the mark; switching off doesn't).
            if let marked = lookTicket[id], ticket == marked { needsFullLook.remove(id); lookTicket[id] = nil }
            if latest {
                holdLook[id] = Date().addingTimeInterval(6)
                confirmed[id] = nil
                home.bulbs[index].issue = nil
                home.bulbs[index].reachable = true
            } else if let intended {
                // An older change landed; a newer one is still on its way. If that one fails, go back to this.
                confirmed[id] = intended
            }
        case .refused(let issue):
            guard latest else { return }
            // It said no, so it still looks as it did (and the next reading shows it, not held for 6 s).
            // (A refusal of the double-check's second try comes after the first yes cleared that: the look
            // from before this change is used, so the screen goes back at once.)
            if let before = confirmed[id] ?? original { home.bulbs[index].state = before }
            holdLook[id] = nil
            confirmed[id] = nil
            home.bulbs[index].issue = issue
            home.bulbs[index].reachable = true
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
        case .noAnswer:
            guard latest else { return }
            // It never said yes. The screen mustn't claim it did: it's asked how it really looks, and shows
            // that; if it doesn't answer that either, it goes back to how it was, marked as not responding.
            let fallback = confirmed[id] ?? original
            confirmed[id] = nil
            // Whatever it missed, the next change carries the whole look.
            needsFullLook.insert(id)
            holdLook[id] = nil
            home.bulbs[index].issue = .noAnswer
            home.bulbs[index].reachable = false
            if let fallback { home.bulbs[index].state = fallback }
            let bulb = home.bulbs[index]
            Task { [weak self] in
                guard let pilot = await LightLink.getPilot(id: bulb.id, address: bulb.address),
                      (pilot["mac"] as? String).map({ WizKey.normalisedMac($0) == bulb.id }) ?? true else { return }
                await MainActor.run {
                    guard let self, Sequencer.isCurrent(ticket, for: id),
                          let index = self.home.bulbs.firstIndex(where: { $0.id == id }) else { return }
                    let now = LightState(pilot: pilot, fallback: self.home.bulbs[index].state)
                    self.home.bulbs[index].state = now
                    // It answered: it's there, and the screen shows how it really is (the change it missed, or one
                    // made some other way meanwhile). Unless it's showing what was asked, that's said on its tile.
                    self.home.bulbs[index].reachable = true
                    // Judged on what was changed (a power-on isn't faulted for a brightness Lumen had wrong).
                    let asAsked = intended.map { LightControl.matches(now, $0, change: change ?? .state($0), kind: bulb.kind) } ?? false
                    self.home.bulbs[index].issue = asAsked ? nil : .didntChange
                    if !asAsked { UINotificationFeedbackGenerator().notificationOccurred(.warning) }
                    self.scheduleSave()
                }
            }
        case .changedElsewhere(let seen):
            guard latest else { return }
            // It took the change, then was changed some other way: shown as it is now, nothing wrong.
            confirmed[id] = nil
            holdLook[id] = nil
            home.bulbs[index].state = seen
            home.bulbs[index].issue = nil
            home.bulbs[index].reachable = true
        case .superseded:
            break
        }
        scheduleSave()
    }

    /// While a slider is being dragged: updates the screen and streams the change to the lights.
    func preview(_ change: LightChange, to ids: [String]) {
        preview(Dictionary(ids.map { ($0, change) }, uniquingKeysWith: { a, _ in a }))
    }

    /// A room's slider at `level`, when its lights started at `startLevels` (lit lights) and the slider at
    /// `lead` (the brightest). Down: each keeps its share. Up: each closes its gap to 100% at the same
    /// pace, so at the top every light is at 100%. Lights that were off join at the slider's level.
    nonisolated static func roomLevels(ids: [String], startLevels: [String: Int], lead: Int, level: Int) -> [String: Int] {
        var levels: [String: Int] = [:]
        let lead = max(1, lead)
        // At the very top, every light is at 100% (also when the brightest started there).
        if level >= 100 { return Dictionary(ids.map { ($0, 100) }, uniquingKeysWith: { a, _ in a }) }
        for id in ids {
            guard let from = startLevels[id] else { levels[id] = level; continue }
            let scaled: Double
            if level <= lead || lead >= 100 {
                scaled = Double(from) * Double(level) / Double(lead)
            } else {
                scaled = Double(from) + Double(100 - from) * Double(level - lead) / Double(100 - lead)
            }
            levels[id] = min(100, max(1, Int(scaled.rounded())))
        }
        return levels
    }

    /// The same, with a different change for each light (a room dimmed in proportion).
    func preview(_ changes: [String: LightChange]) {
        quietUntil = Date().addingTimeInterval(3)
        changeCounter += 1
        let changes = sendThroughHome(home.playable(home.withPartners(changes)), showOnly: true)
        // Streaming while dragging only goes to lights answering at an address no other answering light
        // claims (the final value on letting go is checked properly, light by light).
        var claims: [String: Int] = [:]
        for bulb in home.bulbs where bulb.reachable { claims[bulb.address, default: 0] += 1 }
        for index in home.bulbs.indices {
            let bulb = home.bulbs[index]
            guard let change = changes[bulb.id] else { continue }
            let next = change.applied(to: bulb)
            if confirmed[bulb.id] == nil { confirmed[bulb.id] = bulb.state }
            // A drag that switches on a light owing its look sends the whole look every time (any one of
            // these unchecked messages can be lost), and the final value carries it too.
            let owed = confirmed[bulb.id]?.lookPending == true && next.on
            if owed { needsFullLook.insert(bulb.id) }
            home.bulbs[index].state = next
            holdLook[bulb.id] = Date().addingTimeInterval(6)
            // Govee lamps aren't proven by address (they're found by their own search).
            guard bulb.reachable, claims[bulb.address] == 1,
                  LightLink.isGovee(bulb.id) || AddressProof.proven(bulb.id, at: bulb.address) else { continue }
            pending[bulb.id] = (bulb.address, owed ? next.pilotParams(for: bulb.kind) : change.params(for: bulb, newState: next))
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
        for (id, (address, params)) in pending { LightLink.fire(params, id: id, address: address) }
        // The hub stops resending any older change to these lights while you drag (once per drag).
        let fresh = pending.filter { !dragSuperseded.contains($0.key) }
        if !fresh.isEmpty {
            dragSuperseded.formUnion(fresh.keys)
            HubLink.supersede(fresh.map { HubLink.Item(id: $0.key, address: $0.value.0, params: [:]) })
        }
        #if targetEnvironment(macCatalyst)
        HubService.shared.changedHere(Array(pending.keys))
        #endif
        pending.removeAll()
    }

    /// When a slider is let go: makes sure every light got the final value.
    func commit(_ change: LightChange, to ids: [String]) {
        commit(Dictionary(ids.map { ($0, change) }, uniquingKeysWith: { a, _ in a }))
    }

    func commit(_ changes: [String: LightChange]) {
        flushTask?.cancel()
        flushTask = nil
        pending.removeAll()
        dragSuperseded.removeAll()
        apply(changes)
    }

    /// Switches lights on if all are off, otherwise off. `homeLights`: Apple Home lights shown with them
    /// (a room's), which switch together with the rest.
    func toggle(_ ids: [String], homeLights: [String] = []) {
        let lights = bulbs(ids)
        let hub = HomeHub.shared
        let shown = hub.lights.filter { homeLights.contains($0.id) }
        let turnOn = !lights.contains { $0.state.on } && !shown.contains(where: \.isOn)
        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        // Switching several lights off can be undone.
        if !turnOn && ids.count + shown.count > 1 {
            offerUndo("Lights off", for: lights.filter(\.state.on).map(\.id), homeLights: shown.filter(\.isOn).map(\.id))
        }
        if !ids.isEmpty { apply(.power(turnOn), to: ids) }
        // Sent to each whatever it last showed: Apple Home's remembered state can be stale.
        for light in shown { hub.setPower(light.id, on: turnOn) }
    }

    /// How the lights looked just before All off, so it can be undone for a few seconds.
    private(set) var undoAllOff: [String: LightState]?
    @ObservationIgnored private var undoTask: Task<Void, Never>?

    /// What the Undo pop-up says ("All off", a mood's name, "Lights off").
    private(set) var undoLabel = "All off"

    /// Remembers how these lights look now, so the next big change (All off, a mood, a room off) can be
    /// undone for 10 seconds.
    private func offerUndo(_ label: String, for ids: [String], homeLights: [String] = []) {
        let chosen = Set(home.withPartners(ids))
        let saved = Dictionary(home.bulbs.filter { chosen.contains($0.id) }.map { ($0.id, $0.state) }, uniquingKeysWith: { first, _ in first })
        var looks: [String: HomeLook] = [:]
        for id in homeLights { looks[id] = HomeHub.shared.look(id, keepingOffLook: true) }
        // Nothing to put back: no Undo.
        guard !saved.isEmpty || !looks.isEmpty else { undoTask?.cancel(); undoAllOff = nil; return }
        undoAllOff = saved
        undoHomeLooks = looks
        undoLabel = label
        undoTask?.cancel()
        undoTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { return }
            self?.undoAllOff = nil
        }
    }

    func allOff() {
        UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
        let hub = HomeHub.shared
        // Lights shown from Apple Home go off too (and plugs chosen for All off), and come back with Undo.
        let included = home.bulbs.filter(\.includedInAllOff)
        let homeIncluded = hub.homeOnlyLights + hub.shownPlugs.filter { hub.inAllOff($0) }
        offerUndo("All off", for: included.filter(\.state.on).map(\.id), homeLights: homeIncluded.filter(\.isOn).map(\.id))
        apply(.power(false), to: included.map(\.id))
        // Sent to each, whatever it last showed: just after launch Apple Home's remembered state can be stale.
        for light in homeIncluded { hub.setPower(light.id, on: false) }
    }

    func undoLastAllOff() {
        guard let saved = undoAllOff else { return }
        undoAllOff = nil
        undoTask?.cancel()
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        // Each light back exactly as it was (on with its look, or off).
        apply(saved.mapValues { LightChange.state($0) })
        // Apple Home lights and plugs back exactly as they were too.
        HomeHub.shared.apply(undoHomeLooks)
        undoHomeLooks = [:]
    }

    @ObservationIgnored private var undoHomeLooks: [String: HomeLook] = [:]

    func applyMood(_ mood: Mood) {
        UIImpactFeedbackGenerator(style: .soft).impactOccurred()
        offerUndo(mood.name, for: Array(mood.settings.keys), homeLights: Array(mood.homeLooks?.keys.map { $0 } ?? []))
        if !mood.settings.isEmpty { apply(mood.settings.mapValues(\.change)) }
        if let looks = mood.homeLooks { HomeHub.shared.apply(looks) }
    }

    /// Flashes a light twice so you can tell which one it is (not plugs: that would switch whatever is
    /// plugged in off and on). Each step takes the light's own place in line, so it stops any older change
    /// still being resent, and anything you do to the light meanwhile stops the flash: what you did wins
    /// and nothing is put back over it.
    func identify(_ bulb: Bulb) {
        // Only a light known to be one (a device that hasn't said what it is could be a plug).
        guard bulb.canFlash, !flashing.contains(bulb.id) else { return }
        flashing.insert(bulb.id)
        let original = bulb.state
        let address = bulb.address
        let kind = bulb.kind
        let id = bulb.id
        // No readings while it flashes (one would show the flash on screen).
        quietUntil = Date().addingTimeInterval(20)
        changeCounter += 1
        Task {
            defer {
                self.flashing.remove(id)
                self.quietUntil = Date().addingTimeInterval(2)
            }
            let govee = LightLink.isGovee(id)
            let bright: [String: Any] = kind.hasWhiteTuning && !govee ? ["state": true, "dimming": 100, "temp": 6500] : ["state": true, "dimming": 100]
            var mine = -1
            /// Sends one step, unless something newer has been sent to the light since the last one.
            func step(_ params: [String: Any], schedule: [TimeInterval] = WizLink.quickSchedule) async -> Bool {
                if mine >= 0 && !Sequencer.isCurrent(mine, for: id) { return false }
                mine = Sequencer.next(for: id)
                _ = await LightLink.setPilot(params, id: id, address: address, schedule: schedule, ticket: mine)
                return Sequencer.isCurrent(mine, for: id)
            }
            for _ in 0..<2 {
                guard await step(bright) else { return }
                try? await Task.sleep(for: .milliseconds(govee ? 700 : 350))
                guard await step(["state": false]) else { return }
                try? await Task.sleep(for: .milliseconds(govee ? 700 : 350))
            }
            // Put it back as it was. A light that was off is shown its own look first (it ignores a look
            // sent while it's off), so it never wakes later in the flash's cold white; its next switch-on
            // sends the whole look too, in case that was missed.
            let restore = self.bulb(id)?.state ?? original
            if !restore.on {
                // Its own look is stored while it stays dark (sent with "off"); a Govee lamp is shown it lit.
                if !govee, let preset = restore.presetParams(for: kind) {
                    guard await step(preset, schedule: WizLink.steadySchedule) else { return }
                } else {
                    var look = restore
                    look.on = true
                    look.lookPending = nil
                    guard await step(look.pilotParams(for: kind), schedule: WizLink.steadySchedule) else { return }
                }
                if let index = self.home.bulbs.firstIndex(where: { $0.id == id }), !self.home.bulbs[index].state.on {
                    self.home.bulbs[index].state.lookPending = true
                    self.scheduleSave()
                }
            }
            _ = await step(restore.pilotParams(for: kind), schedule: WizLink.steadySchedule)
        }
    }

    // MARK: Organising

    /// Saves a waiting change now (before a widget or Siri change reads the saved home, so it can't
    /// save over an edit made here a moment ago).
    func saveWaitingNow() {
        guard let saveTask else { return }
        saveTask.cancel()
        self.saveTask = nil
        HomeStore.saveInBackground(home)
    }

    @ObservationIgnored private var saveGeneration = 0

    private func scheduleSave() {
        saveTask?.cancel()
        saveGeneration += 1
        let generation = saveGeneration
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled, let self else { return }
            HomeStore.saveInBackground(self.home)
            // Saved: nothing waiting any more (unless a newer save was asked for meanwhile).
            if self.saveGeneration == generation { self.saveTask = nil }
        }
    }

    private func update(_ change: (inout HomeSetup) -> Void) {
        let names = (home.rooms.map(\.name), home.moods.map(\.name))
        change(&home)
        HomeStore.saveInBackground(home)
        // Siri knows a new or renamed room or mood straight away ("Turn on Kitchen").
        if names != (home.rooms.map(\.name), home.moods.map(\.name)) {
            Task.detached(priority: .utility) {
                // After the save lands, so Siri reads the new names.
                HomeStore.finishSaving()
                LumenShortcuts.updateAppShortcutParameters()
            }
        }
    }

    func rename(_ bulb: Bulb, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // Apple Home gets the new name too (the match is remembered first, as it may have been by name).
        let hub = HomeHub.shared
        if let twin = hub.twin(for: bulb) {
            hub.link(bulb.id, to: twin.id)
            if twin.name != trimmed { hub.rename(twin.id, to: trimmed) }
        }
        update { home in
            if let index = home.bulbs.firstIndex(where: { $0.id == bulb.id }) { home.bulbs[index].name = trimmed }
        }
    }

    /// Takes a name from Apple Home (without sending it back there).
    func adoptName(_ bulbID: String, _ name: String) {
        update { home in
            if let index = home.bulbs.firstIndex(where: { $0.id == bulbID }) { home.bulbs[index].name = name }
        }
    }

    /// Combines a bulb into another (e.g. two bulbs in one lamp): one tile, one switch, one brightness.
    /// The added bulb takes the other's room and its look straight away.
    func combine(_ bulbID: String, into leadID: String) {
        guard bulbID != leadID, let lead = bulb(leadID), lead.joinedTo == nil, !lead.kind.switchOnly,
              let added = bulb(bulbID), !added.kind.switchOnly else { return }
        update { home in
            for other in home.bulbs.indices where home.bulbs[other].id == bulbID || home.bulbs[other].joinedTo == bulbID {
                // Anything already combined into the added bulb comes along.
                home.bulbs[other].joinedTo = leadID
                home.bulbs[other].roomID = lead.roomID
            }
        }
        newLightIDs.removeAll { $0 == bulbID }
        apply([bulbID: .state(lead.state)])
    }

    /// Puts a light back in a room in Lumen only (no Apple Home change): for the bench's clean-up.
    func restoreRoomOnly(_ bulbID: String, _ roomID: UUID?) {
        update { home in
            if let index = home.bulbs.firstIndex(where: { $0.id == bulbID }) { home.bulbs[index].roomID = roomID }
        }
    }

    /// Makes a combined bulb a light of its own again.
    func separate(_ bulbID: String) {
        update { home in
            if let index = home.bulbs.firstIndex(where: { $0.id == bulbID }) { home.bulbs[index].joinedTo = nil }
        }
    }

    /// Takes in a shared setup (rooms, names, combined lamps, icons, moods), then looks for any lights it names.
    func importSetup(_ setup: SharedSetup) {
        update { setup.merge(into: &$0) }
        Task { await findLights(quietly: true) }
    }

    /// Gives a light its own icon (nil: the one for its kind).
    func setIcon(_ bulbID: String, _ icon: String?) {
        update { home in
            for id in [bulbID] + home.partners(of: bulbID).map(\.id) {
                if let index = home.bulbs.firstIndex(where: { $0.id == id }) { home.bulbs[index].icon = icon }
            }
        }
    }

    /// Chooses whether All off switches this plug.
    func setInAllOff(_ bulbID: String, _ included: Bool) {
        update { home in
            if let index = home.bulbs.firstIndex(where: { $0.id == bulbID }) { home.bulbs[index].inAllOff = included }
        }
    }

    func move(_ bulbID: String, to roomID: UUID?) {
        move([bulbID: roomID])
    }

    /// Moves several lights at once, with one save (and one widget refresh) for all of them.
    func move(_ moves: [String: UUID?]) {
        guard !moves.isEmpty else { return }
        var all: [String: UUID?] = [:]
        for (bulbID, roomID) in moves {
            if roomID != nil { newLightIDs.removeAll { $0 == bulbID } }
            // Bulbs combined into this one move with it.
            for id in home.withPartners([bulbID]) { all.updateValue(roomID, forKey: id) }
        }
        update { home in
            for index in home.bulbs.indices {
                if let roomID = all[home.bulbs[index].id] { home.bulbs[index].roomID = roomID }
            }
        }
        for (id, roomID) in all {
            if let moved = self.bulb(id), let room = home.room(roomID), let twin = HomeHub.shared.twin(for: moved) {
                HomeHub.shared.link(id, to: twin.id)
                HomeHub.shared.move(twin.id, toRoomNamed: room.name)
            }
        }
    }

    func forget(_ bulb: Bulb) {
        newLightIDs.removeAll { $0 == bulb.id }
        misses[bulb.id] = nil
        update { home in
            home.bulbs.removeAll { $0.id == bulb.id }
            // Bulbs that were combined into it become lights of their own again.
            for index in home.bulbs.indices where home.bulbs[index].joinedTo == bulb.id { home.bulbs[index].joinedTo = nil }
            for index in home.moods.indices { home.moods[index].settings[bulb.id] = nil }
        }
    }

    @discardableResult
    func addRoom(name: String, symbol: String) -> Room {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let room = Room(id: UUID(), name: trimmed.isEmpty ? "Room" : trimmed, symbol: symbol)
        update { $0.rooms.append(room) }
        return room
    }

    func updateRoom(_ room: Room) {
        var room = room
        room.name = room.name.trimmingCharacters(in: .whitespacesAndNewlines)
        // A blank name keeps the old one.
        if room.name.isEmpty { room.name = home.room(room.id)?.name ?? "Room" }
        if let old = home.room(room.id), old.name != room.name { HomeHub.shared.renameRoom(from: old.name, to: room.name) }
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
    func saveMood(name: String, symbol: String, lightIDs: [String], homeLightIDs: [String] = [], replacing existing: Mood? = nil) -> Mood {
        var settings: [String: LightState] = [:]
        for bulb in bulbs(lightIDs) { settings[bulb.id] = bulb.state }
        var looks: [String: HomeLook] = [:]
        // A light Apple Home hasn't loaded yet keeps the look it had in this mood.
        for id in homeLightIDs { looks[id] = HomeHub.shared.look(id) ?? existing?.homeLooks?[id] }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        var mood = Mood(id: existing?.id ?? UUID(), name: trimmed.isEmpty ? (existing?.name ?? "Mood") : trimmed, symbol: symbol, settings: settings)
        mood.homeLooks = looks.isEmpty ? nil : looks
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
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        update { home in
            if let index = home.moods.firstIndex(where: { $0.id == mood.id }) {
                home.moods[index].name = trimmed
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
