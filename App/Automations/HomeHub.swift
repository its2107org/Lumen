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
        var colour = false
        var brightness = 100
        var hue: Double = 30
        var saturation: Double = 0
        /// Warmth in Apple's "mireds" (one million divided by the kelvin), when the light has it.
        var mireds: Int?
        var miredRange = 153...454
        /// Who made it, as Apple Home reports.
        var maker = ""

        var kelvin: Int { 1_000_000 / max(1, mireds ?? 370) }
        var isWiZ: Bool { let name = maker.lowercased(); return name.contains("wiz") || name.contains("signify") }
        /// Govee lights report their maker as Govee or as its parent company, Shenzhen Qianyan Technology.
        var isGovee: Bool { let name = maker.lowercased(); return name.contains("govee") || name.contains("qianyan") }
        /// Which was changed last, colour or white warmth (nil until seen), so a pale colour isn't taken for white.
        var colourActive: Bool?
        /// True when the light is showing a colour rather than white.
        var showsColour: Bool { colour && saturation > 0 && (colourActive ?? (saturation > 20)) }
    }

    /// Plugs and switches in Apple Home. WiZ plugs set up through Matter only answer through Apple Home,
    /// so Lumen shows and switches them this way.
    var plugs: [Light] { lights.filter(\.isPlug) }

    /// Plugs shown in Lumen (not hidden with a long-press).
    var shownPlugs: [Light] { plugs.filter { shownChoices[$0.id] != false } }

    /// What a Lumen room shows from Apple Home: lights and plugs in the Apple Home room of the same name.
    /// They switch with the room (a plug only switches; brightness and colour leave it alone).
    func inRoom(_ name: String) -> [Light] {
        (homeOnlyLights + shownPlugs).filter { $0.room.lowercased() == name.lowercased() }
    }

    /// What switches with a room: its Apple Home lights, and only the plugs chosen to (lamp-named ones by
    /// default, or picked with a long-press), so a heater or router sharing the room is never touched.
    func switchesWithRoom(_ name: String) -> [Light] {
        inRoom(name).filter { !$0.isPlug || inAllOff($0) }
    }

    /// Whether All off (and a room-less "all lights off" from Siri or a widget) switches this plug off.
    /// A plug could be running anything, so by default only plugs named like a lamp or light are included;
    /// a long-press on the plug's tile changes it.
    func inAllOff(_ plug: Light) -> Bool {
        if let chosen = allOffChoices[plug.id] { return chosen }
        return AllOff.soundsLikeALight(plug.name)
    }

    func setInAllOff(_ plug: Light, _ included: Bool) {
        allOffChoices[plug.id] = included
        UserDefaults.standard.set(allOffChoices, forKey: "lumen.allOffPlugs")
        cacheForWidgets()
    }

    private(set) var allOffChoices: [String: Bool] = (UserDefaults.standard.dictionary(forKey: "lumen.allOffPlugs") as? [String: Bool]) ?? [:]

    /// Lights in Apple Home that Lumen doesn't already control over Wi-Fi (for example a Matter-only light).
    /// A light with the same name as one of Lumen's is taken to be the same light, unless Ian chose otherwise.
    var homeOnlyLights: [Light] {
        let known = Set(LightsModel.shared.bulbs.map { $0.name.lowercased().trimmingCharacters(in: .whitespaces) })
        let linked = Set(links.values)
        let hasGovee = LightsModel.shared.bulbs.contains { LightLink.isGovee($0.id) }
        return lights.filter { light in
            guard !light.isPlug, !linked.contains(light.id) else { return false }
            if let choice = shownChoices[light.id] { return choice }
            // WiZ lights are already on Lumen's screen over Wi-Fi (so is a Govee light once found).
            if light.isWiZ || (hasGovee && light.isGovee) { return false }
            return !known.contains(light.name.lowercased().trimmingCharacters(in: .whitespaces))
        }
    }

    /// Ian's own choice per Apple Home light: show it on Lumen's home screen or not.
    private(set) var shownChoices: [String: Bool] = (UserDefaults.standard.dictionary(forKey: "lumen.homeLightsShown") as? [String: Bool]) ?? [:]

    /// Apple Home lights and plugs hidden from Lumen, so Settings can bring them back.
    var hiddenLights: [Light] {
        let linked = Set(links.values)
        return lights.filter { light in
            guard shownChoices[light.id] == false else { return false }
            return light.isPlug || !linked.contains(light.id)
        }
    }

    func setShown(_ id: String, _ shown: Bool) {
        shownChoices[id] = shown
        UserDefaults.standard.set(shownChoices, forKey: "lumen.homeLightsShown")
        cacheForWidgets()
    }

    func light(_ id: String) -> Light? { lights.first { $0.id == id } }

    /// The Apple Home light with this name.
    func twin(named name: String) -> Light? {
        let wanted = name.lowercased().trimmingCharacters(in: .whitespaces)
        guard status == .ready, !wanted.isEmpty else { return nil }
        // Two or more with that name: no telling which is meant, so none.
        let matches = lights.filter { !$0.isPlug && $0.name.lowercased().trimmingCharacters(in: .whitespaces) == wanted }
        return matches.count == 1 ? matches[0] : nil
    }

    /// The same light in Apple Home, used to reach a Lumen light when away from home: the one Ian picked,
    /// or else the one with the same name.
    func twin(for bulb: Bulb) -> Light? {
        if let linked = links[bulb.id] {
            return linked.isEmpty ? nil : lights.first { $0.id == linked }
        }
        // (Not one already linked to another light.)
        guard let match = twin(named: bulb.name), !links.contains(where: { $0.key != bulb.id && $0.value == match.id }) else { return nil }
        // Nor when another Lumen light (not linked by hand) has the same name: no telling which it is.
        let wanted = bulb.name.lowercased().trimmingCharacters(in: .whitespaces)
        let sameName = LightsModel.shared.bulbs.filter { other in
            other.id != bulb.id && links[other.id] == nil && other.name.lowercased().trimmingCharacters(in: .whitespaces) == wanted
        }
        guard sameName.isEmpty else { return nil }
        return match
    }

    /// Lumen light id to Apple Home light id ("" means "not in Apple Home").
    private(set) var links: [String: String] = (UserDefaults.standard.dictionary(forKey: "lumen.homeLinks") as? [String: String]) ?? [:]

    func link(_ bulbID: String, to homeID: String?) {
        links[bulbID] = homeID
        UserDefaults.standard.set(links, forKey: "lumen.homeLinks")
        cacheForWidgets()
    }

    // MARK: Keeping Apple Home in step with Lumen

    /// The serial number Apple Home has for a light (WiZ lights often use their hardware address).
    func serialNumber(_ id: String) async -> String? {
        guard let accessory = services[id]?.accessory,
              let info = accessory.services.first(where: { $0.serviceType == HMServiceTypeAccessoryInformation }),
              let serial = info.characteristics.first(where: { $0.characteristicType == HMCharacteristicTypeSerialNumber }) else { return nil }
        if let value = serial.value as? String, !value.isEmpty { return value }
        return await withCheckedContinuation { continuation in
            serial.readValue { _ in continuation.resume(returning: serial.value as? String) }
        }
    }

    /// Renames a light in Apple Home too.
    func rename(_ id: String, to name: String) {
        guard let service = services[id], let accessory = service.accessory else { return }
        accessory.updateName(name) { [weak self] _ in Task { @MainActor in self?.refresh() } }
    }

    /// Puts a light in the Apple Home room with this name, making the room if Apple Home doesn't have it.
    /// `done` says whether it's now in that room (false if Apple Home refused).
    func move(_ id: String, toRoomNamed name: String, done: (@MainActor (Bool) -> Void)? = nil) {
        guard let home, let accessory = services[id]?.accessory, !name.isEmpty else { done?(false); return }
        guard accessory.room?.name.lowercased() != name.lowercased() else { done?(true); return }
        let assign: (HMRoom) -> Void = { room in
            home.assignAccessory(accessory, to: room) { [weak self] error in
                let moved = error == nil
                Task { @MainActor in self?.refresh(); done?(moved) }
            }
        }
        if let room = home.rooms.first(where: { $0.name.lowercased() == name.lowercased() }) {
            assign(room)
        } else {
            home.addRoom(withName: name) { room, _ in
                if let room { assign(room) } else { Task { @MainActor in done?(false) } }
            }
        }
    }

    /// Renames a room in Apple Home too.
    func renameRoom(from old: String, to new: String) {
        guard let home, let room = home.rooms.first(where: { $0.name.lowercased() == old.lowercased() }), old != new else { return }
        room.updateName(new) { [weak self] _ in Task { @MainActor in self?.refresh() } }
    }

    private func characteristic(_ id: String, _ type: String) -> HMCharacteristic? {
        services[id]?.characteristics.first { $0.characteristicType == type }
    }

    /// Switches a plug or light on or off through Apple Home. The tile flips at once.
    /// Looks owed by Apple Home lights that were put back off (see `apply`): sent with the next switch-on.
    /// Kept across launches; dropped once the light is seen on (it was switched on some other way).
    @ObservationIgnored private var lookOnNextOn: [String: HomeLook] = {
        guard let data = UserDefaults.standard.data(forKey: "lumen.homeOwedLooks") else { return [:] }
        return (try? JSONDecoder().decode([String: HomeLook].self, from: data)) ?? [:]
    }() {
        didSet { UserDefaults.standard.set(try? JSONEncoder().encode(lookOnNextOn), forKey: "lumen.homeOwedLooks") }
    }

    /// Sends a light the look it's owed, at this switch-on; owed again if it's still off a few seconds later
    /// (the switch-on didn't go through).
    private func sendOwedLook(_ id: String, _ look: HomeLook, retry: Bool = true) {
        lookOnNextOn[id] = nil
        failedIDs.remove(id)
        apply([id: look])
        let sent = actions[id, default: 0]
        let heard = outsideReports[id, default: 0]
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            // Only if nothing else has been done to it since (a later change or switch-off is what counts).
            // Nor if it was changed some other way meanwhile (the Home app, say): that stands.
            guard let self, self.actions[id, default: 0] == sent, self.lookOnNextOn[id] == nil,
                  self.outsideReports[id, default: 0] == heard else { return }
            if self.light(id)?.isOn == false {
                self.lookOnNextOn[id] = look
            } else if self.failedIDs.contains(id), retry {
                // On, but part of the look (its colour, say) didn't go through: sent once more.
                self.sendOwedLook(id, look, retry: false)
            }
        }
    }

    /// Counts every change sent to each Apple Home light, so a timer can tell if anything happened since.
    @ObservationIgnored private var actions: [String: Int] = [:]
    /// Counts changes reported by Apple Home that Lumen didn't make (the Home app, Siri, the wall).
    @ObservationIgnored private var outsideReports: [String: Int] = [:]
    /// How many changes Lumen has sent this light (a toggle that read the light checks none came in meanwhile).
    func actionCount(_ id: String) -> Int { actions[id, default: 0] }
    var allActionCounts: [String: Int] { actions }

    func setPower(_ id: String, on: Bool) {
        if on, let look = lookOnNextOn[id] { sendOwedLook(id, look); return }
        actions[id, default: 0] += 1
        writesSent += 1
        guard characteristic(id, HMCharacteristicTypePowerState) != nil else { return }
        update(id) { $0.isOn = on }
        write(id, HMCharacteristicTypePowerState, on as NSNumber) { [weak self] failed in
            if failed { self?.update(id, asked: false) { $0.isOn = !on } }
        }
    }

    typealias Outcome = LightControl.HomeOutcome

    /// For changes sent through Apple Home on WiZ bulbs' behalf (away): forget earlier failures of these
    /// lights, and later ask which of them failed or are still waiting.
    func clearFailures(_ ids: [String]) { failedIDs.subtract(ids) }
    func failedOrPending(_ ids: [String]) -> Set<String> { Set(ids.filter { failedIDs.contains($0) || pending(for: $0) }) }

    /// Sends, waits for Apple Home to take it all, and says which lights didn't.
    private func outcome(for ids: [String], _ send: () -> Void) async -> Outcome {
        await outcomeCounting(for: ids) { () -> [String]? in send(); return nil }
    }

    /// `send` may say which lights it really sent something to (others, that couldn't take it, aren't counted).
    private func outcomeCounting(for ids: [String], _ send: () -> [String]?) async -> Outcome {
        var ids = ids.filter { light($0) != nil }
        guard !ids.isEmpty else { return Outcome() }
        failedIDs.subtract(ids)
        if let sent = send() { ids = ids.filter { sent.contains($0) } }
        await waitForWrites()
        let failed = ids.filter { failedIDs.contains($0) || pending(for: $0) }.compactMap { light($0)?.name }
        return Outcome(sent: ids.count, failed: failed)
    }

    /// For Siri, widgets and Control Centre: switches the Apple Home lights Lumen shows (those in a room
    /// of this name, or all of them plus the plugs chosen for All off, when nil) on or off.
    /// `unchangedSince`: Lumen's change counts when the caller looked; a light changed by Lumen since
    /// (All off from the app, say) is left to that newer change.
    func setShownPower(inRoom room: String?, on: Bool, unchangedSince: [String: Int]? = nil) async -> Outcome {
        if Demo.isDemo { return Outcome() }
        await ensureReady()
        var chosen = room.map { switchesWithRoom($0) }
            ?? (homeOnlyLights + plugs.filter { shownChoices[$0.id] != false && inAllOff($0) })
        if let since = unchangedSince { chosen = chosen.filter { actions[$0.id, default: 0] == since[$0.id, default: 0] } }
        if let tapped = LightControl.tappedAt { chosen = chosen.filter { !changedOutside($0.id, since: tapped) } }
        // Sent to each whatever it last showed: just after launch Apple Home's remembered state can be stale.
        let result = await outcome(for: chosen.map(\.id)) { for light in chosen { setPower(light.id, on: on) } }
        await flushWidgetCache(force: true)
        return result
    }

    /// For Siri, widgets and Control Centre: a room's brightness, white or colour reaches the Apple Home
    /// lights shown in that room too.
    func setShownLook(inRoom room: String?, _ change: LightChange) async -> Outcome {
        if Demo.isDemo { return Outcome() }
        await ensureReady()
        let ids = (room.map { inRoom($0) } ?? homeOnlyLights).map(\.id)
            .filter { id in LightControl.tappedAt.map { !changedOutside(id, since: $0) } ?? true }
        let result = await outcomeCounting(for: ids) { () -> [String]? in LightsModel.shared.applyToHomeLights(change, ids: ids) }
        await flushWidgetCache(force: true)
        return result
    }

    /// For widgets' Dimmer, Brighter and room switch: the Apple Home lights shown in a room, read fresh.
    /// (nil: every one, as "All lights" does.)
    /// `freshOnly`: only lights actually read just now (a Dimmer never acts on a remembered level).
    func shownSnapshot(inRoom room: String?, freshOnly: Bool = false) async -> [LightControl.ShownLight] {
        if freshOnly { return await liveSnapshot(inRoom: room).lights }
        if Demo.isDemo { return [] }
        await ensureReady()
        // "All lights" also counts the plugs it switches (those chosen for All off), as setShownPower does.
        let lights = room.map { switchesWithRoom($0) }
            ?? (homeOnlyLights + plugs.filter { shownChoices[$0.id] != false && inAllOff($0) })
        let fresh = await readAllFresh(lights.map(\.id), within: 2)
        return lights.filter { !freshOnly || fresh.contains($0.id) }.compactMap { light($0.id) }
            .map { .init(id: $0.id, on: $0.isOn, dimmable: $0.dimmable, brightness: $0.brightness) }
    }

    /// The lights read just now (on/off and brightness, nothing of ours pending), and whether all of them were.
    func liveSnapshot(inRoom room: String?) async -> (lights: [LightControl.ShownLight], complete: Bool) {
        if Demo.isDemo { return ([], true) }
        await ensureReady()
        // No Apple Home at all: nothing to read. Still loading: no telling what the room has.
        if status == .notAllowed || status == .noHome { return ([], true) }
        guard status == .ready else { return ([], false) }
        let lights = room.map { switchesWithRoom($0) }
            ?? (homeOnlyLights + plugs.filter { shownChoices[$0.id] != false && inAllOff($0) })
        let fresh = await readAllFresh(lights.map(\.id), within: 2)
        let read = lights.filter { fresh.contains($0.id) }.compactMap { light($0.id) }
        return (read.map { .init(id: $0.id, on: $0.isOn, dimmable: $0.dimmable, brightness: $0.brightness) }, read.count == lights.count)
    }

    /// Sends each Apple Home light its own change (worked out by the widget's step), and says how it went.
    /// `keepPower`: a Dimmer step, whose level never switches a light on (it may have been switched off meanwhile).
    /// `readSince`: when the readings these changes came from started; a light Lumen changed since is left out.
    func sendShown(_ changes: [String: LightChange], keepPower: Bool = false, readSince: Date? = nil) async -> Outcome {
        if Demo.isDemo || changes.isEmpty { return Outcome() }
        await ensureReady()
        let changes = readSince.map { since in changes.filter { untouched($0.key, since: since) } } ?? changes
        if changes.isEmpty { return Outcome() }
        if let end = LightControl.sendBy, Date() >= end { return Outcome() }
        let result = await outcomeCounting(for: Array(changes.keys)) { () -> [String]? in
            changes.flatMap { id, change in LightsModel.shared.applyToHomeLights(change, ids: [id], keepPower: keepPower) }
        }
        await flushWidgetCache(force: true)
        return result
    }

    /// How a light or plug looks now, for saving in a mood.
    /// `keepingOffLook`: for a light that's off, also how it will look when switched on (for an Undo, so
    /// a light put back off comes on later as it was, not in the mood's look).
    func look(_ id: String, keepingOffLook: Bool = false) -> HomeLook? {
        guard let light = light(id) else { return nil }
        if light.isPlug || (!light.isOn && !keepingOffLook) { return HomeLook(on: light.isOn) }
        // Off and owed a look (put back off by an earlier Undo or a bench run): that's how it comes back on.
        if !light.isOn, keepingOffLook, var owed = lookOnNextOn[light.id] { owed.on = false; return owed }
        return HomeLook(on: light.isOn, brightness: light.dimmable ? light.brightness : nil,
                        hue: keepsColour(light) ? light.hue : nil, saturation: keepsColour(light) ? light.saturation : nil,
                        mireds: !keepsColour(light) && light.warmth ? light.mireds : nil)
    }

    /// A pale colour counts as a colour (kept in a mood) unless the light can do white warmth instead.
    private func keepsColour(_ light: Light) -> Bool {
        light.showsColour || (light.colour && !light.warmth && light.saturation > 0)
    }

    /// Sets lights and plugs as a mood saved them.
    func apply(_ looks: [String: HomeLook]) {
        for (id, look) in looks where light(id) != nil {
            guard look.on else {
                setPower(id, on: false)
                // A look saved with "off" (an Undo): it's what the light should come back on as.
                if look.brightness != nil || look.hue != nil || look.mireds != nil {
                    var next = look
                    next.on = true
                    lookOnNextOn[id] = next
                }
                continue
            }
            lookOnNextOn[id] = nil
            if let hue = look.hue, let saturation = look.saturation {
                setColour(id, hue: hue, saturation: saturation)
            } else if let mireds = look.mireds {
                setWarmth(id, kelvin: 1_000_000 / max(1, mireds))
            }
            if let level = look.brightness { setBrightness(id, level) }
            // Says "on" too unless a colour or warmth change above already did (brightness only does
            // when it thinks the light is off, and that can be stale just after launch).
            if look.hue == nil && look.mireds == nil { setPower(id, on: true) }
        }
    }

    /// Waits (up to 5 seconds) until Apple Home has taken every change sent, so Siri or a widget
    /// doesn't finish (and get suspended) before the writes go out.
    func waitForWrites() async {
        let deadline = Date().addingTimeInterval(5)
        while !writing.isEmpty && Date() < deadline { try? await Task.sleep(for: .milliseconds(50)) }
    }

    /// For Siri, widgets and Control Centre: connects first if needed.
    @discardableResult
    func applyWhenReady(_ looks: [String: HomeLook]) async -> Outcome {
        if Demo.isDemo || looks.isEmpty { return Outcome() }
        await ensureReady()
        let looks = LightControl.tappedAt.map { tapped in looks.filter { !changedOutside($0.key, since: tapped) } } ?? looks
        if looks.isEmpty { return Outcome() }
        let result = await outcome(for: Array(looks.keys)) { apply(looks) }
        await flushWidgetCache(force: true)
        return result
    }

    /// `switchOn`: false for a widget step, which only changes the level of a light that's on.
    func setBrightness(_ id: String, _ level: Int, switchOn: Bool = true) {
        actions[id, default: 0] += 1
        let level = min(100, max(1, level))
        // Switched on by a brightness change while owing its look: the look comes too, at this level.
        if switchOn, var owed = lookOnNextOn[id] {
            owed.brightness = level
            sendOwedLook(id, owed)
            return
        }
        writesSent += 1
        update(id) { $0.brightness = level; if switchOn { $0.isOn = true } }
        write(id, HMCharacteristicTypeBrightness, level as NSNumber)
        // Always says "on" too (unless it's a step): what Lumen last heard can be stale (just after launch, or
        // changed elsewhere), and a light left off would ignore the new level.
        if switchOn { write(id, HMCharacteristicTypePowerState, true as NSNumber) }
    }

    func setColour(_ id: String, hue: Double, saturation: Double) {
        actions[id, default: 0] += 1
        // A new colour replaces the owed one; the owed brightness still applies.
        let owedLevel = lookOnNextOn.removeValue(forKey: id)?.brightness
        defer { if let owedLevel { setBrightness(id, owedLevel) } }
        writesSent += 1
        update(id) { $0.hue = hue; $0.saturation = saturation; $0.colourActive = true; $0.isOn = true }
        write(id, HMCharacteristicTypeHue, hue as NSNumber)
        write(id, HMCharacteristicTypeSaturation, saturation as NSNumber)
        write(id, HMCharacteristicTypePowerState, true as NSNumber)
    }

    func setWarmth(_ id: String, kelvin: Int) {
        actions[id, default: 0] += 1
        let owedLevel = lookOnNextOn.removeValue(forKey: id)?.brightness
        defer { if let owedLevel { setBrightness(id, owedLevel) } }
        writesSent += 1
        guard let current = light(id) else { return }
        let mireds = min(current.miredRange.upperBound, max(current.miredRange.lowerBound, 1_000_000 / max(1000, kelvin)))
        update(id) { $0.mireds = mireds; $0.saturation = 0; $0.colourActive = false; $0.isOn = true }
        write(id, HMCharacteristicTypeColorTemperature, mireds as NSNumber)
        write(id, HMCharacteristicTypePowerState, true as NSNumber)
    }

    private func update(_ id: String, asked: Bool = true, _ change: (inout Light) -> Void) {
        guard let index = lights.firstIndex(where: { $0.id == id }) else { return }
        // How it looked before the changes now on their way, to go back to if they fail and it can't be read.
        if asked && lastGood[id] == nil { lastGood[id] = lights[index] }
        // (A Brighter/Dimmer step's own changes don't count: a quick second tap mustn't skip what the first set.)
        if asked && !LightControl.stepping { changedAt[id] = max(changedAt[id] ?? .distantPast, LightControl.touchedAt ?? Date()) }
        change(&lights[index])
    }

    @ObservationIgnored private var lastGood: [String: Light] = [:]
    /// When Lumen last changed each light (a fresh reading taken before that is out of date).
    @ObservationIgnored private var changedAt: [String: Date] = [:]

    /// Changed since `date` by something other than a widget tap's work (the app, Siri).
    func changedOutside(_ id: String, since date: Date) -> Bool {
        changedAt[id].map { $0 >= date } ?? false
    }

    /// Nothing of ours has changed this light since `date`, and no change of ours is on its way.
    func untouched(_ id: String, since date: Date) -> Bool {
        !pending(for: id) && (changedAt[id].map { $0 < date } ?? true)
    }

    /// Writes go one at a time per setting; while one is on its way, only the newest value waits, so a
    /// slider never builds up a queue.
    @ObservationIgnored private var writing: Set<String> = []
    /// Lights whose last write to Apple Home failed (cleared when a Siri or widget change starts).
    @ObservationIgnored private var failedIDs: Set<String> = []
    /// Still writing to this light (Apple Home hasn't answered within the wait).
    private func pending(for id: String) -> Bool { writing.contains { $0.hasPrefix(id) } }
    @ObservationIgnored private var waiting: [String: NSNumber] = [:]

    /// The last Apple Home light that didn't take a change (shown for a few seconds on the home screen).
    var lastFailure: String?

    private func showFailure(_ name: String) {
        lastFailure = name
        Task {
            try? await Task.sleep(for: .seconds(5))
            if self.lastFailure == name { self.lastFailure = nil }
        }
    }

    private func write(_ id: String, _ type: String, _ value: NSNumber, failed: ((Bool) -> Void)? = nil) {
        guard !Demo.isDemo, let target = characteristic(id, type) else {
            if !pending(for: id) { lastGood[id] = nil }
            return
        }
        let key = id + type
        if writing.contains(key) { waiting[key] = value; return }
        writing.insert(key)
        target.writeValue(value) { [weak self] error in
            Task { @MainActor in
                guard let self else { return }
                self.writing.remove(key)
                failed?(error != nil)
                // Didn't take: show what the light really is now, not what was asked.
                if error != nil {
                    self.failedIDs.insert(id)
                    let name = self.light(id)?.name ?? "A light"
                    self.lastFailure = name
                    Task { try? await Task.sleep(for: .seconds(5)); if self.lastFailure == name { self.lastFailure = nil } }
                    if self.waiting[key] == nil {
                        Task {
                            // Not readable either: back to how it was before (not left showing what was asked).
                            if await !self.readFresh(id), let before = self.lastGood[id] {
                                self.update(id, asked: false) { $0 = before }
                            }
                            if !self.pending(for: id) { self.lastGood[id] = nil }
                        }
                    }
                } else if self.waiting[key] == nil && !self.pending(for: id) {
                    self.lastGood[id] = nil
                }
                if let next = self.waiting.removeValue(forKey: key) { self.write(id, type, next) }
            }
        }
    }

    /// A toggle needs just the power, read now (at most 2 s). While Lumen is still writing to the light it's
    /// what Lumen is writing; nil if Apple Home can't say (the caller decides what to fall back on).
    func powerNow(_ id: String) async -> Bool? {
        if pending(for: id) { return light(id)?.isOn }
        guard let power = characteristic(id, HMCharacteristicTypePowerState) else { return nil }
        let gate = OnceFlag()
        let ok: Bool = await withCheckedContinuation { continuation in
            power.readValue { error in if gate.claim() { continuation.resume(returning: error == nil) } }
            Task { try? await Task.sleep(for: .seconds(2)); if gate.claim() { continuation.resume(returning: false) } }
        }
        if pending(for: id) { return light(id)?.isOn }
        guard ok else { return nil }
        apply(power, to: id)
        return (power.value as? NSNumber)?.boolValue
    }

    /// Reads one light's power and brightness from Apple Home now (not a remembered value).
    func readNow(_ id: String) async -> Light? {
        await readFresh(id)
        return light(id)
    }

    /// Reads these lights all at once, for at most `seconds` (one dead light can't hold everything up:
    /// what it last showed is used).
    /// Returns the lights actually read in time.
    @discardableResult
    private func readAllFresh(_ ids: [String], within seconds: Double) async -> Set<String> {
        guard !ids.isEmpty else { return [] }
        let once = OnceFlag()
        let read = FreshIDs()
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            Task { @MainActor in
                await withTaskGroup(of: Void.self) { group in
                    // A reading that comes back after the time is up is dropped (it may be older than a tap since).
                    for id in ids {
                        group.addTask {
                            if await self.readFresh(id, unlessDone: once, whole: true), !once.isDone { read.insert(id) }
                        }
                    }
                }
                if once.claim() { continuation.resume() }
            }
            Task {
                try? await Task.sleep(for: .seconds(seconds))
                if once.claim() { continuation.resume() }
            }
        }
        return read.all
    }

    /// A Dimmer step through Apple Home: each light is read fresh first (on/off and brightness, with no
    /// change of ours on its way) and only one that's on and brighter than its target is lowered, without
    /// any on/off. Returns the lights lowered, and those left alone because they were off or already dimmer
    /// (any other light couldn't be read).
    /// `raising`: a Brighter step (only a light that's on and dimmer than its target is raised).
    func dimIfLit(_ targets: [String: Int], raising: Bool = false, within seconds: Double = 1.5) async -> (lowered: Set<String>, left: Set<String>) {
        guard !targets.isEmpty, !Demo.isDemo else { return ([], []) }
        await ensureReady()
        // A failure from an earlier change mustn't count against this one.
        clearFailures(Array(targets.keys))
        let started = Date()
        let read = await readAllFresh(Array(targets.keys), within: seconds)
        var sent: Set<String> = [], left: Set<String> = []
        // A widget tap whose time is up sends nothing more.
        if let end = LightControl.sendBy, Date() >= end { return ([], []) }
        for (id, target) in targets {
            // Rechecked just before sending: changed by the app while the others were read, it's left alone.
            guard read.contains(id), untouched(id, since: started), let light = light(id) else { continue }
            guard light.isOn, light.dimmable, raising ? light.brightness < target : light.brightness > target else { left.insert(id); continue }
            setBrightness(id, target, switchOn: false)
            sent.insert(id)
        }
        await waitForWrites()
        return (sent.subtracting(failedOrPending(Array(sent))), left)
    }

    /// The lights just read (on/off and brightness) as off or at 10% or below.
    /// Also returns which were read at all.
    func atBottom(_ ids: [String], within seconds: Double = 1.5) async -> (low: Set<String>, read: Set<String>) {
        guard !ids.isEmpty, !Demo.isDemo else { return ([], []) }
        await ensureReady()
        let read = await readAllFresh(ids, within: seconds)
        return (Set(ids.filter { id in read.contains(id) && light(id).map { !$0.isOn || $0.brightness <= 10 } == true }), read)
    }

    /// Lights read in time, filled in from several reads at once.
    private final class FreshIDs: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: Set<String> = []
        func insert(_ id: String) { lock.lock(); ids.insert(id); lock.unlock() }
        var all: Set<String> { lock.lock(); defer { lock.unlock() }; return ids }
    }

    /// Reads one light from Apple Home; false if nothing could be read (it isn't answering), or with `whole`,
    /// if its on/off or brightness couldn't be.
    @discardableResult
    private func readFresh(_ id: String, unlessDone cutoff: OnceFlag? = nil, whole: Bool = false) async -> Bool {
        guard let service = services[id] else { return false }
        // Fresh only if its on/off and its brightness (where it has them) were both read just now:
        // otherwise part of what's shown would be the cached value.
        var needed = Set(service.characteristics.map(\.characteristicType)).intersection(Self.essential)
        var any = false
        for characteristic in service.characteristics where Self.watched.contains(characteristic.characteristicType) {
            if cutoff?.isDone == true { break }
            let ok: Bool = await withCheckedContinuation { continuation in
                characteristic.readValue { error in continuation.resume(returning: error == nil) }
            }
            if ok && !(cutoff?.isDone ?? false) {
                any = true
                if apply(characteristic, to: id) { needed.remove(characteristic.characteristicType) }
            }
        }
        // (A change of ours still on its way hides what was read: not fresh then.)
        return whole ? any && needed.isEmpty && !pending(for: id) : any
    }

    /// Reads plugs' and lights' current state from Apple Home.
    func refreshPlugs() {
        for light in lights {
            guard let service = services[light.id] else { continue }
            for characteristic in service.characteristics where Self.watched.contains(characteristic.characteristicType) {
                characteristic.readValue { [weak self] _ in
                    Task { @MainActor in self?.apply(characteristic, to: light.id) }
                }
            }
        }
    }

    /// What a reading must include to count as fresh.
    private static let essential: Set<String> = [HMCharacteristicTypePowerState, HMCharacteristicTypeBrightness]

    private static let watched: Set<String> = [HMCharacteristicTypePowerState, HMCharacteristicTypeBrightness,
                                               HMCharacteristicTypeHue, HMCharacteristicTypeSaturation,
                                               HMCharacteristicTypeColorTemperature]

    /// Returns whether the reading was taken in (not when a change of ours hid it, or it had no value).
    @discardableResult
    fileprivate func apply(_ characteristic: HMCharacteristic, to id: String) -> Bool {
        // While a change of ours is on its way, the newest tap wins over an older reading.
        guard !writing.contains(id + characteristic.characteristicType) else { return false }
        let number = characteristic.value as? NSNumber
        if !pending(for: id) { lastGood[id] = nil }
        update(id, asked: false) { light in
            switch characteristic.characteristicType {
            case HMCharacteristicTypePowerState:
                light.isOn = number?.boolValue ?? light.isOn
                // Switched on some other way: the look it was owed no longer applies.
                if light.isOn && lookOnNextOn[id] != nil { lookOnNextOn[id] = nil }
            case HMCharacteristicTypeBrightness: light.brightness = number?.intValue ?? light.brightness
            case HMCharacteristicTypeHue:
                if let value = number?.doubleValue, value != light.hue { light.hue = value; light.colourActive = true }
            case HMCharacteristicTypeSaturation:
                if let value = number?.doubleValue, value != light.saturation { light.saturation = value; light.colourActive = value > 0 }
            case HMCharacteristicTypeColorTemperature:
                if let value = number?.intValue, value != light.mireds { light.mireds = value; light.colourActive = false }
            default: break
            }
        }
        return number != nil
    }

    fileprivate func serviceID(for characteristic: HMCharacteristic) -> String? {
        guard let service = characteristic.service else { return nil }
        let id = service.uniqueIdentifier.uuidString
        return services[id] == nil ? nil : id
    }

    private(set) var status: Status = .starting
    private(set) var homeName = ""
    private(set) var lights: [Light] = [] { didSet { cacheForWidgets() } }

    /// Widgets can't ask Apple Home, so what they show of its lights and plugs is saved with the home
    /// (a moment after things settle, and only when something widgets show has changed).
    @ObservationIgnored private var cacheTask: Task<Void, Never>?
    @ObservationIgnored private var cached: [HomeTile]?

    private func cacheForWidgets() {
        if Demo.isDemo || pretending { return }
        cacheTask?.cancel()
        cacheTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self, !Task.isCancelled else { return }
            await self.flushWidgetCache()
        }
    }

    private var widgetTiles: [HomeTile] {
        (homeOnlyLights + shownPlugs).map {
            HomeTile(id: $0.id, name: $0.name, room: $0.room, isPlug: $0.isPlug, isOn: $0.isOn, dimmable: $0.dimmable, brightness: $0.brightness,
                     withRoom: !$0.isPlug || inAllOff($0))
        }
    }

    /// Writes what widgets show of Apple Home now (force: even if Lumen thinks it's unchanged, as after a
    /// widget's own guess was written) and redraws them. Called once a widget's or Siri's change has settled.
    func flushWidgetCache(force: Bool = false) async {
        if Demo.isDemo || pretending { return }
        // Not until Apple Home has loaded: an empty list then would wipe plugs from every widget.
        guard status == .ready else { return }
        cacheTask?.cancel()
        let tiles = widgetTiles
        guard force || tiles != cached else { return }
        cached = tiles
        await Task.detached(priority: .utility) {
            HomeTileStore.save(tiles)
            HomeStore.refreshSystemSurfaces()
        }.value
    }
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
        // The self-test uses a pretend Apple Home; asking for the real one would put a permission
        // prompt over every later screenshot.
        if pretending || ProcessInfo.processInfo.arguments.contains("-LumenSelfTest") { return }
        guard manager == nil else { refresh(); return }
        let manager = HMHomeManager()
        manager.delegate = self
        self.manager = manager
    }

    /// Catches up with changes made while Lumen was in the background.
    func refreshIfStarted() {
        if manager != nil { refresh() }
    }

    /// Connects if needed and waits (briefly) for Apple Home to answer.
    func ensureReady() async {
        if Demo.isDemo { return }
        if manager == nil { start() }
        let deadline = Date().addingTimeInterval(5)
        while !loaded && status != .notAllowed && Date() < deadline { try? await Task.sleep(for: .milliseconds(100)) }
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
        guard let manager, !pretending else { return }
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
        let previous = Dictionary(lights.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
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
                    }(),
                    colour: types.contains(HMCharacteristicTypeHue) && types.contains(HMCharacteristicTypeSaturation),
                    miredRange: {
                        let metadata = service.characteristics.first { $0.characteristicType == HMCharacteristicTypeColorTemperature }?.metadata
                        let low = metadata?.minimumValue?.intValue ?? 153, high = metadata?.maximumValue?.intValue ?? 454
                        return low < high ? low...high : 153...454
                    }(),
                    maker: accessory.manufacturer ?? ""
                ))
                // Start from what was last known (or Apple Home's own last value), not 100% warm white,
                // so the screen doesn't flicker while the fresh readings come in.
                if var light = found.popLast() {
                    func number(_ type: String) -> NSNumber? {
                        service.characteristics.first { $0.characteristicType == type }?.value as? NSNumber
                    }
                    let old = previous[id]
                    light.brightness = old?.brightness ?? number(HMCharacteristicTypeBrightness)?.intValue ?? light.brightness
                    light.hue = old?.hue ?? number(HMCharacteristicTypeHue)?.doubleValue ?? light.hue
                    light.saturation = old?.saturation ?? number(HMCharacteristicTypeSaturation)?.doubleValue ?? light.saturation
                    light.mireds = old?.mireds ?? number(HMCharacteristicTypeColorTemperature)?.intValue
                    light.colourActive = old?.colourActive
                    found.append(light)
                }
                // Hear about changes made elsewhere (Home app, Siri, a wall switch) straight away.
                accessory.delegate = self
                for characteristic in service.characteristics where Self.watched.contains(characteristic.characteristicType) {
                    characteristic.enableNotification(true) { _ in }
                }
            }
        }
        services = map
        lights = found.sorted { ($0.room, $0.name) < ($1.room, $1.name) }
        status = .ready
        recoverReplacements()
        upgradeOldTimers()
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
        #if targetEnvironment(macCatalyst)
        lastError = "Add new lights from your iPhone."
        #else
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
        #endif
    }

    // MARK: Saving automations

    private func automationFailed(_ message: String) {
        if recovering {
            recoveryError = message
            return
        }
        lastError = message
        showFailure("Apple Home")
    }

    /// Only change the saved list once Apple Home has accepted the change.
    /// "On at a set time, off after a while" used to rely on Apple Home putting the lights back by itself,
    /// which didn't always happen. Ones set up that way get their own switch-off step, once.
    @ObservationIgnored private var upgradedTimers = false
    private func upgradeOldTimers() {
        guard !upgradedTimers, !Demo.isDemo, let home else { return }
        // Not while an interrupted change is still being put right (tried again on the next refresh).
        // (Unreadable journal: not upgraded either.)
        guard let pending = AutomationStore.replacements, !pending.contains(where: { $0.homeID == home.uniqueIdentifier }) else { return }
        let ids = automations.filter { Self.needsOwnSwitchOff($0, registered: registered($0)) }.map(\.id)
        guard !ids.isEmpty else { return }
        upgradedTimers = true
        Task {
            for id in ids {
                await queue.run { @MainActor in
                    await self.ensureReady()
                    guard self.reloadAutomationsIfHeld(), !self.busy,
                          // Read again here: it may have been changed or deleted since.
                          let current = self.automations.first(where: { $0.id == id }),
                          Self.needsOwnSwitchOff(current, registered: self.registered(current)) else { return }
                    await self.install(current)
                }
            }
        }
    }

    private static func needsOwnSwitchOff(_ automation: Automation, registered: (total: Int, enabled: Int)) -> Bool {
        automation.kind == .timedOn && automation.minutes > 0 && registered.total == 1
    }

    func save(_ automation: Automation) async {
        await queue.run { @MainActor in
            await self.ensureReady()
            self.lastError = nil
            // The saved list couldn't be read at launch (phone locked): read it now, or change nothing.
            guard self.reloadAutomationsIfHeld() else {
                self.lastError = "Couldn't read your automations just now. Try again in a moment."
                return
            }
            var edit = automation
            // The switch may have changed while the editor was open.
            if let current = self.automations.first(where: { $0.id == edit.id }) {
                edit.enabled = current.enabled
            }
            await self.install(edit)
        }
    }

    private func store(_ list: [Automation]) -> Bool {
        guard AutomationStore.save(list) else {
            automationFailed("Couldn't save your automations. Try again in a moment.")
            return false
        }
        automations = list
        return true
    }

    private func store(_ automation: Automation) -> Bool {
        var list = automations
        if let index = list.firstIndex(where: { $0.id == automation.id }) {
            list[index] = automation
        } else {
            list.append(automation)
        }
        return store(list)
    }

    /// Apple Home may answer several times while a change is in progress. Read the journal inside the queue.
    @ObservationIgnored private var recoveryQueued = false

    @ObservationIgnored private var attempts: [UUID: [UUID: Int]] = [:]
    @ObservationIgnored private var recovering = false
    @ObservationIgnored private var recoveryError: String?

    private func recoverReplacements() {
        guard loaded, !Demo.isDemo, !busy, !recoveryQueued, let home else { return }
        guard let entries = AutomationStore.replacements else {
            lastError = "Couldn't read unfinished changes. Your automations haven't been changed."
            return
        }
        let homeID = home.uniqueIdentifier
        guard entries.contains(where: { $0.homeID == homeID && (attempts[homeID]?[$0.id] ?? 0) < 3 }) else { return }
        recoveryQueued = true
        Task {
            await queue.run { @MainActor in
                defer { self.recoveryQueued = false }
                guard self.loaded, self.status == .ready, self.home === home,
                      let entries = AutomationStore.replacements else { return }
                let list = AutomationStore.load()
                guard !AutomationStore.isHolding else {
                    self.lastError = "Couldn't read your automations. Try again in a moment."
                    return
                }
                self.automations = list
                for entry in entries where entry.homeID == homeID {
                    guard self.home === home, self.status == .ready,
                          (self.attempts[homeID]?[entry.id] ?? 0) < 3 else { continue }
                    // A repair can create another installation. Count by automation, not by journal contents.
                    self.attempts[homeID, default: [:]][entry.id, default: 0] += 1
                    self.recovering = true
                    defer {
                        self.recovering = false
                        if let message = self.recoveryError { self.automationFailed(message) }
                        self.recoveryError = nil
                    }
                    var saved = self.automations.first { $0.id == entry.id }
                    guard let change = self.change(for: entry.id, saved: saved, in: home) else { continue }
                    let all = self.parts(of: change, in: home)
                    if saved?.generation == nil, var migrated = saved {
                        migrated.generation = all.current
                        migrated.homeID = home.uniqueIdentifier
                        guard self.store(migrated) else { continue }
                        saved = migrated
                    }
                    if let saved, !self.complete(saved, in: all) {
                        await self.install(saved, repairing: all)
                    } else {
                        await self.reconcile(saved, id: entry.id, parts: all, in: home)
                    }
                }
            }
        }
    }

    private func record(_ entry: AutomationStore.Replacement) -> Bool {
        guard AutomationStore.record(entry) else {
            automationFailed("Couldn't save the details needed to finish this change. Try again in a moment.")
            return false
        }
        return true
    }

    private func finish(_ id: UUID, in homeID: UUID) {
        if AutomationStore.finish(id, in: homeID) {
            attempts[homeID]?[id] = nil
        } else {
            automationFailed("Couldn't mark this change as finished. Try again in a moment.")
        }
    }

    /// Record ownership before changing Apple Home, including when resuming a defaults journal.
    private func change(for id: UUID, saved: Automation?, in home: HMHome,
                        newID: UUID? = nil) -> AutomationStore.Replacement? {
        guard let entries = AutomationStore.replacements else {
            automationFailed("Couldn't read unfinished changes. Try again in a moment.")
            return nil
        }
        // Steps made in another home can't be seen from this one: change nothing rather than lose track of them.
        // Its home isn't showing right now (it may come back): nothing is changed, or its steps there would keep
        // running unseen.
        if let saved, let owner = saved.homeID, owner != home.uniqueIdentifier,
           manager?.homes.contains(where: { $0.uniqueIdentifier == owner }) != true {
            automationFailed("The Apple Home home this automation was set up in isn't available right now. Try again later.")
            return nil
        }
        if let saved, belongsElsewhere(saved, than: home) {
            automationFailed("This automation was set up in another Apple Home home. Switch to that home to change it.")
            return nil
        }
        let pending = entries.first { $0.id == id && $0.homeID == home.uniqueIdentifier }
        var ids = pending?.knownIDs ?? []
        if let saved { ids.insert(saved.installationID) }
        if let newID { ids.insert(newID) }
        var entry = AutomationStore.Replacement(homeID: home.uniqueIdentifier, id: id,
                                                oldID: saved?.installationID, newID: newID, installations: ids)
        guard pending?.matches(saved) != false,
              let generations = inventory(ids, for: id, saved: saved, pending: pending, in: home) else {
            automationFailed("Couldn't identify this automation's steps. Check them in Apple Home.")
            return nil
        }
        let others = automations.filter { $0.id != id }
        let pendingOthers = entries.filter { $0.homeID == home.uniqueIdentifier && $0.id != id }
        let owners = others.compactMap(\.generation) + pendingOthers.flatMap { $0.generations ?? [] }
        let triggers = Set(generations.flatMap(\.triggers))
        let sets = Set(generations.flatMap(\.sets))
        guard !owners.contains(where: { !triggers.isDisjoint(with: $0.triggers) || !sets.isDisjoint(with: $0.sets) }),
              !others.contains(where: { Self.tag($0.id) == Self.tag(id) && ids.contains($0.installationID) }),
              !pendingOthers.contains(where: { Self.tag($0.id) == Self.tag(id) && !ids.isDisjoint(with: $0.knownIDs) })
        else {
            automationFailed("Two automations share the same steps. Check them in Apple Home.")
            return nil
        }
        entry.generations = generations
        guard record(entry) else { return nil }
        // A change the user started isn't retried on its own straight after a failure (only at the next launch).
        if !recovering { attempts[home.uniqueIdentifier, default: [:]][id] = 3 }
        return entry
    }

    /// Whether its steps are in another home that's showing, not this one (a home not showing is refused
    /// separately). Older ones (no home recorded) go by their steps.
    private func belongsElsewhere(_ saved: Automation, than home: HMHome) -> Bool {
        if let owner = saved.homeID {
            return owner != home.uniqueIdentifier && manager?.homes.contains { $0.uniqueIdentifier == owner } == true
        }
        guard let generation = saved.generation, !generation.triggers.isEmpty, let manager else { return false }
        let mine = Set(generation.triggers)
        if home.triggers.contains(where: { mine.contains($0.uniqueIdentifier) }) { return false }
        return manager.homes.contains { other in
            other !== home && other.triggers.contains { mine.contains($0.uniqueIdentifier) }
        }
    }

    /// Reads the saved automations again if they couldn't be read before. False if they still can't be.
    @discardableResult
    func reloadAutomationsIfHeld() -> Bool {
        guard AutomationStore.isHolding else { return true }
        let loaded = AutomationStore.load()
        if AutomationStore.isHolding { return false }
        automations = loaded
        return true
    }

    func setEnabled(_ automation: Automation, _ enabled: Bool) async {
        await queue.run { @MainActor in
            await self.ensureReady()
            self.lastError = nil
            // The saved list couldn't be read at launch (phone locked): read it now, or change nothing.
            guard self.reloadAutomationsIfHeld() else {
                self.lastError = "Couldn't read your automations just now. Try again in a moment."
                return
            }
            guard let index = self.automations.firstIndex(where: { $0.id == automation.id }) else { return }
            var changed = self.automations[index]
            changed.enabled = enabled
            if Demo.isDemo { _ = self.store(changed); return }
            guard self.loaded, self.status == .ready, let home = self.home else {
                self.automationFailed("Apple Home isn't available right now. Try again in a moment.")
                return
            }
            let previous = self.automations[index]
            guard let entry = self.change(for: changed.id, saved: previous, in: home) else { return }
            let all = self.parts(of: entry, in: home)
            changed.generation = all.current
            changed.homeID = home.uniqueIdentifier
            if enabled && !self.complete(changed, in: all) {
                await self.install(changed)
                return
            }
            self.busy = true
            defer { self.busy = false }
            let result = await self.reconcile(changed, id: changed.id, parts: all, in: home, switchingFrom: previous)
            guard result != .failed else { return }
            guard self.store(changed) else {
                let current = all.currentTriggers
                if !(await self.switchTriggers(current, to: previous.enabled && self.complete(previous, in: all))) {
                    self.automationFailed("Some steps may still be on. Check the automation in Apple Home.")
                }
                return
            }
            if result == .complete { self.finish(entry.id, in: entry.homeID) }
        }
    }

    /// Try every step. If one fails, leave the ones we managed to restore alone.
    private func switchTriggers(_ triggers: [HMTrigger], to enabled: Bool) async -> Bool {
        var ok = true
        for trigger in triggers where trigger.isEnabled != enabled {
            do { try await perform { trigger.enable(enabled, completionHandler: $0) } }
            catch { ok = false }
        }
        return ok
    }

    func delete(_ automation: Automation) async {
        await queue.run { @MainActor in
            await self.ensureReady()
            self.lastError = nil
            // The saved list couldn't be read at launch (phone locked): read it now, or change nothing.
            guard self.reloadAutomationsIfHeld() else {
                self.lastError = "Couldn't read your automations just now. Try again in a moment."
                return
            }
            guard let current = self.automations.first(where: { $0.id == automation.id }) else { return }
            let remaining = self.automations.filter { $0.id != current.id }
            if Demo.isDemo { _ = self.store(remaining); return }
            guard self.loaded, self.status == .ready, let home = self.home else {
                self.automationFailed("Apple Home isn't available right now. Try again in a moment.")
                return
            }
            // Its home isn't in Apple Home any more (or not showing): Lumen's own entry goes, with a warning,
            // rather than staying stuck for ever.
            if let owner = current.homeID, owner != home.uniqueIdentifier,
               self.manager?.homes.contains(where: { $0.uniqueIdentifier == owner }) != true {
                if self.store(remaining) {
                    self.automationFailed("Removed from Lumen. Its Apple Home home couldn't be checked: if that home comes back, delete the automation in the Home app too.")
                } else {
                    self.automationFailed("Couldn't delete this automation. Try again in a moment.")
                }
                return
            }
            guard let entry = self.change(for: current.id, saved: current, in: home) else { return }
            self.busy = true
            defer { self.busy = false }
            let all = self.parts(of: entry, in: home)
            // Keep every trigger until the list commits, so a failed delete can be undone in place.
            if !(await self.switchTriggers(all.triggers, to: false)) || !self.store(remaining) {
                self.automationFailed("Couldn't delete this automation. Try again in a moment.")
                if self.complete(current, in: all) {
                    await self.reconcile(current, id: current.id, parts: all, in: home)
                } else {
                    await self.install(current, repairing: all)
                }
                return
            }
            await self.reconcile(nil, id: current.id, parts: all, in: home)
        }
    }

    private static func tag(_ id: UUID) -> String {
        "Lumen \(id.uuidString.prefix(8))"
    }

    /// How many of this automation's triggers the home hub has, and how many are switched on (for the full check).
    func registered(_ automation: Automation) -> (total: Int, enabled: Int) {
        guard let home else { return (0, 0) }
        let mine = home.triggers.filter {
            automation.generation?.triggers.contains($0.uniqueIdentifier) ?? $0.name.hasPrefix(Self.prefix(automation))
        }
        return (mine.count, mine.filter(\.isEnabled).count)
    }

    private static func prefix(_ automation: Automation) -> String {
        // Older installations have just a space and the step number after the tag.
        let suffix = automation.installationID.map { "-\($0.uuidString)" } ?? ""
        return tag(automation.id) + suffix + " "
    }

    private struct Parts {
        var triggers: [HMTrigger]
        var sets: [HMActionSet]
        var current: Automation.Generation?

        var currentTriggers: [HMTrigger] {
            triggers.filter { current?.triggers.contains($0.uniqueIdentifier) == true }
        }
    }

    /// A short legacy tag alone never proves ownership. For older UUID installations require
    /// a unique, numbered trigger and its linked set. Refuse orphaned or shared steps.
    private func inventory(_ ids: Set<UUID?>, for id: UUID, saved: Automation?,
                           pending: AutomationStore.Replacement?, in home: HMHome) -> [Automation.Generation]? {
        var result = pending?.generations ?? []
        if let pending, let recorded = pending.generations {
            guard Set(recorded.map(\.installationID)) == pending.knownIDs else { return nil }
        }
        if let generation = saved?.generation {
            guard generation.installationID == saved?.installationID else { return nil }
            if let known = result.first(where: { $0.installationID == generation.installationID }) {
                guard known == generation else { return nil }
            } else { result.append(generation) }
        }
        for installation in ids {
            let prefix = Self.tag(id) + (installation.map { "-\($0.uuidString)" } ?? "") + " "
            func numbered(_ name: String) -> Bool {
                guard name.hasPrefix(prefix), let n = Int(name.dropFirst(prefix.count)), n > 0 else { return false }
                return name == prefix + String(n)
            }
            let triggers = home.triggers.filter { numbered($0.name) }
            var sets = home.actionSets.filter { numbered($0.name) }
            if installation == nil {
                // The oldest names have only a short tag, which isn't proof on its own: take a scene only if one
                // of these triggers uses it. Any other is left alone.
                let used = Set(triggers.flatMap(\.actionSets).map(\.uniqueIdentifier))
                sets.removeAll { !used.contains($0.uniqueIdentifier) }
            }
            // Names must be unique: two steps with one name can't be told apart.
            guard Set(triggers.map(\.name)).count == triggers.count, Set(sets.map(\.name)).count == sets.count else { return nil }
            func order<T>(_ items: [T], _ name: (T) -> String) -> [T] {
                items.sorted { (Int(name($0).dropFirst(prefix.count)) ?? 0) < (Int(name($1).dropFirst(prefix.count)) ?? 0) }
            }
            if let index = result.firstIndex(where: { $0.installationID == installation }) {
                let known = result[index]
                let newTriggers = triggers.filter { !known.triggers.contains($0.uniqueIdentifier) }
                let newSets = sets.filter { !known.sets.contains($0.uniqueIdentifier) }
                if newTriggers.isEmpty && newSets.isEmpty { continue }
                // A copy that was being built when the app stopped: a step made just before its id was written
                // down is taken in (it carries this unfinished copy's own id), so it can be removed.
                guard let installation, installation == pending?.newID, installation != saved?.installationID else { return nil }
                result[index].triggers += order(newTriggers, \.name).map(\.uniqueIdentifier)
                result[index].sets += order(newSets, \.name).map(\.uniqueIdentifier)
                continue
            }
            var generation = Automation.Generation(installationID: installation)
            let paired = triggers.count == sets.count && triggers.indices.allSatisfy { n in
                let name = prefix + String(n + 1)
                guard let trigger = triggers.first(where: { $0.name == name }),
                      let set = sets.first(where: { $0.name == name }) else { return false }
                return trigger.actionSets.map(\.uniqueIdentifier) == [set.uniqueIdentifier]
            }
            if paired {
                for n in triggers.indices {
                    let name = prefix + String(n + 1)
                    generation.triggers.append(triggers.first { $0.name == name }!.uniqueIdentifier)
                    generation.sets.append(sets.first { $0.name == name }!.uniqueIdentifier)
                }
            } else {
                // Unfinished, or a step was removed in Apple Home: every numbered step of this copy is still
                // its own (the name carries this automation's tag), so it can be repaired or removed, never left stuck.
                generation.triggers = order(triggers, \.name).map(\.uniqueIdentifier)
                generation.sets = order(sets, \.name).map(\.uniqueIdentifier)
            }
            result.append(generation)
        }
        let triggers = result.flatMap(\.triggers), sets = result.flatMap(\.sets)
        guard Set(result.map(\.installationID)) == ids, result.count == ids.count, Set(triggers).count == triggers.count, Set(sets).count == sets.count else { return nil }
        for trigger in home.triggers {
            let linked = trigger.actionSets.map(\.uniqueIdentifier)
            if let owner = result.first(where: { $0.triggers.contains(trigger.uniqueIdentifier) }) {
                guard linked.allSatisfy(owner.sets.contains) else { return nil }
            } else if linked.contains(where: sets.contains) { return nil }
        }
        return result
    }

    private func parts(of entry: AutomationStore.Replacement, in home: HMHome) -> Parts {
        let generations = entry.generations ?? []
        let triggers = Set(generations.flatMap(\.triggers)), sets = Set(generations.flatMap(\.sets))
        return Parts(triggers: home.triggers.filter { triggers.contains($0.uniqueIdentifier) },
                     sets: home.actionSets.filter { sets.contains($0.uniqueIdentifier) },
                     current: generations.first { $0.installationID == entry.oldID })
    }

    private func complete(_ automation: Automation, in parts: Parts) -> Bool {
        let chosen = automation.lightIDs.compactMap { services[$0] }
        guard !chosen.isEmpty, chosen.count == automation.lightIDs.count, let current = parts.current else { return false }
        let groups = automation.kind == .autoOff ? chosen.map { [$0] } : [chosen]
        let steps = Self.plan(for: automation)
        guard current.triggers.count == steps.count * groups.count, current.sets.count == current.triggers.count else { return false }
        for i in current.triggers.indices {
            guard let trigger = parts.triggers.first(where: { $0.uniqueIdentifier == current.triggers[i] }),
                  let set = parts.sets.first(where: { $0.uniqueIdentifier == current.sets[i] }),
                  trigger.actionSets.map(\.uniqueIdentifier) == [set.uniqueIdentifier] else { return false }
            let expected = groups[i / steps.count].flatMap { Self.actions(for: steps[i % steps.count].look, on: $0) }
            var remaining = Array(set.actions)
            guard !expected.isEmpty, expected.count == remaining.count else { return false }
            for action in expected {
                guard let write = action as? HMCharacteristicWriteAction<NSNumber>,
                      let match = remaining.firstIndex(where: {
                          guard let actual = $0 as? HMCharacteristicWriteAction<NSNumber> else { return false }
                          return actual.characteristic.uniqueIdentifier == write.characteristic.uniqueIdentifier &&
                                 actual.targetValue == write.targetValue
                      }) else { return false }
                remaining.remove(at: match)
            }
        }
        return true
    }

    private enum Reconciliation { case failed, pendingCleanup, complete }

    /// Switch off every other copy before starting the saved one. A new automation that was never
    /// saved has no steps to keep.
    @discardableResult
    private func reconcile(_ saved: Automation?, id: UUID, parts: Parts, in home: HMHome, switchingFrom previous: Automation? = nil,
                           stoppingForMissingLights: Bool = false) async -> Reconciliation {
        let keep = saved == nil ? nil : parts.current
        let current = saved == nil ? [] : parts.currentTriggers
        let stray = parts.triggers.filter { keep?.triggers.contains($0.uniqueIdentifier) != true }
        let sets = parts.sets.filter { keep?.sets.contains($0.uniqueIdentifier) != true }
        var possiblyOn = Set<UUID>()
        for trigger in stray where trigger.isEnabled {
            if !(await switchTriggers([trigger], to: false)) { possiblyOn.insert(trigger.uniqueIdentifier) }
        }
        let removed = await uninstall(Parts(triggers: stray, sets: sets), from: home)
        let enabled = saved.map { $0.enabled && complete($0, in: parts) } ?? false
        if !possiblyOn.isDisjoint(with: removed.remainingTriggers) {
            if !enabled { _ = await switchTriggers(current, to: false) }
            automationFailed("Some old steps may still be on. Check the automation in Apple Home.")
            return .failed
        }
        guard await switchTriggers(current, to: enabled) else {
            // Undo a failed switch from the list, but never undo a repair.
            if let previous, await switchTriggers(current, to: previous.enabled && complete(previous, in: parts)) {
                automationFailed("Apple Home couldn't change this automation. Try again in a moment.")
                return .failed
            }
            let on = current.filter(\.isEnabled).count
            automationFailed("Apple Home couldn't change every step. \(on) of \(current.count) steps are on. Check the automation in Apple Home.")
            return .failed
        }
        if stoppingForMissingLights, let saved {
            // Incomplete steps can stay off. Persist that state before finishing the journal.
            guard store(saved) else { return .failed }
        } else if previous == nil, let saved, !complete(saved, in: parts) {
            automationFailed("Some steps are missing. Check the automation in Apple Home.")
            return .failed
        }
        // A refusal to remove steps that are already off needn't stop us saving the switch.
        guard removed.sets else {
            automationFailed("The old steps are off, but Apple Home couldn't remove them all.")
            return .pendingCleanup
        }
        if previous == nil { finish(id, in: home.uniqueIdentifier) }
        return .complete
    }

    /// Leave the actions in place if any trigger still needs them.
    private func uninstall(_ parts: Parts, from home: HMHome) async -> (remainingTriggers: Set<UUID>, sets: Bool) {
        var remaining = Set<UUID>()
        for trigger in parts.triggers {
            do { try await perform { home.removeTrigger(trigger, completionHandler: $0) } }
            catch { remaining.insert(trigger.uniqueIdentifier) }
        }
        guard remaining.isEmpty else { return (remaining, false) }
        var ok = true
        for set in parts.sets {
            guard !home.triggers.contains(where: { trigger in
                trigger.actionSets.contains { $0.uniqueIdentifier == set.uniqueIdentifier }
            }) else { ok = false; continue }
            do { try await perform { home.removeActionSet(set, completionHandler: $0) } } catch { ok = false }
        }
        return (remaining, ok)
    }

    /// Build the whole replacement before touching the working copy.
    private func install(_ automation: Automation, repairing parts: Parts? = nil) async {
        if Demo.isDemo { _ = store(automation); return }
        guard loaded, status == .ready, let home else {
            automationFailed("Apple Home isn't available right now. Try again in a moment.")
            return
        }
        busy = true
        defer { busy = false }
        let previous = automations.first { $0.id == automation.id }
        // A light removed from Apple Home since is left out (it can't be chosen in the editor any more).
        var automation = automation
        automation.lightIDs = automation.lightIDs.filter { services[$0] != nil }
        let chosen = automation.lightIDs.compactMap { services[$0] }
        guard !chosen.isEmpty else {
            if let parts, var stopped = previous {
                // No repair is possible. Stop incomplete steps and remove any unfinished copy.
                stopped.enabled = false
                stopped.generation = parts.current
                await reconcile(stopped, id: stopped.id, parts: parts, in: home, stoppingForMissingLights: true)
            } else {
                automationFailed("Choose at least one light.")
            }
            return
        }
        let newID = UUID()
        guard var entry = change(for: automation.id, saved: previous, in: home, newID: newID),
              let index = entry.generations?.firstIndex(where: { $0.installationID == newID }) else { return }
        let old = self.parts(of: entry, in: home)
        automation.installationID = newID
        automation.homeID = home.uniqueIdentifier
        let prefix = Self.prefix(automation)
        var sets: [HMActionSet] = []
        var triggers: [HMTrigger] = []
        // Switch-off timers get a trigger per light, so switching on one light never switches on the others.
        let groups: [[HMService]] = automation.kind == .autoOff ? chosen.map { [$0] } : [chosen]
        var number = 0
        do {
            for group in groups {
                for step in Self.plan(for: automation) {
                    number += 1
                    let name = "\(prefix)\(number)"
                    let set: HMActionSet = try await withCheckedThrowingContinuation { continuation in
                        home.addActionSet(withName: name) { set, error in
                            if let set { continuation.resume(returning: set) } else { continuation.resume(throwing: error ?? HMError(.genericError)) }
                        }
                    }
                    sets.append(set)
                    entry.generations?[index].sets.append(set.uniqueIdentifier)
                    guard record(entry) else { throw HMError(.genericError) }
                    for service in group {
                        for action in Self.actions(for: step.look, on: service) {
                            try await perform { set.addAction(action, completionHandler: $0) }
                        }
                    }
                    let trigger = HMEventTrigger(name: name, events: step.events(group), end: step.endEvents,
                                                 recurrences: step.recurrences, predicate: step.predicate)
                    try await perform { home.addTrigger(trigger, completionHandler: $0) }
                    triggers.append(trigger)
                    entry.generations?[index].triggers.append(trigger.uniqueIdentifier)
                    guard record(entry) else { throw HMError(.genericError) }
                    try await perform { trigger.addActionSet(set, completionHandler: $0) }
                }
            }
            automation.generation = entry.generations?[index]
            let built = Parts(triggers: triggers, sets: sets, current: automation.generation)
            guard complete(automation, in: built) else { throw HMError(.genericError) }
            guard await switchTriggers(old.triggers, to: false) else { throw HMError(.genericError) }
            if automation.enabled, !(await switchTriggers(triggers, to: true)) { throw HMError(.genericError) }

            // Keep the old steps until the new list is safely saved.
            guard store(automation) else { throw HMError(.genericError) }
        } catch {
            automationFailed("Couldn't save this automation. Try again in a moment.")
            let all = Parts(triggers: old.triggers + triggers, sets: old.sets + sets, current: old.current)
            await reconcile(previous, id: entry.id, parts: all, in: home)
            return
        }

        if await uninstall(old, from: home).sets {
            self.finish(entry.id, in: entry.homeID)
        } else {
            automationFailed("Your changes are saved, but Apple Home couldn't remove all the old steps. They are switched off.")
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
            let on = Step(look: Look(on: true, brightness: automation.endBrightness, kelvin: automation.kelvin),
                          events: { _ in [HMCalendarEvent(fire: fire)] }, recurrences: days)
            guard automation.minutes > 0 else { return [on] }
            // The switch-off is its own step at its own time. (Apple Home's "put back after a while" was
            // seen not to happen: the bathroom lamp stayed on after its 5:35 switch-on.)
            let (offAt, offDays) = at(start + automation.minutes)
            return [on, Step(look: Look(on: false), events: { _ in [HMCalendarEvent(fire: offAt)] }, recurrences: offDays)]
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

    // MARK: Pretend home for screenshots and tests

    /// Apple Home as Ian has it: his eight WiZ bulbs (under their Apple Home names, which differ from
    /// Lumen's), the Govee lamp and the Kasa plug.
    static let iansSetup: [Light] = {
        let wiz = ["Desk Lamp", "Bedside", "Reading Lamp", "Tall Lamp", "Lantern", "Floor Lamp", "Ceiling", "Hall"]
        let rooms = ["Bedroom", "Bedroom", "Bedroom", "Bedroom", "Living Room", "Living Room", "Living Room", "Hall"]
        var all = wiz.indices.map { index in
            Light(id: "\(index + 1)", name: wiz[index], room: rooms[index], dimmable: true, warmth: true, isOn: true,
                  colour: true, brightness: 100, maker: "WiZ")
        }
        all.append(Light(id: "9", name: "Bathroom", room: "Bathroom", dimmable: true, warmth: true, isOn: true, colour: true,
                         brightness: 70, hue: 280, saturation: 80, maker: "Shenzhen Qianyan Technology"))
        all.append(Light(id: "10", name: "Desk plug", room: "Bedroom", dimmable: false, warmth: false, isPlug: true, isOn: true, maker: "TP-Link"))
        return all
    }()

    /// Counts every change sent to Apple Home, so the self-test can prove home control never uses it.
    private(set) var writesSent = 0

    /// For the self-test: pretend Apple Home has these lights.
    func pretend(_ lights: [Light]) {
        pretending = true
        self.lights = lights
        status = .ready
    }
    @ObservationIgnored private var pretending = false

    private func startDemo() {
        status = .ready
        homeName = "Home"
        lights = Self.iansSetup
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
            if status.contains(.determined) && !status.contains(.authorized) {
                self.status = .notAllowed
                return
            }
            self.refresh()
        }
    }
}

extension HomeHub: HMAccessoryDelegate {
    nonisolated func accessory(_ accessory: HMAccessory, service: HMService, didUpdateValueFor characteristic: HMCharacteristic) {
        Task { @MainActor in
            guard let id = self.serviceID(for: characteristic) else { return }
            let was = self.light(id)
            self.apply(characteristic, to: id)
            // Counted only if it really changed something and Lumen isn't writing to it (Apple Home also
            // reports Lumen's own writes back).
            // (Per setting: a colour changed in the Home app while Lumen sets the brightness still counts.)
            if !self.writing.contains(id + characteristic.characteristicType), self.light(id) != was {
                self.outsideReports[id, default: 0] += 1
            }
        }
    }
}

/// Lets exactly one of several racing callbacks through (a reply or its time limit).
final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    var isDone: Bool { lock.lock(); defer { lock.unlock() }; return done }
    func claim() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if done { return false }
        done = true
        return true
    }
}
