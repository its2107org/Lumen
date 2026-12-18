import Foundation
import SwiftUI

/// What a light can do, worked out from the model name the bulb reports.
enum LightKind: String, Codable, Hashable {
    /// Full colour plus tunable white.
    case colour
    /// Warm to cool white, no colour.
    case tunableWhite
    /// Brightness only (most filament bulbs).
    case dimmable
    /// A smart plug: on and off only.
    case plug
    /// Colour and white without WiZ's scenes (a Govee light).
    case lamp
    /// A WiZ device that hasn't said what it is (it could be a plug): switched on and off on its own only,
    /// left out of rooms and All off, until Lumen learns what it is.
    case unknown

    /// WiZ module names look like `ESP01_SHRGB1C_31`. The middle part says what the light can do.
    init(moduleName: String) {
        let parts = moduleName.uppercased().split(separator: "_")
        let identifier = parts.count > 1 ? String(parts[1]) : moduleName.uppercased()
        if identifier.contains("RGB") {
            self = .colour
        } else if identifier.contains("TW") {
            self = .tunableWhite
        } else if identifier.contains("SOCKET") {
            self = .plug
        } else if identifier.contains("DW") || identifier.contains("DIM") {
            self = .dimmable
        } else {
            self = .unknown
        }
    }

    var hasColour: Bool { self == .colour || self == .lamp }
    var hasWhiteTuning: Bool { self == .colour || self == .tunableWhite || self == .lamp }
    var hasBrightness: Bool { self != .plug && self != .unknown }
    var hasScenes: Bool { self != .plug && self != .lamp && self != .unknown }
    /// Switches only (no brightness or look): a plug, or a device not yet known.
    var switchOnly: Bool { self == .plug || self == .unknown }
    /// The dimmest it can go: 1% for WiZ colour bulbs (as Apple Home sets them; tested on firmware 1.38)
    /// and the Govee lamp; 10% for white-only WiZ bulbs (not tested lower).
    var lowestBrightness: Int { self == .colour || self == .lamp ? 1 : 10 }

    var label: String {
        switch self {
        case .colour, .lamp: "Colour and white"
        case .tunableWhite: "Warm to cool white"
        case .dimmable: "Dimmable white"
        case .plug: "Smart plug"
        case .unknown: "Not yet known"
        }
    }
}

/// How a light is lit: a shade of white, a colour, or one of WiZ's built-in scenes.
enum LightMode: Codable, Hashable {
    case white(kelvin: Int)
    case colour(red: Int, green: Int, blue: Int)
    case scene(id: Int, speed: Int)
}

/// Everything about how one light looks right now.
struct LightState: Codable, Hashable {
    var on: Bool
    /// 1 to 100 per cent. WiZ colour bulbs (firmware 1.38, tested) and the Govee lamp take 1 to 100;
    /// white-only WiZ bulbs and scenes stay at 10 and above.
    var brightness: Int
    var mode: LightMode
    /// For a light mixing colour and white (as the WiZ app and Apple Home set them): the red, green,
    /// blue, cool-white and warm-white levels exactly as the light reported them. They're sent back
    /// untouched, so putting a light back (or changing only its brightness) never alters its look.
    /// Brightness is the light's own dimmer setting, the same number the WiZ app and Apple Home show.
    var mix: [Int]? = nil
    /// Set while the light is off but its saved look isn't the one it has (a look can't be sent to a light
    /// that's off: put back after a mood or a flash, say). The next switch-on then sends the whole look, not
    /// just "on", so it comes back as saved and never in the look it had before.
    var lookPending: Bool? = nil

    static let `default` = LightState(on: true, brightness: 100, mode: .white(kelvin: 2700))

    // Saved under a new name: older versions saved a rescaled mix (with a matching, lower brightness)
    // that must never be sent back to a light, so it's dropped and the next reading replaces it.
    private enum CodingKeys: String, CodingKey {
        case on, brightness, mode
        case mix = "channels"
        // Saved under a new name: older versions could keep a stale mark that brought a light back on in an
        // old colour (a mood's "off" carried a look), so those marks are dropped.
        case lookPending = "owesLook"
    }

    /// The message a WiZ light understands, for this state.
    func pilotParams(for kind: LightKind) -> [String: Any] {
        guard on else { return ["state": false] }
        var params: [String: Any] = ["state": true]
        if kind.switchOnly { return params }
        // The dimmer alone sets how bright it is, down to the lowest the light takes (scenes stop at 10).
        var lowest = kind.lowestBrightness
        if case .scene = mode { lowest = max(10, lowest) }
        params["dimming"] = min(100, max(lowest, brightness))
        switch mode {
        case .white(let kelvin):
            if kind.hasColour, let mix, mix.count == 5 {
                // A white made from the light's own white channels: sent back exactly as read.
                params["r"] = mix[0]
                params["g"] = mix[1]
                params["b"] = mix[2]
                params["c"] = mix[3]
                params["w"] = mix[4]
            } else if kind.hasWhiteTuning {
                params["temp"] = kelvin
            }
        case .colour(let red, let green, let blue):
            if kind.hasColour, let mix, mix.count == 5 {
                params["r"] = mix[0]
                params["g"] = mix[1]
                params["b"] = mix[2]
                params["c"] = mix[3]
                params["w"] = mix[4]
            } else if kind.hasColour {
                // Full strength channels, so the dimmer alone sets how bright it is.
                let top = Double(max(red, green, blue, 1))
                params["r"] = Int((Double(red) * 255 / top).rounded())
                params["g"] = Int((Double(green) * 255 / top).rounded())
                params["b"] = Int((Double(blue) * 255 / top).rounded())
            } else if kind.hasWhiteTuning {
                params["temp"] = Self.nearestKelvin(red: red, green: green, blue: blue)
            }
        case .scene(let id, let speed):
            params["sceneId"] = id
            if WizScene.find(id)?.isDynamic == true { params["speed"] = min(200, max(10, speed)) }
        }
        return params
    }

    /// For a WiZ light that's off: its look sent with "off", which it stores without lighting up (firmware
    /// 1.38, tested on the bench), so its next plain "on" comes on in it. nil where that isn't known to work
    /// (scenes, plugs). Never sent without "state": a look alone switches an off light on.
    func presetParams(for kind: LightKind) -> [String: Any]? {
        guard !on, !kind.switchOnly else { return nil }
        if case .scene = mode { return nil }
        var lit = self
        lit.on = true
        var params = lit.pilotParams(for: kind)
        params["state"] = false
        return params
    }

    /// Rough warm/cool match for a colour, for lights that can only do white.
    static func nearestKelvin(red: Int, green: Int, blue: Int) -> Int {
        let warmth = Double(red - blue) / 255
        return Int(4000 - warmth * 1800)
    }

    /// The colour to show on screen for this state.
    var displayColor: Color {
        switch mode {
        case .white(let kelvin): Color.kelvin(kelvin)
        case .colour(let red, let green, let blue): Color(red: Double(red) / 255, green: Double(green) / 255, blue: Double(blue) / 255)
        case .scene(let id, _): WizScene.find(id)?.colors.first ?? .orange
        }
    }

    /// Whether text on top of this colour should be white.
    var isDarkColour: Bool {
        switch mode {
        case .colour(let red, let green, let blue): 0.299 * Double(red) + 0.587 * Double(green) + 0.114 * Double(blue) < 150
        case .scene(let id, _): [1, 2, 23, 26, 28].contains(id)
        case .white: false
        }
    }

    /// The colours to show on screen (scenes have several).
    var displayColors: [Color] {
        if case .scene(let id, _) = mode, let scene = WizScene.find(id) { return scene.colors }
        return [displayColor]
    }

    /// A short description, e.g. "Warm white" or "Ocean".
    var summary: String {
        guard on else { return "Off" }
        switch mode {
        case .white(let kelvin): return WhitePreset.name(for: kelvin)
        case .colour(let red, let green, let blue): return ColourNamer.name(red: red, green: green, blue: blue)
        case .scene(let id, _): return WizScene.find(id)?.name ?? "Scene"
        }
    }

    /// Reads the state a light reports back.
    init(pilot: [String: Any], fallback: LightState = .default) {
        func int(_ key: String) -> Int? {
            if let value = pilot[key] as? Int { return value }
            if let value = pilot[key] as? Double { return Int(value) }
            return nil
        }
        on = (pilot["state"] as? Bool) ?? fallback.on
        // On, the light itself says how it looks; off, it still owes the saved look.
        lookPending = on ? nil : fallback.lookPending
        brightness = min(100, max(1, int("dimming") ?? fallback.brightness))
        let sceneID = int("sceneId") ?? 0
        let red = int("r") ?? 0, green = int("g") ?? 0, blue = int("b") ?? 0
        let cool = int("c") ?? 0, warm = int("w") ?? 0
        let strongest = max(red, green, blue, cool, warm)
        if sceneID == 0, strongest > 0, (strongest < 250 || cool > 0 || warm > 0), pilot["temp"] == nil {
            // Keep the channels exactly as read; only the on-screen colour is worked out from them.
            mix = [red, green, blue, cool, warm].map { min(255, max(0, $0)) }
            let scale = 255 / Double(strongest)
            let full = [red, green, blue, cool, warm].map { min(255, Int((Double($0) * scale).rounded())) }
            // What it looks like: the colour plus the whites mixed in.
            let r = Double(full[0]) + Double(full[4]) * 1.0 + Double(full[3])
            let g = Double(full[1]) + Double(full[4]) * 0.72 + Double(full[3])
            let b = Double(full[2]) + Double(full[4]) * 0.4 + Double(full[3])
            let top = max(r, g, b, 1)
            if red + green + blue == 0 {
                // Only the white channels: it's a white, warmer the more warm white it has.
                mode = .white(kelvin: 2700 + Int((3800 * Double(cool) / Double(max(1, cool + warm))).rounded()))
            } else {
                mode = .colour(red: Int(r / top * 255), green: Int(g / top * 255), blue: Int(b / top * 255))
            }
        } else if sceneID > 0 {
            mode = .scene(id: sceneID, speed: int("speed") ?? 100)
        } else if let kelvin = int("temp"), kelvin > 0 {
            mode = .white(kelvin: kelvin)
        } else if red + green + blue > 0 {
            mode = .colour(red: red, green: green, blue: blue)
        } else {
            mode = fallback.mode
        }
        // Off and owing its saved look: what it reports is the old look it's holding, not the one it'll
        // come on in, so the saved look stays.
        if !on && fallback.lookPending == true {
            // Unless it's already holding exactly that look (it took it some other way): nothing is owed then.
            let saysLook = sceneID > 0 || strongest > 0 || int("temp") != nil
            // Brightness too, from the light's own dimmer (holding the look brighter would come on brighter).
            if saysLook, int("dimming") == fallback.brightness, mode == fallback.mode, mix == fallback.mix {
                lookPending = nil
            } else {
                mode = fallback.mode
                mix = fallback.mix
            }
            brightness = fallback.brightness
        }
    }

    init(on: Bool, brightness: Int, mode: LightMode) {
        self.on = on
        self.brightness = brightness
        self.mode = mode
    }
}

/// Why a light didn't do what was asked.
struct LightIssue: Codable, Hashable {
    enum Kind: String, Codable {
        /// It answered "no" to an unsigned change (WiZ error -32602): it needs the WiZ key or "Allow all controls".
        case needsPermission
        /// It refused the signature (WiZ error -32605): the key is wrong, or a clock is off.
        case keyRejected
        /// It answered "no" for another reason.
        case refused
        /// It didn't answer at all.
        case noAnswer
        /// It answered, but isn't showing the change (shown until the next change to it).
        case didntChange
    }
    var kind: Kind
    var code: Int?
    var detail: String?

    /// Turns a light's "no" into a reason.
    static func rejected(code: Int, message: String, signed: Bool) -> LightIssue {
        switch code {
        case -32605: LightIssue(kind: .keyRejected, code: code, detail: message)
        case -32602 where !signed: LightIssue(kind: .needsPermission, code: code, detail: message)
        default: LightIssue(kind: .refused, code: code, detail: message)
        }
    }

    static let noAnswer = LightIssue(kind: .noAnswer)
    static let didntChange = LightIssue(kind: .didntChange)

    var short: String {
        switch kind {
        case .needsPermission: "Needs WiZ permission"
        case .keyRejected: "WiZ key not accepted"
        case .refused: "Refused" + (code.map { " (\($0))" } ?? "")
        case .noAnswer: "Didn't respond · tap to retry"
        case .didntChange: "Didn't change"
        }
    }

    /// Whether the fix is on the WiZ side (key or settings) rather than power or Wi-Fi.
    var isPermission: Bool { kind == .needsPermission || kind == .keyRejected }
}

/// One WiZ light (or plug) in the home.
struct Bulb: Codable, Identifiable, Hashable {
    /// The light's hardware address, which never changes.
    var id: String
    var name: String
    /// Where it lives on the home Wi-Fi. This can change; Lumen finds it again by its hardware address.
    var address: String
    var kind: LightKind
    var model: String
    var minKelvin: Int
    var maxKelvin: Int
    var roomID: UUID?
    var state: LightState
    var reachable: Bool {
        didSet {
            if reachable { missingSince = nil } else if missingSince == nil { missingSince = Date() }
        }
    }
    var signal: Int?
    /// When it stopped answering (nil while it answers).
    var missingSince: Date? = nil
    /// Missed checks for over a minute: shown as not responding rather than reconnecting.
    var longMissing: Bool {
        guard !reachable, let missingSince else { return false }
        return Date().timeIntervalSince(missingSince) > 60
    }
    /// Why the last change didn't work, if it didn't. Cleared when a change works.
    var issue: LightIssue? = nil
    /// Combined with another bulb (e.g. two bulbs in one lamp): that bulb's id. This one then has no tile
    /// of its own and does whatever that one is told.
    var joinedTo: String? = nil
    /// Set to 10 if this light once refused a level below 10% (firmware that doesn't take it); it then
    /// stops at 10 like white-only bulbs.
    var lowFloor: Int? = nil
    /// The icon chosen for it (a symbol from LightIcon.choices); unset = one that fits its kind.
    var icon: String? = nil
    /// For a plug: whether All off (and "all lights" on/off) switches it. Unset = only if it's named like a lamp.
    var inAllOff: Bool? = nil
    /// Every light is in All off; a plug only if chosen (a plug could be running anything).
    /// A device not yet known (it could be a plug) is left out unless chosen.
    var includedInAllOff: Bool {
        if kind == .unknown { return inAllOff == true }
        return kind != .plug || (inAllOff ?? AllOff.soundsLikeALight(name))
    }

    /// Whether it has said what it is (WiZ model name; the Govee lamp is found by its own kind of search).
    var isIdentified: Bool { !model.isEmpty || LightLink.isGovee(id) }

    /// Whether Flash can be used: a light known to be one (never a plug or an unknown device).
    var canFlash: Bool {
        guard kind != .plug else { return false }
        if LightLink.isGovee(id) { return true }
        return Self.isKnownLight(model)
    }

    /// A WiZ module name that's positively a light (not a plug or something unknown).
    static func isKnownLight(_ moduleName: String) -> Bool {
        let parts = moduleName.uppercased().split(separator: "_")
        guard parts.count > 1 else { return false }
        let kind = parts[1]
        if kind.contains("SOCKET") { return false }
        return kind.contains("RGB") || kind.contains("TW") || kind.contains("DW") || kind.contains("DIM")
    }

    /// The dimmest this light goes.
    var lowestBrightness: Int { max(kind.lowestBrightness, lowFloor ?? 0) }

    /// One line for under the light's name.
    var statusLine: String {
        if let issue { return issue.short }
        // A light missing a few checks is usually just dropping messages: it's still being tried, and taps
        // still go to it, so it isn't called disconnected.
        if reachable { return state.summary }
        return longMissing ? "Not responding" : "Reconnecting…"
    }

    var kelvinRange: ClosedRange<Int> { minKelvin...max(minKelvin + 100, maxKelvin) }

    var symbol: String {
        if let icon, LightIcon.choices.contains(icon) { return icon }
        return switch kind {
        case .plug: "powerplug.fill"
        case .unknown: "questionmark.circle"
        case .dimmable: "lightbulb.led.fill"
        case .lamp: "lamp.table.fill"
        default: "lightbulb.fill"
        }
    }
}

/// Icons a light can be given (shown in the app and on widgets), as Apple Home offers.
enum LightIcon {
    static let choices = [
        "lightbulb.fill", "lightbulb.led.fill", "lamp.table.fill", "lamp.desk.fill", "lamp.floor.fill",
        "lamp.ceiling.fill", "light.recessed.fill", "light.cylindrical.ceiling.fill", "chandelier.fill",
        "light.strip.2.fill", "light.panel.fill", "fan.ceiling.fill", "powerplug.fill", "bed.double.fill", "sofa.fill",
    ]
}

struct Room: Codable, Identifiable, Hashable {
    var id: UUID
    var name: String
    var symbol: String
}

/// How an Apple Home light or plug looks, for moods.
struct HomeLook: Codable, Hashable {
    var on: Bool
    var brightness: Int?
    /// Colour, when it shows one (hue 0-360, saturation 0-100).
    var hue: Double?
    var saturation: Double?
    /// White warmth in Apple's mireds, when it shows white.
    var mireds: Int?
}

/// A saved look for some or all lights, e.g. "Dinner" or "Film night".
struct Mood: Codable, Identifiable, Hashable {
    var id: UUID
    var name: String
    var symbol: String
    /// Light id to how it should look. Lights not listed are left alone.
    var settings: [String: LightState]
    /// Lights and plugs reached through Apple Home (by Apple Home's id), and how they should look.
    var homeLooks: [String: HomeLook]? = nil

    var previewColors: [Color] {
        let lit = settings.values.filter(\.on)
        if lit.isEmpty { return [Color(white: 0.25)] }
        var seen: [Color] = []
        for state in lit.sorted(by: { $0.summary < $1.summary }) {
            for color in state.displayColors where !seen.contains(color) { seen.append(color) }
        }
        return Array(seen.prefix(4))
    }
}

/// Everything Lumen knows about the home. Saved in the shared space so widgets and shortcuts can use it.
struct HomeSetup: Codable, Hashable {
    var bulbs: [Bulb] = []
    var rooms: [Room] = []
    var moods: [Mood] = []
    var favouriteColours: [RGB] = RGB.defaultFavourites

    /// The lights as shown: a bulb combined into another isn't listed on its own.
    var shownBulbs: [Bulb] { bulbs.filter { $0.joinedTo == nil } }

    /// The other bulbs combined into this one.
    func partners(of id: String) -> [Bulb] { bulbs.filter { $0.joinedTo == id } }

    /// Drops a scene for any light that can't play it (a plug, the Govee lamp, a white bulb for a colour scene).
    /// Only what each light can do: a room's brightness, white or colour never switches on a plug, a
    /// white-only bulb isn't sent colour, and a scene goes only to lights that play it.
    func playable(_ changes: [String: LightChange]) -> [String: LightChange] {
        var fitted: [String: LightChange] = [:]
        for (id, change) in changes {
            guard let bulb = bulbs.first(where: { $0.id == id }) else { fitted[id] = change; continue }
            let kind = bulb.kind
            switch change {
            case .power:
                fitted[id] = change
            case .brightness:
                if kind.hasBrightness { fitted[id] = change }
            case .mode(let mode):
                switch mode {
                case .white: if kind.hasWhiteTuning { fitted[id] = change }
                case .colour: if kind.hasColour { fitted[id] = change }
                case .scene(let sceneID, _): if WizScene.find(sceneID)?.works(on: kind) ?? false { fitted[id] = change }
                }
            case .state(let state):
                // A plug only switches; a saved look is otherwise sent as is (each light's own look).
                fitted[id] = kind.switchOnly ? .power(state.on) : change
            }
        }
        return fitted
    }

    /// The same lights plus every bulb combined into them, so combined bulbs always move together.
    func withPartners(_ ids: [String]) -> [String] {
        let wanted = Set(ids)
        return ids + bulbs.filter { bulb in bulb.kind != .plug && bulb.joinedTo.map { wanted.contains($0) } == true && !wanted.contains(bulb.id) }.map(\.id)
    }

    func withPartners(_ changes: [String: LightChange]) -> [String: LightChange] {
        var all = changes
        // A plug never goes along with a lamp (it can't be combined any more; one combined before is left alone).
        for bulb in bulbs where all[bulb.id] == nil && bulb.kind != .plug {
            if let lead = bulb.joinedTo, let change = changes[lead] { all[bulb.id] = change }
        }
        return all
    }

    func bulbs(in room: Room?) -> [Bulb] {
        bulbs.filter { $0.roomID == room?.id && $0.joinedTo == nil }.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func bulbs(inRoomID id: UUID?) -> [Bulb] {
        bulbs.filter { $0.roomID == id }
    }

    var unassigned: [Bulb] { bulbs(in: nil) }

    func room(_ id: UUID?) -> Room? { rooms.first { $0.id == id } }
}

struct RGB: Codable, Hashable {
    var red: Int
    var green: Int
    var blue: Int

    var color: Color { Color(red: Double(red) / 255, green: Double(green) / 255, blue: Double(blue) / 255) }

    static let defaultFavourites: [RGB] = [
        RGB(red: 255, green: 40, blue: 20),
        RGB(red: 255, green: 120, blue: 0),
        RGB(red: 255, green: 200, blue: 40),
        RGB(red: 60, green: 220, blue: 90),
        RGB(red: 0, green: 200, blue: 255),
        RGB(red: 40, green: 80, blue: 255),
        RGB(red: 150, green: 50, blue: 255),
        RGB(red: 255, green: 60, blue: 160)
    ]
}

// MARK: - Colour helpers

extension Color {
    /// Roughly how a white light at this temperature looks.
    static func kelvin(_ kelvin: Int) -> Color {
        let (r, g, b) = kelvinToRGB(kelvin)
        return Color(red: r, green: g, blue: b)
    }

    static func kelvinToRGB(_ kelvin: Int) -> (Double, Double, Double) {
        // Tanner Helland's approximation, softened a little so warm whites don't look orange.
        let temp = Double(min(10000, max(1000, kelvin))) / 100
        var red: Double, green: Double, blue: Double
        if temp <= 66 {
            red = 255
            green = 99.4708025861 * log(temp) - 161.1195681661
            blue = temp <= 19 ? 0 : 138.5177312231 * log(temp - 10) - 305.0447927307
        } else {
            red = 329.698727446 * pow(temp - 60, -0.1332047592)
            green = 288.1221695283 * pow(temp - 60, -0.0755148492)
            blue = 255
        }
        func clamp(_ value: Double) -> Double { min(255, max(0, value)) / 255 }
        let soften = 0.18
        return (clamp(red) * (1 - soften) + soften, clamp(green) * (1 - soften) + soften, clamp(blue) * (1 - soften) + soften)
    }

    /// Hue and saturation of a colour (0...1 each).
    static func hueSaturation(red: Int, green: Int, blue: Int) -> (hue: Double, saturation: Double) {
        let r = Double(red) / 255, g = Double(green) / 255, b = Double(blue) / 255
        let maxV = max(r, g, b), minV = min(r, g, b)
        let delta = maxV - minV
        guard maxV > 0, delta > 0 else { return (0, 0) }
        var hue: Double
        if maxV == r {
            hue = (g - b) / delta
        } else if maxV == g {
            hue = 2 + (b - r) / delta
        } else {
            hue = 4 + (r - g) / delta
        }
        hue /= 6
        if hue < 0 { hue += 1 }
        return (hue, delta / maxV)
    }

    /// Full-brightness colour from a hue and saturation (0...1 each).
    static func rgb(hue: Double, saturation: Double) -> RGB {
        let h = (hue - floor(hue)) * 6
        let s = min(1, max(0, saturation))
        let i = Int(h) % 6
        let f = h - floor(h)
        let p = 1 - s, q = 1 - s * f, t = 1 - s * (1 - f)
        let (r, g, b): (Double, Double, Double) = switch i {
        case 0: (1, t, p)
        case 1: (q, 1, p)
        case 2: (p, 1, t)
        case 3: (p, q, 1)
        case 4: (t, p, 1)
        default: (1, p, q)
        }
        return RGB(red: Int(r * 255), green: Int(g * 255), blue: Int(b * 255))
    }
}

enum WhitePreset: CaseIterable, Identifiable {
    case candle, extraWarm, warm, soft, warmNeutral, neutral, brightNeutral, daylight, coolDaylight, cool

    var id: Self { self }

    var kelvin: Int {
        switch self {
        case .candle: 2200
        case .extraWarm: 2500
        case .warm: 2700
        case .soft: 3000
        case .warmNeutral: 3500
        case .neutral: 4000
        case .brightNeutral: 4500
        case .daylight: 5000
        case .coolDaylight: 5700
        case .cool: 6500
        }
    }

    var name: String {
        switch self {
        case .candle: "Candlelight"
        case .extraWarm: "Extra warm"
        case .warm: "Warm white"
        case .soft: "Soft white"
        case .warmNeutral: "Warm neutral"
        case .neutral: "Neutral"
        case .brightNeutral: "Bright neutral"
        case .daylight: "Daylight"
        case .coolDaylight: "Cool daylight"
        case .cool: "Cool white"
        }
    }

    /// Warmer than any white the bulbs make, warmest first: deep ambers made with the colour channels, down
    /// to firelight in a dark room (colour bulbs only).
    struct DeepWarm: Identifiable, Hashable {
        let name: String
        let red: Int, green: Int, blue: Int
        var id: String { name }
        var mode: LightMode { .colour(red: red, green: green, blue: blue) }
        var color: Color { Color(red: Double(red) / 255, green: Double(green) / 255, blue: Double(blue) / 255) }
        /// For Apple Home lights.
        var hueSaturation: (hue: Double, saturation: Double) { Color.hueSaturation(red: red, green: green, blue: blue) }
    }
    static let deepWarm = [
        DeepWarm(name: "Ember", red: 255, green: 55, blue: 0),
        DeepWarm(name: "Firelight", red: 255, green: 85, blue: 0),
        DeepWarm(name: "Amber", red: 255, green: 118, blue: 10),
    ]

    static func name(for kelvin: Int) -> String {
        let nearest = allCases.min { abs($0.kelvin - kelvin) < abs($1.kelvin - kelvin) } ?? .warm
        return nearest.name
    }
}

enum ColourNamer {
    static func name(red: Int, green: Int, blue: Int) -> String {
        if let shade = WhitePreset.deepWarm.first(where: { $0.red == red && $0.green == green && $0.blue == blue }) { return shade.name }
        let (hue, saturation) = Color.hueSaturation(red: red, green: green, blue: blue)
        if saturation < 0.15 { return "White" }
        let degrees = hue * 360
        let base: String = switch degrees {
        case ..<12: "Red"
        case ..<40: "Orange"
        case ..<65: "Yellow"
        case ..<160: "Green"
        case ..<200: "Turquoise"
        case ..<255: "Blue"
        case ..<290: "Purple"
        case ..<335: "Pink"
        default: "Red"
        }
        return saturation < 0.5 ? "Soft \(base.lowercased())" : base
    }
}

/// Which plugs All off switches. One rule for WiZ plugs and Apple Home plugs, both ways.
enum AllOff {
    static func soundsLikeALight(_ name: String) -> Bool {
        let name = name.lowercased()
        return ["lamp", "light", "lantern"].contains { name.contains($0) }
    }
}

/// An Apple Home light or plug as widgets show it (the app keeps this up to date).
struct HomeTile: Codable, Hashable, Identifiable {
    let id: String
    var name: String
    var room: String
    var isPlug: Bool
    var isOn: Bool
    var dimmable: Bool
    var brightness: Int
    /// Switches with its room (lights always; plugs only if chosen to).
    var withRoom: Bool
}

/// What widgets know of Apple Home's lights and plugs, kept by the app in its own saved copy (separate from
/// the home, so neither save can overwrite the other).
enum HomeTileStore {
    private static let service = "lumen.home"
    private static let account = "homeTiles"
    nonisolated(unsafe) static var demo: [HomeTile]?

    static func load() -> [HomeTile] {
        if let demo { return demo }
        guard let data = SharedVault.read(service: service, account: account) else { return [] }
        return (try? JSONDecoder().decode([HomeTile].self, from: data)) ?? []
    }

    static func save(_ tiles: [HomeTile]) {
        if demo != nil { demo = tiles; return }
        guard let data = try? JSONEncoder().encode(tiles) else { return }
        SharedVault.write(data, service: service, account: account)
    }

    /// Shows a plug or light switched straight away (the widget redraws before Apple Home answers).
    static func setOn(_ id: String, _ on: Bool) {
        var tiles = load()
        guard let index = tiles.firstIndex(where: { $0.id == id }) else { return }
        tiles[index].isOn = on
        save(tiles)
    }
}
