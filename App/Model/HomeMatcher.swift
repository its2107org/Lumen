import Foundation

/// Works out which of Lumen's Wi-Fi lights is which light in Apple Home, so each light shows once, takes its
/// Apple Home name and room, and can be switched away from home.
///
/// First by serial number (WiZ often uses the light's hardware address). For the rest, Lumen nudges one
/// lit Apple Home light a few per cent dimmer and sees which Wi-Fi light changed, then puts it back. It never
/// switches a light on or off to do this.
@MainActor
enum HomeMatcher {
    private(set) static var isRunning = false
    private static let triedKey = "lumen.matchTried"

    /// Runs if there's anything left to match. `force` also retries Apple Home lights that didn't match before.
    @discardableResult
    static func run(force: Bool = false) async -> Int {
        let hub = HomeHub.shared
        let model = LightsModel.shared
        guard !isRunning, !Demo.isDemo, !ProcessInfo.processInfo.arguments.contains("-LumenSelfTest"),
              hub.status == .ready else { return 0 }
        isRunning = true
        defer { isRunning = false }
        // Only at home: it compares what the lights say over Wi-Fi (and a Govee lamp is linked only once it's
        // known to be ours).
        for _ in 0..<20 where !model.isHome { try? await Task.sleep(for: .milliseconds(500)) }
        guard model.isHome else { return 0 }
        model.linkGoveeToHome()

        // Apple Home lights that didn't match, with how many times they've been tried (given up after 3).
        var attempts = (UserDefaults.standard.dictionary(forKey: triedKey) as? [String: Int]) ?? [:]
        if force { attempts = [:] }
        var matched = 0

        func unmatchedBulbs() -> [Bulb] {
            model.bulbs.filter { !LightLink.isGovee($0.id) && $0.reachable && hub.links[$0.id] == nil && hub.twin(named: $0.name) == nil }
        }
        func candidates() -> [HomeHub.Light] {
            let linked = Set(hub.links.values)
            let named = Set(model.bulbs.compactMap { hub.twin(named: $0.name)?.id })
            // Only WiZ lights in Apple Home can be one of Lumen's WiZ lights (unknown makers are tried too).
            return hub.lights.filter {
                !$0.isPlug && !linked.contains($0.id) && !named.contains($0.id)
                    && ($0.isWiZ || $0.maker.isEmpty) && attempts[$0.id, default: 0] < 3
            }
        }
        guard !unmatchedBulbs().isEmpty, !candidates().isEmpty else { return 0 }

        // 1. Serial numbers.
        for light in candidates() {
            guard let serial = await hub.serialNumber(light.id) else { continue }
            let hex = serial.lowercased().filter(\.isHexDigit)
            guard hex.count >= 6 else { continue }
            if let bulb = unmatchedBulbs().first(where: { hex.contains($0.id) || (hex.count >= 12 && $0.id.hasSuffix(String(hex.suffix(6)))) }) {
                adopt(bulb, as: light)
                matched += 1
            }
        }

        // 2. A small nudge, one Apple Home light at a time, only while Ian isn't changing anything.
        for candidate in candidates() {
            let bulbs = unmatchedBulbs()
            if bulbs.isEmpty { break }
            for _ in 0..<20 where !model.isIdle { try? await Task.sleep(for: .milliseconds(500)) }
            guard model.isIdle, model.isHome else { break }
            // Apple Home's remembered values can be stale, so read the light now before touching it.
            guard let light = await hub.readNow(candidate.id) else { continue }
            // Never switch a light on to tell which it is (that's a visible flash): only a small dimmer
            // nudge on a light that's already on. Off lights wait for a time they're on.
            guard light.isOn, light.dimmable else { continue }
            // Two readings half a second apart: a light that changes by itself can't be judged.
            let first = await readings(bulbs)
            try? await Task.sleep(for: .milliseconds(500))
            let before = await readings(bulbs)
            let steady = bulbs.map(\.id).filter { first[$0] != nil && first[$0] == before[$0] }
            let level = light.brightness
            let nudged = level >= 50 ? level - 6 : level + 6
            // Anything changed by Ian meanwhile (in Lumen or in Apple Home) spoils the comparison: no match then.
            let counterBefore = model.changeCounter
            hub.setBrightness(light.id, nudged)
            var changed: [String] = []
            for _ in 0..<8 {
                try? await Task.sleep(for: .milliseconds(500))
                let after = await readings(bulbs)
                changed = steady.filter { id in after[id] != nil && after[id] != before[id] }
                if !changed.isEmpty { break }
            }
            // Put it back exactly as it was (unless it's been changed since: that change stays).
            let untouched = model.changeCounter == counterBefore && hub.light(light.id)?.brightness == nudged
                && hub.light(light.id)?.isOn == true
            if untouched { hub.setBrightness(light.id, level) }
            if untouched, changed.count == 1, let bulb = model.bulb(changed[0]) {
                adopt(bulb, as: light)
                attempts[light.id] = nil
                matched += 1
            } else if untouched {
                attempts[light.id, default: 0] += 1
            } else {
                break
            }
            try? await Task.sleep(for: .milliseconds(800))
        }
        UserDefaults.standard.set(attempts, forKey: triedKey)
        return matched
    }

    /// The settings that show how a light looks, from its own report.
    private static func readings(_ bulbs: [Bulb]) async -> [String: String] {
        await withTaskGroup(of: (String, String?).self) { group in
            for bulb in bulbs {
                group.addTask {
                    guard let pilot = await WizLink.getPilot(bulb.address) else { return (bulb.id, nil) }
                    let keys = ["state", "dimming", "r", "g", "b", "c", "w", "temp", "sceneId"]
                    return (bulb.id, keys.map { "\($0)=\(pilot[$0].map { "\($0)" } ?? "-")" }.joined(separator: ","))
                }
            }
            var all: [String: String] = [:]
            for await (id, value) in group { if let value { all[id] = value } }
            return all
        }
    }

    /// Links the two and gives the Lumen light its Apple Home name (unless Ian named it himself) and room.
    private static func adopt(_ bulb: Bulb, as light: HomeHub.Light) {
        let hub = HomeHub.shared
        let model = LightsModel.shared
        hub.link(bulb.id, to: light.id)
        let isDefaultName = bulb.name.range(of: #"^(Light|Lamp)( \d+)?$"#, options: .regularExpression) != nil
        if isDefaultName { model.adoptName(bulb.id, light.name) }
        if !light.room.isEmpty && (isDefaultName || bulb.roomID == nil) {
            let room = model.rooms.first { $0.name.lowercased() == light.room.lowercased() }
                ?? model.addRoom(name: light.room, symbol: symbol(for: light.room))
            model.move(bulb.id, to: room.id)
        }
    }

    static func symbol(for room: String) -> String {
        let name = room.lowercased()
        if name.contains("bed") { return "bed.double.fill" }
        if name.contains("living") || name.contains("lounge") { return "sofa.fill" }
        if name.contains("bath") || name.contains("shower") { return "bathtub.fill" }
        if name.contains("kitchen") || name.contains("dining") { return "fork.knife" }
        if name.contains("office") || name.contains("study") { return "desktopcomputer" }
        if name.contains("hall") || name.contains("entr") { return "door.left.hand.open" }
        return "house.fill"
    }
}
