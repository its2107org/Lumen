import CryptoKit
import Foundation
import SwiftUI

/// Pretend homes for screenshots, and an automatic check against a pretend light (used by the build checks).
enum Demo {
    private static var arguments: [String] { ProcessInfo.processInfo.arguments }
    static var isDemo: Bool { arguments.contains { $0.hasPrefix("-LumenDemo") } }

    /// Runs before anything loads, so the app starts with the pretend home.
    @MainActor
    static func prepareIfRequested() {
        guard isDemo else { return }
        WizLink.offline = true
        HomeStore.demoHome = arguments.contains("-LumenDemoWelcome") ? HomeSetup() : sampleHome()
        LightsModel.shared.replaceHome(HomeStore.load())
    }

    @MainActor
    static func runIfRequested() async {
        if arguments.contains("-LumenSelfTest") {
            await SelfTest.run()
            return
        }
        if arguments.contains("-LumenRealCheck") {
            await RealCheck.run()
            return
        }
        guard isDemo else { return }
        try? await Task.sleep(for: .milliseconds(300))
        let model = LightsModel.shared
        let router = Router.shared
        let living = model.rooms.first
        let bedroom = model.rooms.dropFirst().first
        if arguments.contains("-LumenDemoRoom") { router.openRoom(living, tab: .white) }
        if arguments.contains("-LumenDemoColour") { router.openRoom(bedroom, tab: .colour) }
        if arguments.contains("-LumenDemoScenes") { router.openRoom(living, tab: .scenes) }
        if arguments.contains("-LumenDemoSettings") { router.sheet = .settings }
        if arguments.contains("-LumenDemoMood") { router.sheet = .newMood }
        if arguments.contains("-LumenDemoAutomations") { router.sheet = .automations }
        if arguments.contains("-LumenDemoCheck") { router.sheet = .checkLights }
        if arguments.contains("-LumenDemoCombine"), let bedroom {
            // Two bulbs in one lamp: the bedside pair combined into one light.
            let pair = model.bulbs(in: bedroom)
            if pair.count >= 2 {
                model.combine(pair[1].id, into: pair[0].id)
                router.sheet = .lightSettings(pair[0].id)
            }
        }
    }

    static func sampleHome() -> HomeSetup {
        let living = Room(id: UUID(uuidString: "11111111-1111-1111-1111-111111111111")!, name: "Living room", symbol: "sofa.fill")
        let bedroom = Room(id: UUID(uuidString: "22222222-2222-2222-2222-222222222222")!, name: "Bedroom", symbol: "bed.double.fill")
        let kitchen = Room(id: UUID(uuidString: "33333333-3333-3333-3333-333333333333")!, name: "Kitchen", symbol: "cooktop.fill")

        func bulb(_ number: Int, _ name: String, _ room: Room, _ kind: LightKind, _ state: LightState) -> Bulb {
            Bulb(id: String(format: "a8bb50%06d", number), name: name, address: "192.168.1.\(40 + number)", kind: kind,
                 model: kind == .colour ? "ESP01_SHRGB1C_31" : "ESP06_SHDW9_01", minKelvin: 2200, maxKelvin: 6500,
                 roomID: room.id, state: state, reachable: true, signal: -55)
        }

        let bulbs = [
            bulb(1, "Floor lamp", living, .colour, LightState(on: true, brightness: 70, mode: .white(kelvin: 2700))),
            bulb(2, "Sofa lamp", living, .colour, LightState(on: true, brightness: 55, mode: .white(kelvin: 2400))),
            bulb(3, "Ceiling", living, .colour, LightState(on: false, brightness: 100, mode: .white(kelvin: 4000))),
            bulb(4, "Bookshelf", living, .colour, LightState(on: true, brightness: 40, mode: .colour(red: 255, green: 110, blue: 30))),
            bulb(5, "Bedside left", bedroom, .colour, LightState(on: true, brightness: 35, mode: .colour(red: 150, green: 60, blue: 255))),
            bulb(6, "Bedside right", bedroom, .colour, LightState(on: true, brightness: 35, mode: .colour(red: 255, green: 60, blue: 160))),
            bulb(7, "Pendant", kitchen, .colour, LightState(on: true, brightness: 100, mode: .white(kelvin: 4000))),
            bulb(8, "Under cabinets", kitchen, .dimmable, LightState(on: false, brightness: 80, mode: .white(kelvin: 2700)))
        ]

        func settings(_ pairs: [(Int, LightState)]) -> [String: LightState] {
            Dictionary(uniqueKeysWithValues: pairs.map { (bulbs[$0.0 - 1].id, $0.1) })
        }

        let moods = [
            Mood(id: UUID(), name: "Evening", symbol: "moon.stars.fill", settings: settings([
                (1, LightState(on: true, brightness: 60, mode: .white(kelvin: 2400))),
                (2, LightState(on: true, brightness: 45, mode: .white(kelvin: 2200))),
                (4, LightState(on: true, brightness: 40, mode: .colour(red: 255, green: 110, blue: 30)))
            ])),
            Mood(id: UUID(), name: "Film night", symbol: "film.fill", settings: settings([
                (1, LightState(on: false, brightness: 30, mode: .white(kelvin: 2200))),
                (3, LightState(on: false, brightness: 30, mode: .white(kelvin: 2200))),
                (4, LightState(on: true, brightness: 20, mode: .colour(red: 40, green: 80, blue: 255)))
            ])),
            Mood(id: UUID(), name: "Fireside", symbol: "flame.fill", settings: settings([
                (1, LightState(on: true, brightness: 50, mode: .scene(id: 5, speed: 100))),
                (2, LightState(on: true, brightness: 50, mode: .scene(id: 29, speed: 100)))
            ])),
            Mood(id: UUID(), name: "Bright", symbol: "sun.max.fill", settings: settings([
                (1, LightState(on: true, brightness: 100, mode: .white(kelvin: 4500))),
                (3, LightState(on: true, brightness: 100, mode: .white(kelvin: 4500)))
            ]))
        ]
        return HomeSetup(bulbs: bulbs, rooms: [living, bedroom, kitchen], moods: moods)
    }
}

/// End-to-end check against a pretend WiZ light running on the build machine: finds it, reads it,
/// changes it, and writes the result to Documents/selftest.json.
enum SelfTest {
    @MainActor
    static func run() async {
        var report: [String: Any] = [:]
        var problems: [String] = []
        let model = LightsModel.shared

        // Model-name parsing and message building.
        if LightKind(moduleName: "ESP01_SHRGB1C_31") != .colour { problems.append("colour model not recognised") }
        if LightKind(moduleName: "ESP15_SHTW1_01I") != .tunableWhite { problems.append("tunable white model not recognised") }
        if LightKind(moduleName: "ESP06_SHDW9_01") != .dimmable { problems.append("dimmable model not recognised") }
        let warm = LightState(on: true, brightness: 5, mode: .white(kelvin: 2700)).pilotParams(for: .tunableWhite)
        if warm["dimming"] as? Int != 10 || warm["temp"] as? Int != 2700 { problems.append("white message wrong: \(warm)") }
        // A colour-and-white mix (as a real light reported it) keeps its exact channels and dimmer, so
        // putting it back is exact, and changing brightness only changes the dimmer.
        let mixed = LightState(pilot: ["state": true, "dimming": 100, "r": 78, "g": 35, "b": 0, "c": 15, "w": 125, "sceneId": 0])
        if mixed.brightness != 100 || mixed.mix != [78, 35, 0, 15, 125] { problems.append("mixed light read wrong: \(mixed)") }
        // A rescaled mix saved by an older version is dropped, never sent back.
        if let saved = try? JSONEncoder().encode(mixed),
           var json = try? JSONSerialization.jsonObject(with: saved) as? [String: Any] {
            if json["channels"] == nil { problems.append("mix not saved under its new name") }
            json["mix"] = json.removeValue(forKey: "channels")
            if let old = try? JSONSerialization.data(withJSONObject: json),
               let decoded = try? JSONDecoder().decode(LightState.self, from: old) {
                if decoded.mix != nil { problems.append("old saved mix kept") }
            } else { problems.append("old saved light state no longer loads") }
            if (try? JSONDecoder().decode(LightState.self, from: saved))?.mix != mixed.mix { problems.append("saved mix doesn't load back") }
        }
        // Warm white made from the white channel alone reads as a warm white at the dimmer's level, and goes back as it was.
        let whiteOnly = LightState(pilot: ["state": true, "dimming": 70, "r": 0, "g": 0, "b": 0, "c": 0, "w": 140, "sceneId": 0])
        if whiteOnly.brightness != 70 || whiteOnly.summary != WhitePreset.name(for: 2700) { problems.append("white-channel light read wrong: \(whiteOnly)") }
        let whiteBack = whiteOnly.pilotParams(for: .colour)
        if whiteBack["w"] as? Int != 140 || whiteBack["c"] as? Int != 0 || whiteBack["r"] as? Int != 0 || whiteBack["temp"] != nil || whiteBack["dimming"] as? Int != 70 {
            problems.append("white-channel light not put back exactly: \(whiteBack)")
        }
        // A mood's "off" only switches off: it never leaves a light owing the look it had when the mood was saved
        // (Ian's report: lights came back red after All off and on).
        let moodOff = LightState(on: false, brightness: 30, mode: .colour(red: 255, green: 0, blue: 0))
        if moodOff.change != .power(false) { problems.append("a mood's off carries a look") }
        var warmOff = LightState(on: false, brightness: 15, mode: .white(kelvin: 2700))
        warmOff.lookPending = true
        let redHeld = LightState(pilot: ["state": false, "r": 255, "g": 0, "b": 0, "sceneId": 0], fallback: warmOff)
        if redHeld.lookPending != true || redHeld.mode != warmOff.mode { problems.append("owed look lost while off: \(redHeld)") }
        let warmHeld = LightState(pilot: ["state": false, "temp": 2700, "dimming": 15, "sceneId": 0], fallback: warmOff)
        if warmHeld.lookPending != nil { problems.append("owed look kept although the light already holds it") }
        // Holding the same white but brighter still owes the dimmer look (it would come on brighter otherwise).
        let brighterHeld = LightState(pilot: ["state": false, "temp": 2700, "dimming": 80, "sceneId": 0], fallback: warmOff)
        if brighterHeld.lookPending != true || brighterHeld.brightness != 15 { problems.append("owed look dropped although the light holds it brighter") }
        let silent = LightState(pilot: ["state": false], fallback: warmOff)
        if silent.lookPending != true { problems.append("owed look dropped on a reading without a look") }
        // Put back off in another look: the look goes with "off" (stored while dark), never without a state.
        let preset = warmOff.presetParams(for: .colour)
        if preset?["state"] as? Bool != false || preset?["temp"] as? Int != 2700 || preset?["dimming"] as? Int != 15 { problems.append("off look preset wrong: \(String(describing: preset))") }
        let offBulb = Bulb(id: "y", name: "y", address: "127.0.0.1", kind: .colour, model: "", minKelvin: 2200, maxKelvin: 6500,
                           roomID: nil, state: LightState(on: false, brightness: 40, mode: .colour(red: 255, green: 0, blue: 0)), reachable: true, signal: nil)
        let putBack = LightChange.state(LightState(on: false, brightness: 15, mode: .white(kelvin: 2700)))
        let putBackParams = putBack.params(for: offBulb, newState: putBack.applied(to: offBulb))
        if putBackParams["state"] as? Bool != false || putBackParams["temp"] as? Int != 2700 { problems.append("put back off doesn't store its look: \(putBackParams)") }
        if let oldMark = try? JSONDecoder().decode(LightState.self, from: Data(#"{"on":false,"brightness":20,"mode":{"white":{"kelvin":2700}},"lookPending":true}"#.utf8)),
           oldMark.lookPending != nil { problems.append("old saved owed-look mark kept") }
        // The bench's direct put-back never mixes looks or names scene 0 (the lights refuse that).
        let backMix = RealCheck.restoreParams(["state": true, "sceneId": 0, "dimming": 70, "r": 78, "g": 35, "b": 0, "c": 15, "w": 125])
        if backMix["sceneId"] != nil || backMix["temp"] != nil || backMix["w"] as? Int != 125 { problems.append("direct put-back wrong: \(backMix)") }
        let backWhite = RealCheck.restoreParams(["state": true, "sceneId": 0, "dimming": 100, "temp": 5000])
        if backWhite["sceneId"] != nil || backWhite["r"] != nil || backWhite["temp"] as? Int != 5000 { problems.append("direct put-back wrong: \(backWhite)") }
        let echoed = mixed.pilotParams(for: .colour)
        if echoed["r"] as? Int != 78 || echoed["g"] as? Int != 35 || echoed["c"] as? Int != 15 || echoed["w"] as? Int != 125
            || echoed["dimming"] as? Int != 100 { problems.append("mixed light not put back exactly: \(echoed)") }
        let dimmer = LightChange.brightness(80).applied(to: mixed, kind: .colour)
        let mixBulb = Bulb(id: "x", name: "x", address: "127.0.0.1", kind: .colour, model: "", minKelvin: 2200, maxKelvin: 6500,
                           roomID: nil, state: mixed, reachable: true, signal: nil)
        let mixParams = LightChange.brightness(80).params(for: mixBulb, newState: dimmer)
        if mixParams["w"] != nil || mixParams["dimming"] as? Int != 80 { problems.append("mixed brightness message wrong: \(mixParams)") }
        // Below 10%: WiZ colour bulbs and the lamp take the dimmer itself down to 1 (as Apple Home does); the
        // look (temperature or exact mix) is untouched.
        let lowWhite = LightChange.brightness(5).applied(to: .default, kind: .colour).pilotParams(for: .colour)
        if lowWhite["dimming"] as? Int != 5 || lowWhite["temp"] as? Int != 2700 { problems.append("5% white message wrong: \(lowWhite)") }
        let lowMixed = LightChange.brightness(5).applied(to: mixed, kind: .colour)
        let lowMixParams = LightChange.brightness(5).params(for: mixBulb, newState: lowMixed)
        if lowMixParams["dimming"] as? Int != 5 || lowMixParams["w"] != nil { problems.append("5% mixed message wrong: \(lowMixParams)") }
        let lowFull = lowMixed.pilotParams(for: .colour)
        if lowFull["dimming"] as? Int != 5 || lowFull["w"] as? Int != 125 || lowFull["r"] as? Int != 78 { problems.append("5% mixed look wrong: \(lowFull)") }
        let lowRead = LightState(pilot: ["state": true, "dimming": 5, "r": 78, "g": 35, "b": 0, "c": 15, "w": 125, "sceneId": 0], fallback: mixed)
        if lowRead.brightness != 5 || lowRead.mix != mixed.mix { problems.append("5% reading wrong: \(lowRead.brightness)") }
        let oneRead = LightState(pilot: ["state": true, "dimming": 1, "temp": 2200, "sceneId": 0])
        if oneRead.brightness != 1 { problems.append("1% (as Apple Home sets it) read as \(oneRead.brightness)%") }
        if LightChange.brightness(5).applied(to: .default, kind: .dimmable).brightness != 10 { problems.append("white-only bulb went below 10%") }
        // A room's slider: down keeps each light's share; up to the top brings every light to 100%.
        let down = LightsModel.roomLevels(ids: ["a", "b", "c"], startLevels: ["a": 100, "b": 50], lead: 100, level: 50)
        if down != ["a": 50, "b": 25, "c": 50] { problems.append("room slider down wrong: \(down)") }
        let top = LightsModel.roomLevels(ids: ["a", "b"], startLevels: ["a": 70, "b": 35], lead: 70, level: 100)
        if top != ["a": 100, "b": 100] { problems.append("room slider to the top left a light behind: \(top)") }
        let back = LightsModel.roomLevels(ids: ["a", "b"], startLevels: ["a": 70, "b": 35], lead: 70, level: 70)
        if back != ["a": 70, "b": 35] { problems.append("room slider back to start not exact: \(back)") }
        let lowLamp = LightChange.brightness(3).applied(to: .default, kind: .lamp).pilotParams(for: .lamp)
        if lowLamp["dimming"] as? Int != 3 { problems.append("lamp 3% message wrong: \(lowLamp)") }
        let lowScene = LightChange.brightness(5).applied(to: LightState(on: true, brightness: 50, mode: .scene(id: 6, speed: 100)), kind: .colour)
        if lowScene.brightness != 10 { problems.append("scene went below 10%") }
        if WizScene.available(for: [.colour, .lamp]).isEmpty { problems.append("no scenes in a room with a WiZ light and the Govee lamp") }
        if !WizScene.available(for: [.lamp, .plug]).isEmpty { problems.append("scenes offered with no light that does them") }
        var sceneHome = HomeSetup()
        sceneHome.bulbs = [mixBulb, Bulb(id: "plug", name: "Plug", address: "127.0.0.1", kind: .plug, model: "", minKelvin: 2200, maxKelvin: 6500,
                                         roomID: nil, state: .default, reachable: true, signal: nil)]
        sceneHome.bulbs[1].joinedTo = mixBulb.id
        let sceneChanges = sceneHome.playable(sceneHome.withPartners([mixBulb.id: .mode(.scene(id: 6, speed: 100))]))
        if sceneChanges["plug"] != nil || sceneChanges[mixBulb.id] == nil { problems.append("scene reached a combined plug: \(sceneChanges.keys.sorted())") }
        var sceneBulb = mixBulb
        sceneBulb.state = LightState(on: true, brightness: 50, mode: .scene(id: 6, speed: 100))
        let sceneLow = LightChange.brightness(5).params(for: sceneBulb, newState: lowScene)
        if sceneLow["dimming"] as? Int != 10 { problems.append("scene at 5% sent dimmer \(sceneLow["dimming"] ?? "-") (WiZ takes 10 to 100)") }
        let moodLow = LightChange.state(LightState(on: true, brightness: 4, mode: .white(kelvin: 2700))).applied(to: .default, kind: .dimmable)
        if moodLow.brightness != 10 { problems.append("mood took a white-only bulb to \(moodLow.brightness)%") }
        if dimmer.brightness != 80 || dimmer.mix != mixed.mix { problems.append("mixed brightness changed the mix") }

        // Discovery. If the build machine blocks the network search, fall back to asking it directly.
        await model.findLights()
        let searchWorked = !model.bulbs.isEmpty
        report["networkSearchFoundIt"] = searchWorked
        if !searchWorked { await model.findLights(extraAddress: "127.0.0.1") }
        report["found"] = model.bulbs.map { ["name": $0.name, "address": $0.address, "kind": $0.kind.rawValue, "model": $0.model, "range": "\($0.minKelvin)-\($0.maxKelvin)"] }
        guard let bulb = model.bulbs.first else {
            problems.append("no light found (own address \(LocalNetwork.ownAddress() ?? "none"), \(LocalNetwork.neighbourAddresses().count) addresses searched)")
            finish(report, problems)
            return
        }
        if bulb.kind != .colour { problems.append("pretend light should be colour, got \(bulb.kind)") }
        if bulb.minKelvin != 2200 { problems.append("white range not read: \(bulb.minKelvin)") }

        // Instant on and off (the lights' own fade setting).
        let fade = await model.setFade(milliseconds: 0)
        if fade.done != fade.total { problems.append("fade setting not applied: \(fade)") }
        _ = await model.setFade(milliseconds: 500)

        // Changes.
        let room = model.addRoom(name: "Test room", symbol: "sofa.fill")
        model.move(bulb.id, to: room.id)
        HomeStore.finishSaving()
        var home = HomeStore.load()
        home = await LightControl.apply(.mode(.colour(red: 255, green: 0, blue: 128)), to: [bulb.id], in: home)
        home = await LightControl.apply(.brightness(42), to: [bulb.id], in: home)
        HomeStore.save(home)
        let pilot = await WizLink.getPilot(bulb.address)
        var after: [String: String] = [:]
        for (key, value) in pilot ?? [:] { after[key] = "\(value)" }
        report["after"] = after
        if pilot?["r"] as? Int != 255 || pilot?["b"] as? Int != 128 {
            let raw = await WizLink.send("getPilot", to: bulb.address, schedule: WizLink.patientSchedule)
            let saved = HomeStore.load().bulbs.first { $0.id == bulb.id }
            problems.append("colour not applied: \(String(describing: pilot)) at \(bulb.address), saved \(saved?.address ?? "-") \(String(describing: saved?.issue)), read again: \(raw)")
        }
        if pilot?["dimming"] as? Int != 42 { problems.append("brightness not applied") }

        // Shortcut-style actions.
        let turnedOn = await LightControl.toggleRoom(room.id.uuidString).on
        if turnedOn { problems.append("toggle should have switched the room off") }
        let offPilot = await WizLink.getPilot(bulb.address)
        if offPilot?["state"] as? Bool != false { problems.append("toggle off not applied") }
        await LightControl.setRoom(RoomEntity.everywhereID, .mode(.scene(id: 5, speed: 150)))
        let scenePilot = await WizLink.getPilot(bulb.address)
        if scenePilot?["sceneId"] as? Int != 5 || scenePilot?["speed"] as? Int != 150 { problems.append("scene not applied") }

        // Widget brightness steps and colour swatches.
        await LightControl.setRoom(room.id.uuidString, .brightness(47))
        await LightControl.stepRoom(room.id.uuidString, by: 10)
        let upPilot = await WizLink.getPilot(bulb.address)
        if upPilot?["dimming"] as? Int != 50 { problems.append("brighter step wrong: \(String(describing: upPilot?["dimming"]))") }
        await LightControl.stepRoom(room.id.uuidString, by: -10)
        await LightControl.stepRoom(room.id.uuidString, by: -10)
        let downPilot = await WizLink.getPilot(bulb.address)
        if downPilot?["dimming"] as? Int != 30 { problems.append("dimmer step wrong: \(String(describing: downPilot?["dimming"]))") }
        _ = try? await WidgetColourIntent(roomID: room.id.uuidString, kelvin: 0, red: 40, green: 80, blue: 255).perform()
        await WidgetPending.finished()
        let swatchPilot = await WizLink.getPilot(bulb.address)
        if swatchPilot?["b"] as? Int != 255 || swatchPilot?["g"] as? Int != 80 { problems.append("colour swatch not applied") }
        _ = try? await WidgetBrightnessIntent(roomID: room.id.uuidString, level: 80).perform()
        await WidgetPending.finished()
        let levelPilot = await WizLink.getPilot(bulb.address)
        if levelPilot?["dimming"] as? Int != 80 { problems.append("brightness level not applied") }
        // Widget On, then a level straight after: the level mustn't be dropped as if the On were a newer change.
        await LightControl.setRoom(room.id.uuidString, .power(false))
        let quickRoom = room.id.uuidString
        let toggled = Task { _ = try? await WidgetToggleRoomIntent(roomID: quickRoom).perform() }
        try? await Task.sleep(for: .milliseconds(30))
        _ = try? await WidgetBrightnessIntent(roomID: quickRoom, level: 50).perform()
        await toggled.value
        await WidgetPending.finished()
        let quickPilot = await WizLink.getPilot(bulb.address)
        if quickPilot?["state"] as? Bool != true || quickPilot?["dimming"] as? Int != 50 {
            problems.append("widget On then 50% straight after: \(String(describing: quickPilot?["state"])) \(String(describing: quickPilot?["dimming"]))")
        }
        _ = try? await WidgetBrightnessIntent(roomID: room.id.uuidString, level: 80).perform()
        await WidgetPending.finished()
        let info = RoomInfo.make(roomID: room.id.uuidString, name: room.name, symbol: room.symbol, home: HomeStore.load())
        if info.brightness != 80 || !info.isOn { problems.append("widget shows wrong brightness: \(info.brightness)") }
        let picked = LightControl.ids(forRoom: LightControl.lightsPrefix + bulb.id + ",missing", in: HomeStore.load())
        if picked != [bulb.id] { problems.append("picked lights not matched: \(picked)") }
        await LightControl.stepRoom(LightControl.lightsPrefix + bulb.id, by: -10)
        let pickedPilot = await WizLink.getPilot(bulb.address)
        if pickedPilot?["dimming"] as? Int != 70 { problems.append("picked-lights widget step wrong") }
        report["widgetChecks"] = problems.isEmpty ? "passed" : "failed"

        // Unreliable Wi-Fi: four pretend lights that ignore a third of their messages must all be
        // found, and every switch must reach every one of them.
        var flaky: [WizLink.Found] = []
        for await light in WizLink.search(extraAddresses: (2...5).map { "127.0.0.\($0)" }, minimumDuration: 3) where light.address.hasPrefix("127.0.0.") && light.address != "127.0.0.1" {
            flaky.append(light)
        }
        report["flakyFound"] = flaky.count
        if flaky.count != 4 { problems.append("found \(flaky.count) of 4 unreliable lights") }
        var flakyHome = HomeSetup()
        flakyHome.bulbs = flaky.map { light in
            Bulb(id: light.mac, name: light.mac, address: light.address, kind: .colour, model: "", minKelvin: 2200, maxKelvin: 6500,
                 roomID: nil, state: .default, reachable: true, signal: nil)
        }
        var misses = 0
        for round in 0..<8 {
            let on = round % 2 == 0
            flakyHome = await LightControl.apply(.power(on), to: flakyHome.bulbs.map(\.id), in: flakyHome)
            for bulb in flakyHome.bulbs {
                var reply: [String: Any]?
                for _ in 0..<5 where reply == nil { reply = await WizLink.getPilot(bulb.address) }
                if reply?["state"] as? Bool != on { misses += 1 }
            }
        }
        report["flakyMisses"] = misses
        if misses > 0 { problems.append("\(misses) of 32 switches didn't reach an unreliable light") }

        await newFirmwareChecks(&report, &problems, flakyHome: flakyHome)
        await goveeChecks(&report, &problems)
        await iansSetupChecks(&report, &problems, realBulbID: bulb.id)
        await hubChecks(&report, &problems, light: bulb)
        await dragDownAndUpCheck(&report, &problems, light: bulb)

        // Two bulbs in one lamp: combined, they show as one tile and always change together.
        do {
            var pair = HomeSetup()
            let room = Room(id: UUID(), name: "Lamp room", symbol: "lamp.floor.fill")
            pair.rooms = [room]
            func make(_ id: String, _ joined: String?) -> Bulb {
                var bulb = Bulb(id: id, name: id, address: "", kind: .colour, model: "", minKelvin: 2200, maxKelvin: 6500,
                                roomID: room.id, state: .default, reachable: true, signal: nil)
                bulb.joinedTo = joined
                return bulb
            }
            pair.bulbs = [make("lead", nil), make("second", "lead"), make("other", nil)]
            if pair.bulbs(in: room).map(\.id) != ["lead", "other"] { problems.append("combined bulb still listed on its own") }
            if Set(pair.withPartners(["lead"])) != ["lead", "second"] { problems.append("combined bulb not included with its light") }
            if Set(LightControl.ids(forRoom: LightControl.lightsPrefix + "lead", in: pair)) != ["lead", "second"] { problems.append("widget pick misses the combined bulb") }
            if pair.withPartners(["lead": LightChange.power(false)])["second"] != .power(false) { problems.append("combined bulb doesn't get the change") }
            if pair.shownBulbs.count != 2 { problems.append("combined bulbs shown twice") }
        }
        let litPair = model.bulbs.filter { !LightLink.isGovee($0.id) && $0.reachable && $0.joinedTo == nil }.prefix(2).map(\.id)
        if litPair.count == 2 {
            model.combine(litPair[1], into: litPair[0])
            try? await Task.sleep(for: .seconds(3))
            for turnOn in [false, true] {
                model.apply(.power(turnOn), to: [litPair[0]])
                try? await Task.sleep(for: .seconds(4))
                for id in litPair {
                    guard let bulb = model.bulb(id) else { continue }
                    var state: Bool?
                    for _ in 0..<5 where state == nil { state = await WizLink.getPilot(bulb.address)?["state"] as? Bool }
                    if state != turnOn { problems.append("combined bulb \(bulb.name) didn't switch \(turnOn ? "on" : "off") with its light") }
                }
            }
            if MainPage.tiles().contains(where: { $0.id == litPair[1] }) { problems.append("combined bulb has its own tile") }
            model.separate(litPair[1])
            report["combineChecks"] = "ran"
        }

        // The bench's pressure test, against the pretend lights (one set to a colour-and-white mix, as Ian's are).
        _ = await WizLink.send("setPilot", params: ["state": true, "dimming": 70, "r": 78, "g": 35, "b": 0, "c": 15, "w": 125],
                               to: bulb.address, schedule: WizLink.patientSchedule)
        // The screen follows a change made outside the app once the last change from the app is a few
        // seconds old (lights can report their old look briefly); wait for that, up to 12 seconds.
        var followed = false
        var waited = 0.0
        while !followed && waited < 12 {
            await model.refreshNow()
            let reading = await WizLink.getPilot(bulb.address)
            let screen = model.bulb(bulb.id)?.state
            followed = reading.map { LightState(pilot: $0, fallback: screen ?? .default) }.map { $0.summary == screen?.summary && $0.brightness == screen?.brightness } ?? false
            if !followed { try? await Task.sleep(for: .seconds(1.5)); waited += 1.5 }
        }
        report["screenFollowedSeconds"] = followed ? waited : -1
        if !followed { problems.append("screen didn't follow a change made outside the app within 12 s") }
        let pressure = await RealCheck.pressureTest()
        report["pressureTest"] = pressure
        if !pressure.contains("Pressure test: all passed") {
            problems += pressure.filter { $0.hasPrefix("FAIL") || $0.hasPrefix("Skipped: no lit") }
        }

        // A light that changed address is found again.
        guard searchWorked else {
            finish(report, problems)
            return
        }
        var moved = HomeStore.load()
        if let index = moved.bulbs.firstIndex(where: { $0.id == bulb.id }) { moved.bulbs[index].address = "10.255.255.1" }
        // From the app (widgets and Siri leave the search to the app, so a tap never waits on one).
        moved = await LightControl.applyReporting([bulb.id: .power(true)], in: moved, patient: true).0
        if moved.bulbs.first?.address != bulb.address { problems.append("moved light not found again") }

        finish(report, problems)
    }

    /// Signing, honest results, the newest tap winning, lost answers and wrong-light protection.
    @MainActor
    /// One drag from 50% down to 3% and back up to 12%, through the app's own preview and commit: the light
    /// must end with its own channels back (not stuck at the turned-down ones), with the dimmer at 12.
    private static func dragDownAndUpCheck(_ report: inout [String: Any], _ problems: inout [String], light: Bulb) async {
        let model = LightsModel.shared
        guard model.bulb(light.id)?.kind == .colour else { return }
        var before: [String: Any]?
        for _ in 0..<5 where before == nil { before = await WizLink.getPilot(light.address) }
        model.commit(.state(LightState(on: true, brightness: 50, mode: .colour(red: 255, green: 120, blue: 0))), to: [light.id])
        try? await Task.sleep(for: .seconds(1.5))
        for level in [40, 25, 12, 8, 5, 3, 5, 9, 11, 12] {
            model.preview(.brightness(level), to: [light.id])
            try? await Task.sleep(for: .milliseconds(60))
        }
        model.commit(.brightness(12), to: [light.id])
        try? await Task.sleep(for: .seconds(2))
        var after: [String: Any]?
        for _ in 0..<5 where after == nil { after = await WizLink.getPilot(light.address) }
        let channels = ["r", "g", "b"].map { (after?[$0] as? Int) ?? -1 }
        report["dragDownUp"] = "\(after?["dimming"] ?? "-") \(channels)"
        if after?["dimming"] as? Int != 12 || channels[0] != 255 { problems.append("drag down below 10% and back up left the light at \(report["dragDownUp"] ?? "-")") }
        if let before { await WizLink.setPilot(RealCheck.restoreParams(before), on: light.address, key: light.id, schedule: WizLink.patientSchedule) }
        await model.refreshNow()
    }

    /// The Mac mini hub, run here on a spare port: a change handed only to the hub reaches the light;
    /// one for a light the hub doesn't know, or an out-of-date one, doesn't; and the search finds the hub.
    private static func hubChecks(_ report: inout [String: Any], _ problems: inout [String], light: Bulb) async {
        let hubPort: UInt16 = 38921
        guard HubService.shared.start(port: hubPort) else { problems.append("hub couldn't listen"); return }
        let savedHub = HubLink.address
        HubLink.testKey = SymmetricKey(size: .bits256)
        defer { HubLink.testKey = nil }
        // Put back exactly as found afterwards (these changes go round the app, so the screen never changes).
        var before: [String: Any]?
        for _ in 0..<5 where before == nil { before = await WizLink.getPilot(light.address) }
        HubLink.port = hubPort
        HubLink.remember("127.0.0.1")
        defer { HubLink.port = WizLink.port; HubLink.remember(savedHub) }
        func dimming() async -> Int? {
            for _ in 0..<5 { if let reply = await WizLink.getPilot(light.address) { return reply["dimming"] as? Int } }
            return nil
        }
        // Unknown to the hub: ignored.
        HubService.shared.update(lights: [])
        HubLink.relay([HubLink.Item(id: light.id, address: light.address, params: ["state": true, "dimming": 41])])
        try? await Task.sleep(for: .seconds(1))
        if await dimming() == 41 { problems.append("hub sent to a light it doesn't know") }
        // Known: sent on, with nothing sent directly.
        HubService.shared.update(lights: [(id: light.id, address: light.address)])
        let started = Date()
        HubLink.relay([HubLink.Item(id: light.id, address: light.address, params: ["state": true, "dimming": 37])])
        var reached = false
        for _ in 0..<20 where !reached {
            try? await Task.sleep(for: .milliseconds(100))
            reached = await dimming() == 37
        }
        report["hubRelaySeconds"] = reached ? Date().timeIntervalSince(started) : -1
        if !reached { problems.append("change through the hub didn't reach the light") }
        // An unsigned (or wrongly signed) change is ignored.
        if let forged = try? JSONSerialization.data(withJSONObject: ["method": HubLink.relayMethod, "sig": String(repeating: "0", count: 64),
                                                                     "body": "{\"first\":0,\"lights\":[{\"address\":\"\(light.address)\",\"id\":\"\(light.id)\",\"pilot\":{\"dimming\":61,\"state\":true}}],\"stamp\":\(Date().timeIntervalSince1970)}"]),
           let socket = UDPSocket() {
            socket.send(forged, to: "127.0.0.1", port: hubPort)
            try? await Task.sleep(for: .seconds(1))
            if await dimming() == 61 { problems.append("hub sent on an unsigned change") }
        }
        // An out-of-date change is ignored.
        if let key = HubLink.key,
           let staleBodyData = try? JSONSerialization.data(withJSONObject: ["stamp": Date().timeIntervalSince1970 - 30, "first": 0,
                                                                           "lights": [["id": light.id, "address": light.address, "pilot": ["state": true, "dimming": 52]]]], options: [.sortedKeys]),
           let staleBody = String(data: staleBodyData, encoding: .utf8),
           let stale = try? JSONSerialization.data(withJSONObject: ["method": HubLink.relayMethod, "body": staleBody,
                                                                    "sig": HubLink.sign(HubLink.relayMethod + "\n" + staleBody, with: key)]),
           let socket = UDPSocket() {
            socket.send(stale, to: "127.0.0.1", port: hubPort)
            try? await Task.sleep(for: .seconds(1))
            if await dimming() == 52 { problems.append("hub sent an out-of-date change") }
        }
        // The search recognises the hub and doesn't count it as a light.
        if let ask = WizLink.message("getPilot", [:]), let socket = UDPSocket() {
            socket.send(ask, to: "127.0.0.1", port: hubPort)
            let answer = socket.receive(timeout: 1).flatMap { WizLink.decode($0.0) }
            if let result = answer?["result"] as? [String: Any] {
                if !HubLink.isGenuine(result, from: "127.0.0.1") { problems.append("hub's search answer doesn't prove it's ours") }
            } else { problems.append("hub doesn't answer a search") }
        }
        report["hubRelayed"] = HubService.shared.relayed
        if let before { await WizLink.setPilot(RealCheck.restoreParams(before), on: light.address, key: light.id, schedule: WizLink.patientSchedule) }
    }

    @MainActor
    /// Ian's real setup: eight WiZ bulbs that Lumen hasn't named yet, the same eight in Apple Home under other
    /// names, the Govee lamp and the Kasa plug. Each light must show once; home control must never use Apple
    /// Home; a brightness drag must end where the finger stopped; a tap that ends a scroll must not count.
    private static func iansSetupChecks(_ report: inout [String: Any], _ problems: inout [String], realBulbID: String) async {
        let model = LightsModel.shared
        let hub = HomeHub.shared
        let saved = model.home
        var problemsHere: [String] = []

        // 1. One tile per light.
        var ians = HomeSetup()
        ians.bulbs = (1...8).map { number in
            Bulb(id: String(format: "d8a011%06d", number), name: "Light \(number)", address: "192.168.1.\(60 + number)", kind: .colour,
                 model: "ESP25_SHRGB_01", minKelvin: 2200, maxKelvin: 6500, roomID: nil, state: .default, reachable: true, signal: -50)
        }
        ians.bulbs.append(Bulb(id: GoveeLink.idPrefix + "1f80c5323236724e", name: "Lamp", address: "192.168.1.80", kind: .lamp, model: "H1741",
                               minKelvin: 2200, maxKelvin: 6500, roomID: nil, state: .default, reachable: true, signal: nil))
        model.replaceHome(ians)
        hub.pretend(HomeHub.iansSetup)
        let tiles = MainPage.tiles()
        let duplicates = MainPage.duplicates()
        report["iansTiles"] = tiles.map { "\($0.section): \($0.name) [\($0.source)]" }
        if tiles.count != 10 { problemsHere.append("Ian's setup: \(tiles.count) tiles on the main page, expected 10 (8 bulbs, lamp, plug)") }
        if !duplicates.isEmpty { problemsHere.append("Ian's setup: shown twice: \(duplicates.joined(separator: "; "))") }

        // 2. The route rule: once a light has answered on this Wi-Fi, never Apple Home.
        if LightsModel.routesThroughHome(offWiFi: false, answeredHere: true, missedInARow: 50) { problemsHere.append("routes through Apple Home at home after missed checks") }
        if LightsModel.routesThroughHome(offWiFi: false, answeredHere: false, missedInARow: 1) { problemsHere.append("routes through Apple Home after one missed check") }
        if !LightsModel.routesThroughHome(offWiFi: true, answeredHere: true, missedInARow: 0) { problemsHere.append("doesn't use Apple Home when off Wi-Fi") }
        if !LightsModel.routesThroughHome(offWiFi: false, answeredHere: false, missedInARow: 3) { problemsHere.append("doesn't use Apple Home on another Wi-Fi") }

        // 3. Scrolling: no taps while the page moves or just after.
        ScrollGuard.phase(.interacting)
        if ScrollGuard.allowsTap { problemsHere.append("tap allowed while scrolling") }
        ScrollGuard.phase(.idle)
        if ScrollGuard.allowsTap { problemsHere.append("tap allowed straight after a scroll") }
        try? await Task.sleep(for: .milliseconds(450))
        if !ScrollGuard.allowsTap { problemsHere.append("tap still blocked well after a scroll") }

        // 4. At home, with the same light also in Apple Home: a brightness drag goes direct only, and ends
        // where the finger stopped (nothing fights it afterwards).
        model.replaceHome(saved)
        if let real = model.bulb(realBulbID) {
            hub.pretend([HomeHub.Light(id: "twin", name: real.name, room: "", dimmable: true, warmth: true, isOn: true, maker: "Acme")])
            model.apply(.power(true), to: [real.id])
            try? await Task.sleep(for: .seconds(1.5))
            let writesBefore = hub.writesSent
            for level in stride(from: 80, through: 40, by: -5) {
                model.preview(.brightness(level), to: [real.id])
                try? await Task.sleep(for: .milliseconds(40))
            }
            model.commit(.brightness(37), to: [real.id])
            model.toggle([real.id])
            try? await Task.sleep(for: .milliseconds(600))
            model.toggle([real.id])
            // Long enough for the double-check, a few status checks and anything else that might pull it back.
            try? await Task.sleep(for: .seconds(6))
            if hub.writesSent != writesBefore { problemsHere.append("home control sent \(hub.writesSent - writesBefore) changes through Apple Home") }
            let pilot = await WizLink.getPilot(real.address)
            let shown = model.bulb(real.id)?.state
            if pilot?["state"] as? Bool != true || abs((pilot?["dimming"] as? Int ?? 0) - 37) > 1 {
                problemsHere.append("brightness drag ended wrong on the light: \(pilot?["state"] ?? "-") \(pilot?["dimming"] ?? "-")")
            }
            if shown?.on != true || abs((shown?.brightness ?? 0) - 37) > 1 {
                problemsHere.append("brightness drag shows wrong: \(shown?.on ?? false) \(shown?.brightness ?? 0)")
            }
            report["dragEnded"] = "light \(pilot?["dimming"] ?? "-") · screen \(shown?.brightness ?? 0)"
        } else {
            problemsHere.append("pretend light missing for the brightness check")
        }
        // 5. The Govee lamp's Wi-Fi naps: it stays direct (never through Apple Home at home).
        var napping = saved
        let lampID = GoveeLink.idPrefix + "napping00000000"
        napping.bulbs.append(Bulb(id: lampID, name: "Bathroom", address: "127.0.0.99", kind: .lamp, model: "H1741", minKelvin: 2200,
                                  maxKelvin: 6500, roomID: nil, state: .default, reachable: true, signal: nil))
        model.replaceHome(napping)
        hub.pretend([HomeHub.Light(id: "bath", name: "Bathroom", room: "Bathroom", dimmable: true, warmth: true, isOn: true, colour: true,
                                   brightness: 60, hue: 20, saturation: 80, maker: "Shenzhen Qianyan Technology")])
        hub.link(lampID, to: "bath")
        // Direct only (Ian): a napping lamp is never handed to Apple Home at home.
        for _ in 0..<8 {
            await model.refreshNow()
            try? await Task.sleep(for: .milliseconds(300))
        }
        if model.goveeViaHome.contains(lampID) { problemsHere.append("napping Govee lamp handed to Apple Home (must stay direct)") }
        let writesBefore = hub.writesSent
        model.apply(.power(false), to: [lampID])
        try? await Task.sleep(for: .milliseconds(300))
        if hub.writesSent != writesBefore { problemsHere.append("tap on the napping Govee lamp went through Apple Home") }
        if let real = model.bulb(realBulbID) {
            let writesNow = hub.writesSent
            model.toggle([real.id]); try? await Task.sleep(for: .milliseconds(300)); model.toggle([real.id])
            try? await Task.sleep(for: .seconds(1))
            if hub.writesSent != writesNow { problemsHere.append("a WiZ light went through Apple Home while the lamp napped") }
        }
        hub.link(lampID, to: nil)
        model.replaceHome(saved)
        report["iansSetupChecks"] = problemsHere.isEmpty ? "passed" : "failed"
        problems += problemsHere
    }

    /// A pretend Govee light: found, switched, dimmed, coloured and read back like a WiZ light.
    private static func goveeChecks(_ report: inout [String: Any], _ problems: inout [String]) async {
        let found = await GoveeLink.scan(knownAddresses: ["127.0.0.8"], duration: 2).filter { $0.address == "127.0.0.8" }
        report["goveeFound"] = found.count
        guard let lamp = found.first else { problems.append("Govee light not found"); return }
        var home = HomeSetup()
        home.bulbs = [Bulb(id: lamp.id, name: "Lamp", address: lamp.address, kind: .lamp, model: lamp.sku, minKelvin: 2200,
                           maxKelvin: 6500, roomID: nil, state: .default, reachable: true, signal: nil)]
        home = await LightControl.apply(.power(true), to: [lamp.id], in: home)
        if await GoveeLink.getPilot(lamp.address)?["state"] as? Bool != true { problems.append("Govee light didn't switch on") }
        home = await LightControl.apply(.brightness(40), to: [lamp.id], in: home)
        if await GoveeLink.getPilot(lamp.address)?["dimming"] as? Int != 40 { problems.append("Govee brightness wrong") }
        home = await LightControl.apply(.mode(.colour(red: 255, green: 0, blue: 0)), to: [lamp.id], in: home)
        let red = await GoveeLink.getPilot(lamp.address)
        if red?["r"] as? Int != 255 || red?["g"] as? Int != 0 { problems.append("Govee colour wrong") }
        home = await LightControl.apply(.mode(.white(kelvin: 4000)), to: [lamp.id], in: home)
        if await GoveeLink.getPilot(lamp.address)?["temp"] as? Int != 4000 { problems.append("Govee white wrong") }
        home = await LightControl.refresh(home, allowSearch: false)
        if home.bulbs.first?.reachable != true { problems.append("Govee light not read back") }
        home = await LightControl.apply(.power(false), to: [lamp.id], in: home)
        if await GoveeLink.getPilot(lamp.address)?["state"] as? Bool != false { problems.append("Govee light didn't switch off") }
        report["goveeChecks"] = problems.contains { $0.hasPrefix("Govee") } ? "failed" : "passed"
    }

    private static func newFirmwareChecks(_ report: inout [String: Any], _ problems: inout [String], flakyHome: HomeSetup) async {
        let keyHex = "00112233445566778899aabbccddeeff"
        let key = WizKey.decodeHex(keyHex)!

        // Known answers, the same as Home Assistant's own test, on the exact bytes sent.
        let expected = #"{"method":"setPilot","env":"pro","params":{"state":true,"sigTs":1790441723},"hmac":"vARMv4JpVsxYabcBovABd25ISBzYT8+71v0CUtpU1sg="}"#
        let made = WizKey.signedMessage(method: "setPilot", params: ["state": true], key: key, timestamp: 1790441723).flatMap { String(data: $0, encoding: .utf8) }
        if made != expected { problems.append("signature differs from known answer: \(made ?? "nil")") }
        let multi = WizKey.signedMessage(method: "setPilot", params: ["temp": 2700, "state": true, "dimming": 50], key: key, timestamp: 1790441723).flatMap { String(data: $0, encoding: .utf8) }
        if multi?.contains(#""params":{"dimming":50,"state":true,"temp":2700,"sigTs":1790441723},"hmac":"y6HusJpJFZt1YORKJjrqu98p7UL6wLLOZiJOapLLSWY=""#) != true {
            problems.append("multi-setting signature wrong: \(multi ?? "nil")")
        }
        if WizKey.clean(" 00112233-44556677 8899AABBCCDDEEFF ") != keyHex { problems.append("pasted key not cleaned") }
        let export = WizKey.readExport(Data(#"{"home":{"name":"Flat","udp_signing_key":"00112233445566778899AABBCCDDEEFF","devices":[{"mac":"a8:bb:50:00:00:01","name":"Lamp","moduleName":"ESP01"},{"mac":"a8bb50000002"}]}}"#.utf8))
        if export.key != keyHex || export.devices.count != 2 || export.devices.first?.mac != "a8bb50000001" { problems.append("WiZ export not read: \(export)") }

        // A new-firmware light (signed changes only) and one that loses half its answers.
        let signedBulb = Bulb(id: "a8bb50eeee06", name: "Signed", address: "127.0.0.6", kind: .colour, model: "", minKelvin: 2200,
                              maxKelvin: 6500, roomID: nil, state: .default, reachable: true, signal: nil)
        let lossy = Bulb(id: "a8bb50eeee07", name: "Lossy", address: "127.0.0.7", kind: .colour, model: "", minKelvin: 2200,
                         maxKelvin: 6500, roomID: nil, state: .default, reachable: true, signal: nil)
        guard await WizLink.getPilot(signedBulb.address) != nil else {
            problems.append("signed pretend light not running")
            return
        }
        var home = HomeSetup()
        home.bulbs = [signedBulb, lossy]

        // Without a key: refused, said so, and nothing pretends it worked.
        WizKey.testKey = nil
        let before = await WizLink.getPilot(signedBulb.address)?["state"] as? Bool ?? true
        var (updated, result) = await LightControl.applyReporting([signedBulb.id: .power(!before)], in: home)
        if case .refused(let issue)? = result.results[signedBulb.id], issue.kind == .needsPermission {} else {
            problems.append("unsigned change not reported as needing permission: \(String(describing: result.results[signedBulb.id]))")
        }
        if updated.bulbs.first?.state.on == !before { problems.append("refused change recorded as done") }
        if await WizLink.getPilot(signedBulb.address)?["state"] as? Bool != before { problems.append("unsigned change was applied") }
        if !result.sentence("Test", done: "off").contains("WiZ permission") { problems.append("Siri wording wrong: \(result.sentence("Test", done: "off"))") }
        var checked = await LightCheck.check(LightCheck.LightResult(id: signedBulb.id, name: "Signed", address: signedBulb.address), kind: .colour)
        if checked.verdict != .needsPermission { problems.append("check without key said \(String(describing: checked.verdict))") }
        if !checked.signsReplies { problems.append("signed answers not noticed") }

        // Wrong key: told apart from a missing one.
        WizKey.testKey = WizKey.decodeHex("ff" + String(repeating: "ee", count: 15))
        (_, result) = await LightControl.applyReporting([signedBulb.id: .power(!before)], in: home)
        if case .refused(let issue)? = result.results[signedBulb.id], issue.kind == .keyRejected {} else {
            problems.append("wrong key not reported: \(String(describing: result.results[signedBulb.id]))")
        }

        // Right key: works, and the light really changed.
        WizKey.testKey = key
        (updated, result) = await LightControl.applyReporting([signedBulb.id: .power(!before), lossy.id: .power(!before)], in: home)
        if result.results[signedBulb.id] != .done { problems.append("signed change failed: \(String(describing: result.results[signedBulb.id]))") }
        if await WizLink.getPilot(signedBulb.address)?["state"] as? Bool != !before { problems.append("signed change not applied") }
        // (Only judged when both did it: the second light loses half its answers on purpose.)
        if result.results.values.allSatisfy({ $0 == .done }), !result.sentence("Test", done: "on").hasPrefix("Test on") {
            problems.append("Siri wording wrong when all worked")
        }
        checked = await LightCheck.check(LightCheck.LightResult(id: signedBulb.id, name: "Signed", address: signedBulb.address), kind: .colour)
        if checked.verdict != .worksWithKey { problems.append("check with key said \(String(describing: checked.verdict))") }
        home = updated

        // Lost answers: the light did it but the reply went missing. Patient resends must still end
        // with the right state and an honest result.
        var falseSuccess = 0, lossyMisses = 0
        for round in 0..<8 {
            let on = round % 2 == 0
            let (after, outcome) = await LightControl.applyReporting([lossy.id: .power(on), signedBulb.id: .power(on)], in: home, patient: true)
            home = after
            for bulb in [lossy, signedBulb] {
                var state: Bool?
                for _ in 0..<5 where state == nil { state = await WizLink.getPilot(bulb.address)?["state"] as? Bool }
                if state != on {
                    lossyMisses += 1
                    if outcome.results[bulb.id] == .done { falseSuccess += 1 }
                }
            }
        }
        report["lostAnswerMisses"] = lossyMisses
        if falseSuccess > 0 { problems.append("\(falseSuccess) changes reported done that didn't happen") }
        if lossyMisses > 0 { problems.append("\(lossyMisses) of 16 changes didn't land with lost answers") }

        // The newest tap wins: off then on straight away must end on, on unreliable lights too.
        var stale = 0
        let targets = flakyHome.bulbs + [lossy]
        var race = HomeSetup()
        race.bulbs = targets
        for _ in 0..<5 {
            let ids = targets.map(\.id)
            let offTickets = Dictionary(uniqueKeysWithValues: ids.map { ($0, Sequencer.next(for: $0)) })
            let snapshot = race
            let first = Task { await LightControl.applyReporting(Dictionary(uniqueKeysWithValues: ids.map { ($0, LightChange.power(false)) }), in: snapshot, patient: true, tickets: offTickets) }
            try? await Task.sleep(for: .milliseconds(30))
            let onTickets = Dictionary(uniqueKeysWithValues: ids.map { ($0, Sequencer.next(for: $0)) })
            let second = await LightControl.applyReporting(Dictionary(uniqueKeysWithValues: ids.map { ($0, LightChange.power(true)) }), in: snapshot, patient: true, tickets: onTickets)
            _ = await first.value
            try? await Task.sleep(for: .milliseconds(400))
            for bulb in targets {
                var state: Bool?
                for _ in 0..<5 where state == nil { state = await WizLink.getPilot(bulb.address)?["state"] as? Bool }
                if state != true { stale += 1 }
            }
            race = second.0
        }
        report["staleOverrides"] = stale
        if stale > 0 { problems.append("\(stale) times an older tap undid a newer one") }

        // Wrong light: give one light another's address. The check by hardware address must catch it.
        var mixed = HomeSetup()
        mixed.bulbs = [Bulb(id: signedBulb.id, name: "Signed", address: lossy.address, kind: .colour, model: "", minKelvin: 2200,
                            maxKelvin: 6500, roomID: nil, state: .default, reachable: true, signal: nil)]
        mixed = await LightControl.refresh(mixed, allowSearch: false)
        if mixed.bulbs.first?.reachable != false { problems.append("a different light at the same address was trusted") }
        WizKey.testKey = nil
    }

    @MainActor
    private static func finish(_ report: [String: Any], _ problems: [String]) {
        var report = report
        report["problems"] = problems
        report["result"] = problems.isEmpty ? "all passed" : "failed"
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("selftest.json")
        if let data = try? JSONSerialization.data(withJSONObject: report, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: url)
        }
    }
}

/// For the test bench on Ian's home Wi-Fi (launched with -LumenRealCheck in the Simulator or on a Mac):
/// finds the real lights, runs the full check, then on each light makes a quick run of small brightness
/// changes (never more than a few per cent, always put back) and checks it ends exactly where the last one
/// said. Writes Documents/realcheck.txt.
@MainActor
enum RealCheck {
    /// "-LumenOnlyRoom <name>": light-changing tests touch only that room's lights (e.g. while people
    /// sleep in another room).
    static var onlyRoom: String? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-LumenOnlyRoom"), index + 1 < arguments.count else { return nil }
        return arguments[index + 1]
    }

    /// "-LumenOnlyLights 159,164": light-changing tests touch only these lights, named by the last part of
    /// their address or by their id (whatever room they're in). Wins over -LumenOnlyRoom.
    static var onlyLights: Set<String>? {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "-LumenOnlyLights"), index + 1 < arguments.count else { return nil }
        let picked = Set(arguments[index + 1].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).lowercased() })
        return picked.isEmpty ? nil : picked
    }

    /// Whether a light-changing test may touch this light.
    static func mayChange(_ bulb: Bulb) -> Bool {
        if let onlyLights {
            let lastPart = bulb.address.split(separator: ".").last.map(String.init) ?? ""
            return onlyLights.contains(lastPart) || onlyLights.contains(bulb.address) || onlyLights.contains(bulb.id.lowercased())
        }
        guard let onlyRoom else { return true }
        return LightsModel.shared.home.room(bulb.roomID)?.name.lowercased() == onlyRoom.lowercased()
    }

    static func run() async {
        let model = LightsModel.shared
        var lines: [String] = []
        // The app's own quiet search may be running; wait for it, then search properly and add
        // every light found (a fresh test copy of the app has none added yet).
        let opened = Date()
        let freshInstall = model.bulbs.isEmpty
        while model.isSearching { try? await Task.sleep(for: .milliseconds(200)) }
        // The screen must catch up with the lights by itself (the every-2-seconds status check).
        for _ in 0..<100 where !model.isHome && !freshInstall { try? await Task.sleep(for: .milliseconds(100)) }
        if freshInstall {
            lines.append("Fresh install: no lights saved yet, so the status check starts once the first search adds them")
        } else {
            lines.append(model.isHome ? "Status check running: first answer \(Int(Date().timeIntervalSince(opened) * 1000)) ms after opening"
                                      : "FAIL status check: no answer from any light 10 s after opening")
        }
        let stale = model.bulbs.filter { bulb in !LightLink.isGovee(bulb.id) && bulb.reachable && bulb.state.on }.map { "\($0.name) \($0.state.summary) \($0.state.brightness)%" }
        lines.append("On screen before any test: " + (stale.isEmpty ? "no lit lights" : stale.joined(separator: ", ")))
        await model.findLights()
        await model.findGovee(force: true)
        lines.append("Hub secret on this device: \(HubLink.hasKey ? "yes" : "no (iCloud Keychain not shared yet)")\(LightsModel.isHub ? " · this Mac is the hub" : " · hub address \(HubLink.address ?? "none")")")
        lines.append("Found \(model.bulbs.count) lights: " + model.bulbs.map { "\($0.name) \($0.address)" }.joined(separator: ", "))
        await LightCheck.shared.run()
        // Lights the check's longer search heard but the quick search missed are added too.
        let missed = LightCheck.shared.unknownFound
        for light in missed { await model.add(light) }
        if !missed.isEmpty { lines.append("Added after the full check: " + missed.map(\.address).joined(separator: ", ")) }
        lines.append(LightCheck.shared.reportText)
        lines.append("")
        lines.append("== Quick brightness runs (as a finger drag then lift, then a tap off and on)")
        let skipped = model.bulbs.filter { $0.kind.hasBrightness && (!$0.state.on || !$0.reachable) }
        if !skipped.isEmpty { lines.append("Skipped (off or not answering; nothing is switched on): " + skipped.map(\.name).joined(separator: ", ")) }
        if let onlyLights { lines.append("Light-changing tests: lights " + onlyLights.sorted().joined(separator: ", ") + " only") }
        else if let onlyRoom { lines.append("Light-changing tests: \(onlyRoom) only") }
        for bulb in model.bulbs where bulb.kind.hasBrightness && bulb.state.on && bulb.reachable && mayChange(bulb) {
            // Exactly how the light was, read fresh, so it can be put back to the letter.
            var before: [String: Any]?
            for _ in 0..<5 where before == nil { before = await LightLink.getPilot(id: bulb.id, address: bulb.address) }
            let original = before.map { LightState(pilot: $0, fallback: bulb.state) } ?? bulb.state
            if let screen = model.bulb(bulb.id)?.state {
                let same = screen.brightness == original.brightness && screen.summary == original.summary
                lines.append("\(same ? "OK  " : "FAIL") \(bulb.name) on screen: \(screen.summary) \(screen.brightness)% · light: \(original.summary) \(original.brightness)%")
            }
            let start = original.brightness
            // Never brighter: a light already at the bottom (a Govee lamp can sit below 10%) is left alone.
            if start <= 13 || (LightLink.isGovee(bulb.id) && (before?["dimming"] as? Int ?? 100) < 14) {
                lines.append("     \(bulb.name): skipped, already at \(start)% (the test never makes a light brighter)")
                continue
            }
            let target = max(10, start - 3)
            for level in [start - 1, start - 2, target + 1] where level >= 10 { model.preview(.brightness(level), to: [bulb.id]) ; try? await Task.sleep(for: .milliseconds(40)) }
            let began = Date()
            model.commit(.brightness(target), to: [bulb.id])
            for _ in 0..<60 where model.sending.contains(bulb.id) { try? await Task.sleep(for: .milliseconds(100)) }
            let ack = Int(Date().timeIntervalSince(began) * 1000)
            // A quick tap off and, 0.6 seconds later, on again: it must come back at the new level.
            model.toggle([bulb.id])
            try? await Task.sleep(for: .milliseconds(600))
            let offShown = model.bulb(bulb.id)?.state.on == false
            model.toggle([bulb.id])
            try? await Task.sleep(for: .seconds(6))
            let backOn = model.bulb(bulb.id)?.state.on == true
            let shown = model.bulb(bulb.id)?.state.brightness ?? -1
            var reading: LightState?
            for _ in 0..<5 where reading == nil {
                if let pilot = await LightLink.getPilot(id: bulb.id, address: bulb.address) { reading = LightState(pilot: pilot) }
            }
            let real = reading?.brightness ?? -1
            let lit = reading?.on == true
            let ok = abs(real - target) <= 1 && abs(shown - target) <= 1 && offShown && backOn && lit
            lines.append("\(ok ? "OK  " : "FAIL") \(bulb.name): asked \(target), light \(real), screen \(shown), confirmed in \(ack) ms; off/on tap: off shown \(offShown ? "yes" : "NO"), back on \(backOn && lit ? "yes" : "NO")")

            // Put it back exactly as it was, and check every channel.
            model.commit(.state(original), to: [bulb.id])
            try? await Task.sleep(for: .seconds(2))
            var after: [String: Any]?
            for _ in 0..<5 where after == nil { after = await LightLink.getPilot(id: bulb.id, address: bulb.address) }
            let keys = ["state", "dimming", "r", "g", "b", "c", "w", "temp", "sceneId"]
            func value(_ pilot: [String: Any]?, _ key: String) -> String { pilot?[key].map { "\($0)" } ?? "-" }
            let differs = keys.filter { value(before, $0) != value(after, $0) }
            lines.append(differs.isEmpty ? "     put back exactly" : "FAIL put back differs: " + differs.map { "\($0) \(value(before, $0))→\(value(after, $0))" }.joined(separator: ", "))
        }
        lines.append("")
        lines += await pressureTest()
        lines.append("")
        lines += await lowLightTest()
        if ProcessInfo.processInfo.arguments.contains("-LumenTiming"), onlyLights != nil {
            lines.append("")
            lines += await timingTest()
        }
        if ProcessInfo.processInfo.arguments.contains("-LumenFeatureSweep"), onlyLights != nil || onlyRoom != nil {
            lines.append("")
            lines += await featureSweep(roomName: onlyRoom ?? "")
        }
        let text = lines.joined(separator: "\n") + "\n"
        let url = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("realcheck.txt")
        try? text.write(to: url, atomically: true, encoding: .utf8)
        print(text)
    }

    private static let compared = ["state", "dimming", "r", "g", "b", "c", "w", "temp", "sceneId", "speed"]

    /// "-LumenTiming" (with -LumenOnlyLights): how fast a change reaches each picked light, by three routes:
    /// (a) the app's brightness, (b) a widget's Dimmer (the tap, then the step worked out and sent), (c) a
    /// widget's brightness level. For each: tap → first message sent, and tap → the light said yes (the app)
    /// or the tap's work finished (widgets). Only lights already on, kept at 30% or dimmer, never brighter
    /// than they were; each put back exactly.
    static func timingTest() async -> [String] {
        let model = LightsModel.shared
        var lines = ["== Timing (tap → first send · tap → done, ms)"]
        let picked = model.home.bulbs.filter { mayChange($0) && $0.kind.hasBrightness && $0.reachable && $0.state.on && $0.joinedTo == nil }
        if picked.isEmpty { return lines + ["Skipped: no picked light is on and answering"] }
        SentLog.enabled = true
        defer { SentLog.enabled = false }
        var firsts: [String: [Int]] = ["a": [], "b": [], "c": []]
        var dones: [String: [Int]] = ["a": [], "b": [], "c": []]
        func ms(_ from: Date, _ to: Date?) -> Int { to.map { Int($0.timeIntervalSince(from) * 1000) } ?? -1 }
        for bulb in picked {
            var before: [String: Any]?
            for _ in 0..<5 where before == nil { before = await LightLink.getPilot(id: bulb.id, address: bulb.address) }
            guard let before else { lines.append("     \(bulb.name): no answer, skipped"); continue }
            let original = LightState(pilot: before, fallback: bulb.state)
            let base = min(original.brightness, 30)
            guard base >= 17 else {
                lines.append("     \(bulb.name): skipped, at \(original.brightness)% (never made brighter)"); continue
            }
            var row: [String] = []
            let target = LightControl.lightsPrefix + bulb.id
            for run in 0..<2 {
                // (a) The app.
                let levelA = base - 3 - run
                var tap = Date()
                model.commit(.brightness(levelA), to: [bulb.id])
                for _ in 0..<150 where model.sending.contains(bulb.id) { try? await Task.sleep(for: .milliseconds(20)) }
                let a1 = ms(tap, SentLog.firstSent(since: tap, to: bulb.address)), a2 = ms(tap, Date())
                try? await Task.sleep(for: .seconds(1.5))
                // (b) A widget's Dimmer (a step of 2).
                tap = Date()
                _ = try? await WidgetStepBrightnessIntent(roomID: target, step: -2).perform()
                await WidgetPending.finished()
                let b1 = ms(tap, SentLog.firstSent(since: tap, to: bulb.address)), b2 = ms(tap, Date())
                try? await Task.sleep(for: .seconds(1.5))
                // (c) A widget's brightness level.
                let levelC = base - 6 - run
                tap = Date()
                _ = try? await WidgetBrightnessIntent(roomID: target, level: levelC).perform()
                await WidgetPending.finished()
                let c1 = ms(tap, SentLog.firstSent(since: tap, to: bulb.address)), c2 = ms(tap, Date())
                try? await Task.sleep(for: .seconds(1.5))
                firsts["a"]!.append(a1); dones["a"]!.append(a2)
                firsts["b"]!.append(b1); dones["b"]!.append(b2)
                firsts["c"]!.append(c1); dones["c"]!.append(c2)
                row.append("app \(a1)/\(a2) · Dimmer \(b1)/\(b2) · level \(c1)/\(c2)")
            }
            lines.append("     \(bulb.name) (\(bulb.address)): " + row.joined(separator: " | "))
            // Put back exactly.
            model.commit(.state(original), to: [bulb.id])
            try? await Task.sleep(for: .seconds(2.5))
            var after: [String: Any]?
            for _ in 0..<5 where after == nil { after = await LightLink.getPilot(id: bulb.id, address: bulb.address) }
            let keys = ["state", "dimming", "r", "g", "b", "c", "w", "temp", "sceneId"]
            func value(_ pilot: [String: Any]?, _ key: String) -> String { pilot?[key].map { "\($0)" } ?? "-" }
            let differs = keys.filter { value(before, $0) != value(after, $0) }
            lines.append(differs.isEmpty ? "     put back exactly" : "FAIL put back differs: " + differs.map { "\($0) \(value(before, $0))→\(value(after, $0))" }.joined(separator: ", "))
        }
        func stats(_ values: [Int]) -> String {
            let known = values.filter { $0 >= 0 }.sorted()
            guard !known.isEmpty else { return "none" }
            let median = known[known.count / 2]
            let p95 = known[min(known.count - 1, Int((Double(known.count) * 0.95).rounded(.up)) - 1)]
            return "median \(median) · p95 \(p95)" + (values.count != known.count ? " · \(values.count - known.count) not sent" : "")
        }
        for (key, name) in [("a", "App brightness"), ("b", "Widget Dimmer"), ("c", "Widget level")] {
            lines.append("     \(name): first send \(stats(firsts[key]!)) · done \(stats(dones[key]!))")
        }
        return lines
    }

    /// Every feature, driven the way the app, widgets and Siri drive it, on one room's lights (or the lights
    /// picked with -LumenOnlyLights); each light is read back after every step (on the light itself, and
    /// compared with the screen). Kept at 30% or dimmer. Everything is put back exactly at the end.
    /// Partners the sweep combined, separated again however the sweep ends (an early skip included).
    nonisolated(unsafe) private static var sweepCombined: [String] = []
    nonisolated(unsafe) private static var sweepRooms: [String: UUID?] = [:]

    static func featureSweep(roomName: String) async -> [String] {
        sweepCombined = []
        sweepRooms = [:]
        let lines = await featureSweepSteps(roomName: roomName)
        let model = LightsModel.shared
        for partner in sweepCombined {
            if model.bulb(partner)?.joinedTo != nil { model.separate(partner) }
            if let room = sweepRooms[partner] { model.restoreRoomOnly(partner, room) }
        }
        sweepCombined = []
        sweepRooms = [:]
        return lines
    }

    private static func featureSweepSteps(roomName: String) async -> [String] {
        let model = LightsModel.shared
        let scope = onlyLights != nil ? "picked lights" : roomName
        var lines = ["== Feature sweep (\(scope) only; every light read back after every step; all put back)"]
        let candidates: [Bulb]
        if onlyLights != nil {
            candidates = model.home.bulbs.filter(mayChange)
        } else {
            guard let room = model.rooms.first(where: { $0.name.lowercased() == roomName.lowercased() }) else {
                return lines + ["Skipped: no room called \(roomName)"]
            }
            candidates = model.home.bulbs(inRoomID: room.id)
        }
        // "-LumenCombine 184,185": those two are combined for the sweep (as two bulbs in one lamp are on Ian's
        // phone), driven as one light, and the second is read back too: it must always match the first.
        var pairs: [(lead: Bulb, partner: Bulb)] = []
        let arguments = ProcessInfo.processInfo.arguments
        if let index = arguments.firstIndex(of: "-LumenCombine"), index + 1 < arguments.count {
            let parts = arguments[index + 1].split(separator: ",").map(String.init)
            func find(_ part: String) -> Bulb? { model.home.bulbs.first { $0.address.hasSuffix("." + part) || $0.id.lowercased() == part.lowercased() } }
            if parts.count == 2, let lead = find(parts[0]), let partner = find(parts[1]), lead.reachable, partner.reachable {
                let wasJoined = model.bulb(partner.id)?.joinedTo
                let wasRoom = model.bulb(partner.id)?.roomID
                model.combine(partner.id, into: lead.id)
                // (Only a pairing this sweep made is undone afterwards, with the partner's room put back.)
                if wasJoined == nil, model.bulb(partner.id)?.joinedTo == lead.id {
                    sweepCombined.append(partner.id)
                    sweepRooms[partner.id] = wasRoom
                }
                try? await Task.sleep(for: .seconds(1))
                pairs.append((lead, partner))
                lines.append("     Combined for this sweep: \(lead.name) + \(partner.name)")
            } else {
                lines.append("FAIL -LumenCombine: couldn't find both answering lights")
            }
        }
        let partnerIDs = Set(pairs.map(\.partner.id))
        let leadIDs = Set(pairs.map(\.lead.id))
        // Other combined bulbs are left out: a change would reach a partner this test doesn't read back or put back.
        // (The candidates were listed before combining, so a partner just combined still looks like a light of
        // its own there: it's left out here, as it's read back as a partner. Counting it twice made the sweep
        // skip itself every time.)
        let bulbs = candidates.filter {
            !partnerIDs.contains($0.id) && !LightLink.isGovee($0.id) && $0.kind.hasBrightness && $0.reachable && $0.joinedTo == nil
                && (leadIDs.contains($0.id) || model.home.partners(of: $0.id).isEmpty)
        }
        let partners = pairs.map(\.partner).filter { partnerIDs.contains($0.id) }
        guard bulbs.count >= 2 else { return lines + ["Skipped: needs two answering lights in \(scope)"] }
        let ids = bulbs.map(\.id)
        // Widget and Siri paths are driven on exactly these lights (picked lights, as a widget can be set
        // up), so nothing else in the room (a plug, an Apple Home lamp, a Govee lamp) is ever touched.
        let roomID = LightControl.lightsPrefix + ids.joined(separator: ",")
        let originals = await readAll(bulbs + partners)
        let missing = (bulbs + partners).filter { originals[$0.id] == nil }.map(\.name)
        guard missing.isEmpty else { return lines + ["Skipped: not every light answered (5 tries each): " + missing.joined(separator: ", ")] }
        var failures = 0
        var createdMood: Mood?

        func summary(_ raw: [String: [String: Any]]) -> String {
            bulbs.map { bulb in
                guard let pilot = raw[bulb.id] else { return "\(bulb.name) no answer" }
                let keys = ["state", "dimming", "temp", "r", "g", "b", "c", "w", "sceneId"]
                return "\(bulb.name) " + keys.compactMap { key in pilot[key].map { "\(key) \($0)" } }.joined(separator: " ")
            }.joined(separator: " | ")
        }
        /// Waits, reads every light, and runs the step's own test plus "the screen matches the light".
        func expect(_ label: String, wait: Double = 3, _ test: ([String: LightState]) -> String?) async {
            try? await Task.sleep(for: .seconds(wait))
            // A light still being sent the change (a slow one keeps being sent it for up to 12 seconds, then is searched for) is
            // judged once it has taken it or given up; the screen must match the light either way.
            for _ in 0..<250 where bulbs.contains(where: { model.sending.contains($0.id) || LightControl.Verifying.contains($0.id) }) { try? await Task.sleep(for: .milliseconds(100)) }
            var raw = await readAll(bulbs)
            for _ in 0..<3 where raw.count < bulbs.count {
                for (id, pilot) in await readAll(bulbs.filter { raw[$0.id] == nil }) { raw[id] = pilot }
            }
            let states = raw.mapValues { LightState(pilot: $0) }
            var problems: [String] = []
            if raw.count < bulbs.count { problems.append("no answer from " + bulbs.filter { raw[$0.id] == nil }.map(\.name).joined(separator: ", ")) }
            if let problem = test(states) { problems.append(problem) }
            for bulb in bulbs {
                guard let now = states[bulb.id], let screen = model.bulb(bulb.id)?.state else { continue }
                if !LightControl.matches(now, screen, change: .state(screen), kind: bulb.kind) {
                    problems.append("\(bulb.name) screen shows \(screen.on ? "\(screen.summary) \(screen.brightness)%" : "off") but the light is \(now.on ? "\(now.summary) \(now.brightness)%" : "off")")
                }
            }
            // A combined partner must look exactly like its lead.
            for pair in pairs {
                var partnerPilot: [String: Any]?
                for _ in 0..<4 where partnerPilot == nil { partnerPilot = await read(pair.partner) }
                guard let partnerPilot, let lead = states[pair.lead.id] else { problems.append("\(pair.partner.name) (combined) no answer"); continue }
                let partner = LightState(pilot: partnerPilot)
                if partner.on != lead.on || (lead.on && (abs(partner.brightness - lead.brightness) > 1 || partner.mode != lead.mode)) {
                    problems.append("\(pair.partner.name) (combined) is \(partner.on ? "\(partner.summary) \(partner.brightness)%" : "off"), its lead \(lead.on ? "\(lead.summary) \(lead.brightness)%" : "off")")
                }
            }
            if problems.isEmpty {
                lines.append("OK   \(label) · \(summary(raw))")
            } else {
                failures += 1
                lines.append("FAIL \(label): \(problems.joined(separator: "; ")) · \(summary(raw))")
            }
        }
        func all(_ states: [String: LightState], _ label: String, _ ok: (LightState) -> Bool) -> String? {
            let wrong = bulbs.filter { states[$0.id].map(ok) == false }.map(\.name)
            return wrong.isEmpty ? nil : "\(label): " + wrong.joined(separator: ", ")
        }
        let a = bulbs[0], b = bulbs[1]

        // In the app.
        // Switched on dim (a light that was off never flashes up to its last, brighter level).
        model.apply(.state(LightState(on: true, brightness: 20, mode: .white(kelvin: 2700))), to: ids)
        await expect("Room on at 20% (app)") { all($0, "not on") { $0.on } }
        // Kept at 30% or dimmer throughout (the top of the slider, every light at 100%, is checked by the self-test).
        model.commit(.brightness(20), to: ids)
        await expect("Room brightness 20% (app)") { all($0, "not 20%") { abs($0.brightness - 20) <= 1 } }
        model.commit([a.id: .brightness(15), b.id: .brightness(30)])
        await expect("Two levels: \(a.name) 15%, \(b.name) 30%") { s in
            abs((s[a.id]?.brightness ?? 0) - 15) <= 1 && abs((s[b.id]?.brightness ?? 0) - 30) <= 1 ? nil : "levels wrong"
        }
        // The room slider, as a finger drags it: down keeps each light's share...
        let startDown = [a.id: 15, b.id: 30]
        for level in [28, 25, 22] { model.preview(LightsModel.roomLevels(ids: ids, startLevels: startDown, lead: 30, level: level).mapValues { .brightness($0) }); try? await Task.sleep(for: .milliseconds(60)) }
        let downLevels = LightsModel.roomLevels(ids: ids, startLevels: startDown, lead: 30, level: 20)
        model.commit(downLevels.mapValues { .brightness($0) })
        await expect("Room slider down to 20% (\(a.name) \(downLevels[a.id] ?? 0)%, \(b.name) \(downLevels[b.id] ?? 0)%)") { s in
            bulbs.allSatisfy { abs((s[$0.id]?.brightness ?? -9) - (downLevels[$0.id] ?? -99)) <= 1 } ? nil : "levels wrong"
        }
        // ...and up: the dimmer light closes its gap (Ian's report: bedroom to 100 left two behind).
        let startUp = downLevels
        let lead = startUp.values.max() ?? 20
        for level in [23, 26, 28] { model.preview(LightsModel.roomLevels(ids: ids, startLevels: startUp, lead: lead, level: level).mapValues { .brightness($0) }); try? await Task.sleep(for: .milliseconds(60)) }
        let upLevels = LightsModel.roomLevels(ids: ids, startLevels: startUp, lead: lead, level: 30)
        model.commit(upLevels.mapValues { .brightness($0) })
        await expect("Room slider up to 30% (\(a.name) \(upLevels[a.id] ?? 0)%, \(b.name) \(upLevels[b.id] ?? 0)%)") { s in
            let wrong = bulbs.contains { abs((s[$0.id]?.brightness ?? -9) - (upLevels[$0.id] ?? -99)) > 1 }
            let caughtUp = (upLevels[a.id] ?? 0) - (startUp[a.id] ?? 0) >= 10 - 1
            return wrong ? "levels wrong" : (caughtUp ? nil : "dimmer light didn't catch up")
        }
        // Ian's report: dragging all lights at once down to about 5% turned one blue. Every light at warm white,
        // at different levels, dragged down together like a finger to 5% and back up: each must stay warm white
        // at its share, and nothing but white may be sent to any light.
        model.apply(.state(LightState(on: true, brightness: 30, mode: .white(kelvin: 2700))), to: ids)
        try? await Task.sleep(for: .seconds(2))
        let shares = Dictionary(uniqueKeysWithValues: bulbs.enumerated().map { ($1.id, [30, 20, 15, 25][$0 % 4]) })
        model.commit(shares.mapValues { .brightness($0) })
        await expect("Warm white at different levels") { s in
            bulbs.allSatisfy { abs((s[$0.id]?.brightness ?? -9) - (shares[$0.id] ?? 0)) <= 1 } ? nil : "levels wrong"
        }
        SentLog.enabled = true
        let dragStart = Date()
        for level in stride(from: 29, through: 6, by: -1) {
            model.preview(LightsModel.roomLevels(ids: ids, startLevels: shares, lead: 30, level: level).mapValues { .brightness($0) })
            try? await Task.sleep(for: .milliseconds(30))
        }
        let lowLevels = LightsModel.roomLevels(ids: ids, startLevels: shares, lead: 30, level: 5)
        model.commit(lowLevels.mapValues { .brightness($0) })
        await expect("All dragged down to 5%: each at its share, still warm white", wait: 5) { s in
            let wrongLevel = bulbs.filter { abs((s[$0.id]?.brightness ?? -9) - (lowLevels[$0.id] ?? -99)) > 1 }.map(\.name)
            let notWhite = bulbs.filter { bulb in
                guard let state = s[bulb.id] else { return true }
                if case .white(let k) = state.mode { return abs(k - 2700) > 300 } else { return true }
            }.map(\.name)
            if !notWhite.isEmpty { return "NOT WARM WHITE: " + notWhite.joined(separator: ", ") }
            return wrongLevel.isEmpty ? nil : "levels wrong: " + wrongLevel.joined(separator: ", ")
        }
        for level in stride(from: 6, through: 30, by: 2) {
            model.preview(LightsModel.roomLevels(ids: ids, startLevels: lowLevels, lead: lowLevels.values.max() ?? 5, level: level).mapValues { .brightness($0) })
            try? await Task.sleep(for: .milliseconds(30))
        }
        let backLevels = LightsModel.roomLevels(ids: ids, startLevels: lowLevels, lead: lowLevels.values.max() ?? 5, level: 30)
        model.commit(backLevels.mapValues { .brightness($0) })
        await expect("Dragged back up to 30%: still warm white", wait: 5) { s in
            let notWhite = bulbs.filter { bulb in
                guard let state = s[bulb.id] else { return true }
                if case .white(let k) = state.mode { return abs(k - 2700) > 300 } else { return true }
            }.map(\.name)
            return notWhite.isEmpty ? nil : "NOT WARM WHITE: " + notWhite.joined(separator: ", ")
        }
        // Everything sent during the drags: brightness alone, or white; never a colour or a scene.
        for bulb in bulbs {
            let sent = SentLog.since(dragStart, to: bulb.address)
            let odd = sent.filter { params in
                ["r", "g", "b"].contains { (params[$0] as? Int ?? 0) > 0 } || params["sceneId"] != nil
                    || (params["temp"] as? Int).map { abs($0 - 2700) > 300 } == true
            }
            let lowest = sent.compactMap { $0["dimming"] as? Int }.min()
            lines.append(odd.isEmpty ? "OK   \(bulb.name): \(sent.count) messages sent during the drags, all white, lowest dimmer \(lowest.map(String.init) ?? "-")"
                                     : "FAIL \(bulb.name): sent a colour or scene during the drags: \(odd.prefix(3))")
            if !odd.isEmpty { failures += 1 }
        }
        SentLog.enabled = false

        model.commit(.brightness(25), to: ids)
        model.apply(.mode(.white(kelvin: 2700)), to: ids)
        await expect("Warm white (app)") { all($0, "not warm white") { if case .white(let k) = $0.mode { return abs(k - 2700) <= 200 } else { return false } } }
        model.apply(.mode(.white(kelvin: 5000)), to: ids)
        await expect("Cool white (app)") { all($0, "not cool white") { if case .white(let k) = $0.mode { return abs(k - 5000) <= 200 } else { return false } } }
        model.apply(.mode(.colour(red: 255, green: 0, blue: 0)), to: ids)
        await expect("Red (app)") { all($0, "not red") { if case .colour(let r, let g, let b) = $0.mode { return r > 200 && g < 60 && b < 60 } else { return false } } }
        model.apply(.mode(.scene(id: 6, speed: 100)), to: ids)
        await expect("Scene Cozy (app)") { all($0, "not on scene 6") { if case .scene(let id, _) = $0.mode { return id == 6 } else { return false } } }

        // Moods and Undo.
        model.apply(.mode(.white(kelvin: 2700)), to: ids)
        model.commit(.brightness(25), to: ids)
        try? await Task.sleep(for: .seconds(3))
        let mood = model.saveMood(name: "Lumen test \(Int(Date().timeIntervalSince1970) % 10000)", symbol: "sparkles", lightIDs: ids)
        createdMood = mood
        model.apply(.mode(.colour(red: 0, green: 0, blue: 255)), to: ids)
        await expect("Blue before the mood") { all($0, "not blue") { if case .colour(_, _, let b) = $0.mode { return b > 200 } else { return false } } }
        model.applyMood(mood)
        await expect("Mood (app): back to warm white 25%") { all($0, "not the mood") { s in
            if case .white(let k) = s.mode { return abs(k - 2700) <= 200 && abs(s.brightness - 25) <= 1 } else { return false } } }
        model.undoLastAllOff()
        await expect("Undo after the mood: blue again") { all($0, "not blue") { if case .colour(_, _, let b) = $0.mode { return b > 200 } else { return false } } }
        model.toggle(ids)
        await expect("Room off (app)") { all($0, "not off") { !$0.on } }
        model.undoLastAllOff()
        await expect("Undo after room off: on again") { all($0, "not on") { $0.on } }

        // A light put back off in a different look (as after a mood's Undo or a flash) must come on later
        // in that look, not the one it last showed (a light ignores a look sent while it's off).
        model.commit(.state(LightState(on: false, brightness: 15, mode: .white(kelvin: 2700))), to: ids)
        await expect("Put back off, owing warm white 15%") { s in
            all(s, "not off") { !$0.on } ?? (bulbs.allSatisfy { model.bulb($0.id)?.state.lookPending == true } ? nil : "look not kept for switch-on")
        }
        model.toggle(ids)
        await expect("Switched on: comes on in the kept look (warm white 15%)") { all($0, "not the kept look") { s in
            if s.on, case .white(let k) = s.mode { return abs(k - 2700) <= 200 && abs(s.brightness - 15) <= 1 } else { return false } } }

        // Ian's report: lights came back red after All off and on. A mood saved with the lights off (while they
        // held red) must only switch them off, never bring the red back at the next switch-on.
        model.apply(.state(LightState(on: true, brightness: 20, mode: .colour(red: 255, green: 0, blue: 0))), to: ids)
        await expect("Red 20% before the off mood") { all($0, "not red") { if case .colour(let r, let g, let b) = $0.mode { return $0.on && r > 200 && g < 60 && b < 60 } else { return false } } }
        model.toggle(ids)
        await expect("Off (holding red)") { all($0, "not off") { !$0.on } }
        let offMood = model.saveMood(name: "Lumen test off \(Int(Date().timeIntervalSince1970) % 10000)", symbol: "moon", lightIDs: ids)
        model.apply(.state(LightState(on: true, brightness: 20, mode: .white(kelvin: 2700))), to: ids)
        await expect("Warm white 20%") { all($0, "not warm white 20%") { s in
            if s.on, case .white(let k) = s.mode { return abs(k - 2700) <= 200 && abs(s.brightness - 20) <= 1 } else { return false } } }
        model.applyMood(offMood)
        await expect("Off mood: off, still holding warm white (not red)") { s in
            all(s, "not off") { !$0.on } ?? all(s, "holding red") { if case .colour(let r, _, let b) = $0.mode { return !(r > 200 && b < 60) } else { return true } }
        }
        model.saveWaitingNow()
        _ = await LightControl.toggleRoom(roomID, decided: true)
        await expect("All on after the off mood: warm white 20%, not red") { all($0, "not warm white 20%") { s in
            if s.on, case .white(let k) = s.mode { return abs(k - 2700) <= 200 && abs(s.brightness - 20) <= 1 } else { return false } } }
        model.toggle(ids)
        await expect("Off again (app)") { all($0, "not off") { !$0.on } }
        model.toggle(ids)
        await expect("On again (app): warm white 20%, not red") { all($0, "not warm white 20%") { s in
            if s.on, case .white(let k) = s.mode { return abs(k - 2700) <= 200 && abs(s.brightness - 20) <= 1 } else { return false } } }
        model.deleteMood(offMood)

        // As widgets, Control Centre and Siri do it (through the saved home).
        model.saveWaitingNow()
        _ = await LightControl.setRoom(roomID, .brightness(20))
        await expect("Room 20% (widget/Siri)") { all($0, "not 20%") { abs($0.brightness - 20) <= 1 } }
        _ = await LightControl.toggleRoom(roomID)
        await expect("Room toggle off (widget/Siri)") { all($0, "not off") { !$0.on } }
        _ = await LightControl.toggleRoom(roomID)
        await expect("Room toggle on (widget/Siri)") { all($0, "not on") { $0.on } }
        _ = await LightControl.applyMood(mood.id.uuidString)
        await expect("Mood (widget/Siri)") { all($0, "not the mood") { s in
            if case .white(let k) = s.mode { return abs(k - 2700) <= 200 && abs(s.brightness - 25) <= 1 } else { return false } } }
        _ = await LightControl.stepRoom(roomID, by: -10)
        await expect("Dimmer step (widget): 25% to 20%") { all($0, "not 20%") { abs($0.brightness - 20) <= 1 } }

        // Plugs and Apple Home lights are never switched by this test (it can't know what a plug runs).
        lines.append("     Plugs and Apple Home lights: not touched")

        // Put everything back exactly (combined pairs separated first, so each goes back to its own look).
        if let createdMood { model.deleteMood(createdMood) }
        // (Only pairs this sweep made; the wrapper also puts back their rooms.)
        for pair in pairs where sweepCombined.contains(pair.partner.id) { model.separate(pair.partner.id) }
        if !pairs.isEmpty { try? await Task.sleep(for: .seconds(1)) }
        for bulb in bulbs + partners {
            guard let before = originals[bulb.id] else { continue }
            model.commit(.state(LightState(pilot: before, fallback: bulb.state)), to: [bulb.id])
        }
        try? await Task.sleep(for: .seconds(3))
        for bulb in bulbs + partners {
            guard let before = originals[bulb.id] else { continue }
            var after = await read(bulb)
            if before["state"] as? Bool == false {
                // A light that was off can't be sent its look (it ignores one while off): it must be off, and
                // owe its own look for when it's next switched on.
                let off = after?["state"] as? Bool == false
                let kept = model.bulb(bulb.id)?.state.lookPending == true
                let sameAnyway = compared.allSatisfy { key in before[key].map { "\($0)" } == after?[key].map { "\($0)" } }
                let ok = off && (kept || sameAnyway)
                if !ok { failures += 1 }
                lines.append(ok ? "     \(bulb.name) put back off, comes on as it was" : "FAIL \(bulb.name) put back: \(off ? "look for switch-on not kept" : "not off")")
                continue
            }
            var differs = compared.filter { key in before[key].map { "\($0)" } != after?[key].map { "\($0)" } }
            if !differs.isEmpty {
                // The exact reading, sent back as it was.
                await WizLink.setPilot(restoreParams(before), on: bulb.address, key: bulb.id, schedule: WizLink.patientSchedule)
                try? await Task.sleep(for: .seconds(2))
                after = await read(bulb)
                differs = compared.filter { key in before[key].map { "\($0)" } != after?[key].map { "\($0)" } }
            }
            if !differs.isEmpty { failures += 1 }
            lines.append(differs.isEmpty ? "     \(bulb.name) put back exactly" : "FAIL \(bulb.name) put back differs: " + differs.joined(separator: ", "))
        }
        lines.append(failures == 0 ? "Feature sweep: ALL PASSED" : "Feature sweep: \(failures) FAILED")
        return lines
    }

    /// Below 10%, on one lit colour bulb (only ever dimmer than it was, then put back exactly):
    /// Lumen's 5% (the dimmer itself, look unchanged) and Apple Home's 1%, with what the bulb reports for each.
    static func lowLightTest() async -> [String] {
        let model = LightsModel.shared
        var lines = ["== Below 10% (one lit colour bulb; dimmer only, then put back)"]
        // Not a bulb on a scene: scenes stop at 10%, so there'd be nothing below 10 to check.
        guard let bulb = model.bulbs.first(where: { bulb in
            if case .scene = bulb.state.mode { return false }
            // Not a combined bulb either: a change would reach its partner too, and only this one is read back.
            if bulb.joinedTo != nil || !model.home.partners(of: bulb.id).isEmpty { return false }
            return bulb.kind == .colour && bulb.state.on && bulb.reachable && bulb.state.brightness >= 10 && !LightLink.isGovee(bulb.id) && mayChange(bulb)
        }),
              let before = await read(bulb) else { lines.append("Skipped: no lit colour bulb"); return lines }
        let original = bulb.state
        func raw(_ pilot: [String: Any]?) -> String {
            guard let pilot else { return "no answer" }
            return ["state", "dimming", "r", "g", "b", "c", "w", "temp", "sceneId"].compactMap { key in pilot[key].map { "\(key) \($0)" } }.joined(separator: ", ")
        }
        func putBack() async -> String {
            model.commit(.state(original), to: [bulb.id])
            try? await Task.sleep(for: .seconds(2.5))
            let after = await read(bulb)
            let differs = compared.filter { key in before[key].map { "\($0)" } != after?[key].map { "\($0)" } }
            return differs.isEmpty ? "     put back exactly" : "FAIL put back differs: " + differs.joined(separator: ", ")
        }
        lines.append("\(bulb.name) before: \(raw(before))")
        // Lumen's own way.
        model.commit(.brightness(5), to: [bulb.id])
        try? await Task.sleep(for: .seconds(2.5))
        let low = await read(bulb)
        // The dimmer at 5, and the look (temperature or channels) exactly as before.
        let look = ["r", "g", "b", "c", "w", "temp", "sceneId"]
        let sameLook = look.allSatisfy { key in before[key].map { "\($0)" } == low?[key].map { "\($0)" } }
        let ok = (low?["dimming"] as? Int) == 5 && sameLook
        lines.append("\(ok ? "OK  " : "FAIL") Lumen 5%: \(raw(low)) (screen \(model.bulb(bulb.id)?.state.brightness ?? -1)%)")
        lines.append(await putBack())
        // Apple Home's 1%, to see what it really does to the bulb.
        if let twin = HomeHub.shared.twin(for: bulb), twin.dimmable {
            HomeHub.shared.setBrightness(twin.id, 1)
            try? await Task.sleep(for: .seconds(4))
            lines.append("     Apple Home 1% (\(twin.name)): \(raw(await read(bulb)))")
            lines.append(await putBack())
        } else {
            lines.append("     Apple Home 1%: skipped (no Apple Home twin here)")
        }
        return lines
    }

    private static func read(_ bulb: Bulb) async -> [String: Any]? {
        for _ in 0..<5 { if let pilot = await LightLink.getPilot(id: bulb.id, address: bulb.address) { return pilot } }
        return nil
    }

    private static func readAll(_ bulbs: [Bulb]) async -> [String: [String: Any]] {
        await withTaskGroup(of: (String, [String: Any]?).self) { group in
            for bulb in bulbs { group.addTask { (bulb.id, await read(bulb)) } }
            var all: [String: [String: Any]] = [:]
            for await (id, pilot) in group { if let pilot { all[id] = pilot } }
            return all
        }
    }

    /// A change that puts a light back as it was read: one kind of look only (a scene, a white, or
    /// channels), as the lights refuse a message that mixes them or names scene 0.
    static func restoreParams(_ pilot: [String: Any]) -> [String: Any] {
        var params: [String: Any] = ["state": (pilot["state"] as? Bool) ?? true]
        guard params["state"] as? Bool == true else { return params }
        if let dimming = pilot["dimming"] { params["dimming"] = dimming }
        if let scene = pilot["sceneId"] as? Int, scene > 0 {
            params["sceneId"] = scene
            if let speed = pilot["speed"] { params["speed"] = speed }
        } else if let temp = pilot["temp"] as? Int, temp > 0 {
            params["temp"] = temp
        } else {
            for key in ["r", "g", "b", "c", "w"] { if let value = pilot[key] { params[key] = value } }
        }
        return params
    }

    private static func text(_ pilot: [String: Any]?, _ key: String) -> String { pilot?[key].map { "\($0)" } ?? "-" }

    /// Differences between two readings that matter to how a light looks (an off light's colour doesn't).
    private static func differences(_ want: [String: Any], _ got: [String: Any]?) -> [String] {
        let wantOn = (want["state"] as? Bool) == true
        let keys = wantOn ? compared : ["state"]
        return keys.filter { text(want, $0) != text(got, $0) }.map { "\($0) \(text(want, $0))→\(text(got, $0))" }
    }

    /// Hard use, as fast as a finger and faster, on every lit light at once. Everything is put back exactly.
    static func pressureTest() async -> [String] {
        let model = LightsModel.shared
        var lines = ["== Pressure test (lit lights only; nothing that was off is switched on)"]
        let lit = model.bulbs.filter { !LightLink.isGovee($0.id) && $0.kind.hasBrightness && $0.state.on && $0.reachable && mayChange($0) }
        guard !lit.isEmpty else { lines.append("Skipped: no lit lights"); return lines }
        let ids = lit.map(\.id)
        var start: [String: [String: Any]] = [:]
        for bulb in lit { if let pilot = await read(bulb) { start[bulb.id] = pilot } }
        let startStates = Dictionary(uniqueKeysWithValues: lit.compactMap { bulb in
            start[bulb.id].map { (bulb.id, LightState(pilot: $0, fallback: bulb.state)) }
        })
        var failures = 0

        /// Checks every lit light against what it should be, on the light itself and on screen.
        func check(_ label: String, on: Bool, brightness: Int? = nil, exact: Bool = false) async {
            var bad: [String] = []
            // All lights read at once, so a check takes about as long as the slowest light, not all of them in turn.
            var readings = await readAll(lit)
            // A slow light may just have missed this round: ask the ones that didn't answer again.
            for _ in 0..<3 {
                let missing = lit.filter { readings[$0.id] == nil }
                if missing.isEmpty { break }
                try? await Task.sleep(for: .seconds(1))
                readings.merge(await readAll(missing)) { _, new in new }
            }
            for bulb in lit {
                let pilot = readings[bulb.id]
                let light = pilot.map { LightState(pilot: $0, fallback: bulb.state) }
                let screen = model.bulb(bulb.id)?.state
                if exact, let want = start[bulb.id] {
                    let diff = differences(want, pilot)
                    if !diff.isEmpty { bad.append("\(bulb.name) light differs: " + diff.joined(separator: ", ")) }
                }
                if light?.on != on { bad.append("\(bulb.name) light is \(light.map { $0.on ? "on" : "off" } ?? "not answering")") }
                if screen?.on != on { bad.append("\(bulb.name) screen shows \(screen?.on == true ? "on" : "off")") }
                if on, let brightness {
                    if let level = light?.brightness, abs(level - brightness) > 1 { bad.append("\(bulb.name) light \(level)% not \(brightness)%") }
                    if let level = screen?.brightness, abs(level - brightness) > 1 { bad.append("\(bulb.name) screen \(level)% not \(brightness)%") }
                }
                if on, let light, let screen, screen.brightness != light.brightness || screen.summary != light.summary {
                    bad.append("\(bulb.name) screen \(screen.summary) \(screen.brightness)% but light \(light.summary) \(light.brightness)%")
                }
            }
            failures += bad.isEmpty ? 0 : 1
            lines.append(bad.isEmpty ? "OK   \(label)" : "FAIL \(label): " + bad.joined(separator: "; "))
        }

        // 1. Ten fast taps on each light (0.15 s apart): an even number, so each must end on, as it was.
        for _ in 0..<10 {
            for id in ids { model.toggle([id]) }
            try? await Task.sleep(for: .milliseconds(150))
        }
        try? await Task.sleep(for: .seconds(6))
        await check("10 fast taps on each light end on, exactly as before", on: true, exact: true)

        // 2. A wild drag across all lit lights together (25 steps, 30 ms apart), never brighter than the
        // dimmest of them, lifted a little below it.
        let dimmest = startStates.values.map(\.brightness).min() ?? 50
        // Never above the dimmest (a light can sit below 10%), so the drag range is never empty.
        let target = min(dimmest, max(10, dimmest - 3))
        for step in 0..<25 {
            model.preview(.brightness(target + (step * 7) % (dimmest - target + 1)), to: ids)
            try? await Task.sleep(for: .milliseconds(30))
        }
        model.commit(.brightness(target), to: ids)
        try? await Task.sleep(for: .seconds(6))
        await check("Fast drag on all lit lights ends at \(target)%", on: true, brightness: target)

        // 3. Off and straight back on as a group, twice, 0.3 s apart: comes back at 50%.
        for _ in 0..<2 {
            model.toggle(ids); try? await Task.sleep(for: .milliseconds(300))
            model.toggle(ids); try? await Task.sleep(for: .milliseconds(300))
        }
        try? await Task.sleep(for: .seconds(6))
        await check("Group off/on twice comes back at \(target)%", on: true, brightness: target)

        // 4. A mood of how they started puts every channel back exactly.
        model.applyMood(Mood(id: UUID(), name: "Test", symbol: "sparkles", settings: startStates))
        try? await Task.sleep(for: .seconds(6))
        await check("Mood puts each light back exactly", on: true, exact: true)

        // 4b. Two bulbs combined into one light: tapping the light switches both, and they come back exactly.
        if ids.count >= 2 {
            let lead = ids[0], second = ids[1]
            model.combine(second, into: lead)
            try? await Task.sleep(for: .seconds(4))
            let hidden = !MainPage.tiles().contains { $0.id == second }
            model.toggle([lead])
            try? await Task.sleep(for: .seconds(4))
            let offOK = await [lead, second].asyncAllSatisfy { id in
                guard let bulb = model.bulb(id) else { return false }
                return (await read(bulb))?["state"] as? Bool == false
            }
            model.toggle([lead])
            try? await Task.sleep(for: .seconds(4))
            let onOK = await [lead, second].asyncAllSatisfy { id in
                guard let bulb = model.bulb(id) else { return false }
                return (await read(bulb))?["state"] as? Bool == true
            }
            model.separate(second)
            // Combining gave the second bulb the first one's look; put it back.
            if let state = startStates[second] { model.apply([second: .state(state)]) }
            try? await Task.sleep(for: .seconds(5))
            let ok = hidden && offOK && onOK
            if !ok { failures += 1 }
            lines.append("\(ok ? "OK  " : "FAIL") Combined two bulbs: one tile \(hidden ? "yes" : "NO"), both off \(offOK ? "yes" : "NO"), both back on \(onOK ? "yes" : "NO")")
            await check("After separating, each light exactly as before", on: true, exact: true)
        }

        // 5. All off, then Undo (only when there's nothing from Apple Home that All off would also touch).
        let hub = HomeHub.shared
        if hub.homeOnlyLights.contains(where: \.isOn) || hub.plugs.contains(where: \.isOn) {
            lines.append("Skipped All off/Undo: it would also switch Apple Home lights or plugs")
        } else {
            // A combined partner of a picked light counts as picked (it always does what its lead does).
            let picked = Set(model.home.withPartners(ids))
            let others = model.bulbs.filter { !picked.contains($0.id) && $0.state.on }
            if others.isEmpty {
                model.allOff()
                try? await Task.sleep(for: .seconds(1.5))
                await check("All off: lights and screen off", on: false)
                // Undo is offered for 10 seconds, as on the screen.
                if model.undoAllOff == nil {
                    failures += 1
                    lines.append("FAIL Undo was no longer offered when tapped")
                }
                model.undoLastAllOff()
                try? await Task.sleep(for: .seconds(6))
                await check("Undo puts each light back exactly", on: true, exact: true)
            } else {
                lines.append("Skipped All off/Undo: other lights are on (" + others.map(\.name).joined(separator: ", ") + ")")
            }
        }

        // Safety net: anything not exactly as it started is set straight, directly, and checked.
        for bulb in lit {
            guard let want = start[bulb.id] else { continue }
            if differences(want, await read(bulb)).isEmpty { continue }
            let params = restoreParams(want)
            var fixed = false
            for _ in 0..<3 where !fixed {
                _ = await WizLink.send("setPilot", params: params, to: bulb.address, schedule: WizLink.patientSchedule)
                try? await Task.sleep(for: .seconds(1.5))
                fixed = differences(want, await read(bulb)).isEmpty
            }
            lines.append(fixed ? "Put back directly: \(bulb.name)" : "FAIL could not put back \(bulb.name): \(differences(want, await read(bulb)).joined(separator: ", "))")
            if !fixed { failures += 1 }
        }
        lines.append(failures == 0 ? "Pressure test: all passed" : "Pressure test: \(failures) FAILED")
        return lines
    }
}

extension Array {
    func asyncAllSatisfy(_ test: (Element) async -> Bool) async -> Bool {
        for element in self where !(await test(element)) { return false }
        return true
    }
}
