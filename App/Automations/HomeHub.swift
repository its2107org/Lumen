import Foundation
import HomeKit

/// Lumen's link to Apple Home. Automations are handed to the home hub (Apple TV or HomePod), which runs
/// them on time even when the iPhone is away or switched off.
@MainActor
@Observable
final class HomeHub: NSObject {
    static let shared = HomeHub()

    enum Status: Equatable {
        case starting
        /// Lumen hasn't been allowed to use Apple Home.
        case notAllowed
        /// There's no home set up in the Home app.
        case noHome
        case ready
    }

    struct Light: Identifiable, Hashable {
        let id: String
        let name: String
        let room: String
        let dimmable: Bool
        let warmth: Bool
        /// A smart plug or switch (on and off only).
        var isPlug = false
        var isOn = false
    }

    /// Plugs and switches in Apple Home. WiZ plugs set up through Matter only answer through Apple Home,
    /// so Lumen shows and switches them this way.
    var plugs: [Light] { lights.filter(\.isPlug) }

    /// Switches a plug on or off through Apple Home. The tile flips at once.
    func setPower(_ id: String, on: Bool) {
        guard let service = services[id],
              let power = service.characteristics.first(where: { $0.characteristicType == HMCharacteristicTypePowerState }) else { return }
        if let index = lights.firstIndex(where: { $0.id == id }) { lights[index].isOn = on }
        power.writeValue(on) { [weak self] error in
            guard error != nil else { return }
            Task { @MainActor in
                if let index = self?.lights.firstIndex(where: { $0.id == id }) { self?.lights[index].isOn = !on }
            }
        }
    }

    /// Reads plugs' current state from Apple Home.
    func refreshPlugs() {
        for plug in plugs {
            guard let power = services[plug.id]?.characteristics.first(where: { $0.characteristicType == HMCharacteristicTypePowerState }) else { continue }
            let id = plug.id
            power.readValue { [weak self] _ in
                Task { @MainActor in
                    guard let self, let index = self.lights.firstIndex(where: { $0.id == id }) else { return }
                    self.lights[index].isOn = (power.value as? Bool) ?? ((power.value as? NSNumber)?.boolValue ?? false)
                }
            }
        }
    }

    private(set) var status: Status = .starting
    private(set) var homeName = ""
    private(set) var lights: [Light] = []
    private(set) var hasHub = true
    private(set) var automations: [Automation] = AutomationStore.load()
    private(set) var busy = false
    var lastError: String?

    @ObservationIgnored private var manager: HMHomeManager?
    @ObservationIgnored private var services: [String: HMService] = [:]
    @ObservationIgnored private var loaded = false
    /// Changes to Apple Home happen one at a time, so quick taps can't tangle.
    private let queue = SerialRunner()

    private override init() { super.init() }

    /// Connects to Apple Home. iOS asks permission the first time.
    func start() {
        if Demo.isDemo { startDemo(); return }
        guard manager == nil else { refresh(); return }
        let manager = HMHomeManager()
        manager.delegate = self
        self.manager = manager
    }

    /// Connects if needed and waits (briefly) for Apple Home to answer.
    private func ensureReady() async {
        if Demo.isDemo { return }
        if manager == nil { start() }
        let deadline = Date().addingTimeInterval(5)
        while !loaded && Date() < deadline { try? await Task.sleep(for: .milliseconds(100)) }
    }

    /// The next wake-up light that's switched on, for the home screen.
    var nextWakeUp: Automation? {
        automations.filter { $0.kind == .wakeUp }.sorted { ($0.enabled ? 0 : 1, $0.hour * 60 + $0.minute) < ($1.enabled ? 0 : 1, $1.hour * 60 + $1.minute) }.first
    }

    private var home: HMHome? {
        guard let manager else { return nil }
        return manager.homes.first(where: \.isPrimary) ?? manager.homes.first
    }

    fileprivate func refresh() {
        guard let manager else { return }
        // Before Apple Home has answered once, the permission state isn't settled yet.
        guard loaded else { return }
        if manager.authorizationStatus.contains(.determined) && !manager.authorizationStatus.contains(.authorized) {
            status = .notAllowed
            return
        }
        guard let home else {
            status = manager.authorizationStatus.contains(.determined) ? .noHome : .starting
            return
        }
        homeName = home.name
        hasHub = home.homeHubState == .connected
        var found: [Light] = []
        var map: [String: HMService] = [:]
        for accessory in home.accessories {
            // Lights, plus smart plugs and switches (on and off only).
            for service in accessory.services where Self.controllable.contains(service.serviceType) {
                let id = service.uniqueIdentifier.uuidString
                map[id] = service
                let types = Set(service.characteristics.map(\.characteristicType))
                found.append(Light(
                    id: id,
                    // Apple Home shows the accessory's name; a light's own service is often just called "Light".
                    name: accessory.services.filter({ Self.controllable.contains($0.serviceType) }).count > 1 && !service.name.isEmpty ? service.name : accessory.name,
                    room: accessory.room?.name ?? "",
                    dimmable: types.contains(HMCharacteristicTypeBrightness),
                    warmth: types.contains(HMCharacteristicTypeColorTemperature),
                    isPlug: service.serviceType == HMServiceTypeOutlet || service.serviceType == HMServiceTypeSwitch,
                    isOn: {
                        let value = service.characteristics.first { $0.characteristicType == HMCharacteristicTypePowerState }?.value
                        return (value as? Bool) ?? ((value as? NSNumber)?.boolValue ?? false)
                    }()
                ))
            }
        }
        services = map
        lights = found.sorted { ($0.room, $0.name) < ($1.room, $1.name) }
        status = .ready
        refreshPlugs()
    }

    static let controllable: Set<String> = [HMServiceTypeLightbulb, HMServiceTypeOutlet, HMServiceTypeSwitch]

    var rooms: [String] { Array(Set(lights.map(\.room))).sorted() }

    func lights(in room: String) -> [Light] { lights.filter { $0.room == room } }

    func names(for ids: [String]) -> String {
        if lights.isEmpty { return ids.count == 1 ? "1 light" : "\(ids.count) lights" }
        let chosen = lights.filter { ids.contains($0.id) }
        if chosen.isEmpty { return "No lights chosen" }
        let rooms = Set(chosen.map(\.room))
        if rooms.count == 1, let room = rooms.first, !room.isEmpty, chosen.count == lights(in: room).count { return room }
        if chosen.count <= 2 { return chosen.map(\.name).joined(separator: " and ") }
        return "\(chosen.count) lights"
    }

    // MARK: Adding lights to Apple Home

    /// Shows Apple's own set-up screen, which scans the code on a new light (or the code from the WiZ
    /// app for an existing one) and joins it to the Wi-Fi and the home over Bluetooth.
    func addLight() async {
        if manager == nil && !Demo.isDemo { start() }
        lastError = nil
        do {
            let request = HMAccessorySetupRequest()
            request.homeUniqueIdentifier = home?.uniqueIdentifier
            _ = try await HMAccessorySetupManager().performAccessorySetup(using: request)
            refresh()
        } catch {
            let code = (error as NSError).code
            // Closing the set-up screen isn't a problem worth showing.
            if code != HMError.Code.operationCancelled.rawValue && code != NSUserCancelledError {
                lastError = "The light wasn't added. \(error.localizedDescription)"
            }
        }
    }

    // MARK: Saving automations

    /// Saves an automation and hands it to Apple Home. If Apple Home refuses, nothing is kept.
    func save(_ automation: Automation) async {
        await ensureReady()
        await queue.run { @MainActor in
            let previous = self.automations
            var list = previous
            if let index = list.firstIndex(where: { $0.id == automation.id }) { list[index] = automation } else { list.append(automation) }
            self.automations = list
            AutomationStore.save(list)
            await self.install(automation)
            if let failure = self.lastError {
                self.automations = previous
                AutomationStore.save(previous)
                if let old = previous.first(where: { $0.id == automation.id }) { await self.install(old) }
                self.lastError = failure
            }
        }
    }

    func setEnabled(_ automation: Automation, _ enabled: Bool) async {
        var changed = automation
        changed.enabled = enabled
        automations = automations.map { $0.id == changed.id ? changed : $0 }
        AutomationStore.save(automations)
        await ensureReady()
        await queue.run { @MainActor in
            if Demo.isDemo { return }
            guard let home = self.home else {
                // Couldn't reach Apple Home: put the switch back.
                self.automations = self.automations.map { $0.id == automation.id ? automation : $0 }
                AutomationStore.save(self.automations)
                self.lastError = "Apple Home isn't available right now. Try again in a moment."
                return
            }
            for trigger in home.triggers where Self.belongs(trigger, to: automation) {
                try? await self.perform { trigger.enable(enabled, completionHandler: $0) }
            }
        }
    }

    func delete(_ automation: Automation) async {
        automations.removeAll { $0.id == automation.id }
        AutomationStore.save(automations)
        await ensureReady()
        await queue.run { @MainActor in await self.uninstall(automation) }
    }

    private static func tag(_ automation: Automation) -> String {
        "Lumen \(automation.id.uuidString.prefix(8))"
    }

    private static func belongs(_ trigger: HMTrigger, to automation: Automation) -> Bool {
        trigger.name.hasPrefix(tag(automation))
    }

    private func uninstall(_ automation: Automation) async {
        guard let home, !Demo.isDemo else { return }
        let prefix = Self.tag(automation)
        for trigger in home.triggers where trigger.name.hasPrefix(prefix) {
            try? await perform { home.removeTrigger(trigger, completionHandler: $0) }
        }
        for set in home.actionSets where set.name.hasPrefix(prefix) {
            try? await perform { home.removeActionSet(set, completionHandler: $0) }
        }
    }

    /// Replaces whatever Apple Home has for this automation with a fresh copy.
    private func install(_ automation: Automation) async {
        if Demo.isDemo { return }
        guard let home else {
            lastError = "Apple Home isn't available right now. Try again in a moment."
            return
        }
        busy = true
        lastError = nil
        defer { busy = false }
        await uninstall(automation)
        let chosen = automation.lightIDs.compactMap { services[$0] }
        guard !chosen.isEmpty else { lastError = "Choose at least one light."; return }
        // Switch-off timers get a trigger per light, so switching on one light never switches on the others.
        let groups: [[HMService]] = automation.kind == .autoOff ? chosen.map { [$0] } : [chosen]
        var number = 0
        do {
            for group in groups {
            for step in Self.plan(for: automation) {
                number += 1
                let name = "\(Self.tag(automation)) \(number)"
                let set: HMActionSet = try await withCheckedThrowingContinuation { continuation in
                    home.addActionSet(withName: name) { set, error in
                        if let set { continuation.resume(returning: set) } else { continuation.resume(throwing: error ?? HMError(.genericError)) }
                    }
                }
                for service in group {
                    for action in Self.actions(for: step.look, on: service) {
                        try await perform { set.addAction(action, completionHandler: $0) }
                    }
                }
                let trigger = HMEventTrigger(name: name, events: step.events(group), end: step.endEvents,
                                             recurrences: step.recurrences, predicate: step.predicate)
                try await perform { home.addTrigger(trigger, completionHandler: $0) }
                try await perform { trigger.addActionSet(set, completionHandler: $0) }
                if automation.enabled {
                    try await perform { trigger.enable(true, completionHandler: $0) }
                }
            }
            }
        } catch {
            // Don't leave half an automation behind.
            await uninstall(automation)
            lastError = "Apple Home couldn't save this: \(error.localizedDescription)"
        }
    }

    private func perform(_ body: (@escaping (Error?) -> Void) -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            body { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            }
        }
    }

    // MARK: Turning an automation into Apple Home triggers

    struct Look {
        var on: Bool
        var brightness: Int?
        var kelvin: Int?
    }

    struct Step {
        var look: Look
        var events: ([HMService]) -> [HMEvent]
        var endEvents: [HMEvent]?
        var recurrences: [DateComponents]?
        var predicate: NSPredicate?
    }

    /// The trigger (or, for a wake-up light, the series of triggers) that make up an automation.
    static func plan(for automation: Automation) -> [Step] {
        func at(_ minuteOfDay: Int) -> (DateComponents, [DateComponents]?) {
            // A sunrise that runs past midnight carries on into the next day.
            let wrapped = (minuteOfDay % 1440 + 1440) % 1440
            let nextDay = minuteOfDay >= 1440
            var fire = DateComponents()
            fire.hour = wrapped / 60
            fire.minute = wrapped % 60
            let days = automation.days.isEmpty || automation.days.count == 7 ? nil :
                automation.days.sorted().map { day -> DateComponents in
                    var components = DateComponents()
                    components.weekday = nextDay ? day % 7 + 1 : day
                    return components
                }
            return (fire, days)
        }
        let start = automation.hour * 60 + automation.minute
        let afterDark = HMEventTrigger.predicate(
            forEvaluatingTriggerOccurringBetweenSignificantEvent: HMSignificantTimeEvent(significantEvent: .sunset, offset: nil),
            secondSignificantEvent: HMSignificantTimeEvent(significantEvent: .sunrise, offset: nil))

        switch automation.kind {
        case .wakeUp:
            // A step every few minutes: about ten steps however long the sunrise is.
            let length = max(1, automation.minutes)
            let gap = max(1, length / 10)
            var steps: [Step] = []
            for offset in stride(from: 0, through: length, by: gap) {
                let fraction = Double(offset) / Double(length)
                let level = Int((Double(automation.startBrightness) + fraction * Double(automation.endBrightness - automation.startBrightness)).rounded())
                let (fire, days) = at(start + offset)
                steps.append(Step(look: Look(on: true, brightness: level, kelvin: automation.kelvin),
                                  events: { _ in [HMCalendarEvent(fire: fire)] }, recurrences: days))
            }
            // Always finish exactly at the end brightness.
            if length % gap != 0 {
                let (fire, days) = at(start + length)
                steps.append(Step(look: Look(on: true, brightness: automation.endBrightness, kelvin: automation.kelvin),
                                  events: { _ in [HMCalendarEvent(fire: fire)] }, recurrences: days))
            }
            return steps
        case .timedOn:
            let (fire, days) = at(start)
            return [Step(look: Look(on: true, brightness: automation.endBrightness, kelvin: automation.kelvin),
                         events: { _ in [HMCalendarEvent(fire: fire)] },
                         endEvents: automation.minutes > 0 ? [HMDurationEvent(duration: TimeInterval(automation.minutes * 60))] : nil,
                         recurrences: days)]
        case .timedOff:
            let (fire, days) = at(start)
            return [Step(look: Look(on: false), events: { _ in [HMCalendarEvent(fire: fire)] }, recurrences: days)]
        case .autoOff:
            // When any chosen light is switched on, Apple Home switches it back off after the wait.
            return [Step(look: Look(on: true),
                         events: { services in
                             services.compactMap { service in
                                 service.characteristics.first { $0.characteristicType == HMCharacteristicTypePowerState }
                                     .map { HMCharacteristicEvent(characteristic: $0, triggerValue: true as NSNumber) }
                             }
                         },
                         endEvents: [HMDurationEvent(duration: TimeInterval(max(1, automation.minutes) * 60))])]
        case .arrive:
            return [Step(look: Look(on: true, brightness: automation.endBrightness, kelvin: automation.kelvin),
                         events: { _ in [HMPresenceEvent(presenceEventType: .everyEntry, presenceUserType: .currentUser)] },
                         predicate: automation.onlyAfterDark ? afterDark : nil)]
        case .leave:
            return [Step(look: Look(on: false),
                         events: { _ in [HMPresenceEvent(presenceEventType: .lastExit, presenceUserType: .homeUsers)] })]
        }
    }

    private static func actions(for look: Look, on service: HMService) -> [HMAction] {
        func characteristic(_ type: String) -> HMCharacteristic? {
            service.characteristics.first { $0.characteristicType == type }
        }
        var actions: [HMAction] = []
        if let power = characteristic(HMCharacteristicTypePowerState) {
            actions.append(HMCharacteristicWriteAction(characteristic: power, targetValue: look.on as NSNumber))
        }
        guard look.on else { return actions }
        if let level = look.brightness, let brightness = characteristic(HMCharacteristicTypeBrightness) {
            actions.append(HMCharacteristicWriteAction(characteristic: brightness, targetValue: clamp(level, brightness) as NSNumber))
        }
        if let kelvin = look.kelvin, let warmth = characteristic(HMCharacteristicTypeColorTemperature) {
            // Apple Home measures warmth in "mireds": one million divided by the kelvin.
            let mireds = 1_000_000 / max(1000, kelvin)
            actions.append(HMCharacteristicWriteAction(characteristic: warmth, targetValue: clamp(mireds, warmth) as NSNumber))
        }
        return actions
    }

    private static func clamp(_ value: Int, _ characteristic: HMCharacteristic) -> Int {
        let low = characteristic.metadata?.minimumValue?.intValue ?? Int.min
        let high = characteristic.metadata?.maximumValue?.intValue ?? Int.max
        return min(high, max(low, value))
    }

    // MARK: Pretend home for screenshots

    private func startDemo() {
        status = .ready
        homeName = "Home"
        lights = [
            Light(id: "1", name: "Bedside left", room: "Bedroom", dimmable: true, warmth: true),
            Light(id: "2", name: "Bedside right", room: "Bedroom", dimmable: true, warmth: true),
            Light(id: "3", name: "Mirror", room: "Bathroom", dimmable: true, warmth: true),
            Light(id: "4", name: "Floor lamp", room: "Living room", dimmable: true, warmth: true),
            Light(id: "5", name: "Sofa lamp", room: "Living room", dimmable: true, warmth: true),
            Light(id: "6", name: "Desk plug", room: "", dimmable: false, warmth: false, isPlug: true, isOn: true)
        ]
        if AutomationStore.demo == nil {
            var wake = Automation(kind: .wakeUp)
            wake.lightIDs = ["1", "2"]
            var bathroom = Automation(kind: .timedOn)
            bathroom.lightIDs = ["3"]
            var autoOff = Automation(kind: .autoOff)
            autoOff.lightIDs = ["3"]
            var arrive = Automation(kind: .arrive)
            arrive.lightIDs = ["4", "5"]
            var leave = Automation(kind: .leave)
            leave.lightIDs = ["1", "2", "3", "4", "5"]
            leave.enabled = false
            AutomationStore.demo = [wake, bathroom, autoOff, arrive, leave]
        }
        automations = AutomationStore.load()
    }
}

extension HomeHub: HMHomeManagerDelegate {
    nonisolated func homeManagerDidUpdateHomes(_ manager: HMHomeManager) {
        Task { @MainActor in
            self.loaded = true
            self.refresh()
        }
    }

    nonisolated func homeManager(_ manager: HMHomeManager, didUpdate status: HMHomeManagerAuthorizationStatus) {
        Task { @MainActor in
            if status.contains(.determined) { self.loaded = true }
            self.refresh()
        }
    }
}
