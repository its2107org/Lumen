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
        } else {
            self = .dimmable
        }
    }

    var hasColour: Bool { self == .colour || self == .lamp }
    var hasWhiteTuning: Bool { self == .colour || self == .tunableWhite || self == .lamp }
    var hasBrightness: Bool { self != .plug }
    var hasScenes: Bool { self != .plug && self != .lamp }
    /// The dimmest it can go. WiZ's own dimmer stops at 10%; a WiZ colour bulb goes lower by also
    /// turning down its colour and white channels, and a Govee lamp goes down to 1% by itself.
    var lowestBrightness: Int { self == .colour || self == .lamp ? 1 : 10 }

    var label: String {
        switch self {
        case .colour, .lamp: "Colour and white"
        case .tunableWhite: "Warm to cool white"
        case .dimmable: "Dimmable white"
        case .plug: "Smart plug"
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
    /// 1 to 100 per cent. WiZ's dimmer stops at 10, so below that a WiZ colour bulb stays at 10 and
    /// its channels are turned down instead (see `lowChannels`).
    var brightness: Int
    var mode: LightMode
    /// For a light mixing colour and white (as the WiZ app and Apple Home set them): the red, green,
    /// blue, cool-white and warm-white levels exactly as the light reported them. They're sent back
    /// untouched, so putting a light back (or changing only its brightness) never alters its look.
    /// Brightness is the light's own dimmer setting, the same number the WiZ app and Apple Home show.
    var mix: [Int]? = nil

    static let `default` = LightState(on: true, brightness: 100, mode: .white(kelvin: 2700))

    // Saved under a new name: older versions saved a rescaled mix (with a matching, lower brightness)
    // that must never be sent back to a light, so it's dropped and the next reading replaces it.
    private enum CodingKeys: String, CodingKey {
        case on, brightness, mode
        case mix = "channels"
    }

    /// The message a WiZ light understands, for this state.
    func pilotParams(for kind: LightKind) -> [String: Any] {
        guard on else { return ["state": false] }
        var params: [String: Any] = ["state": true]
        if kind == .plug { return params }
        params["dimming"] = min(100, max(10, brightness))
        if kind == .lamp { params["dimming"] = min(100, max(1, brightness)) }
        if kind == .colour, let low = lowChannels {
            // Below WiZ's 10% floor: dimmer at 10, every channel turned down in step.
            for (key, value) in zip(["r", "g", "b", "c", "w"], low) { params[key] = value }
            return params
        }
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

    /// For a WiZ colour bulb set below 10%: the five channels (red, green, blue, cool, warm) to send
    /// with the dimmer at 10. Nil at 10% and above, and for scenes (they have no channels to turn down).
    var lowChannels: [Int]? {
        guard brightness < 10 else { return nil }
        let full: [Double]
        if let mix, mix.count == 5 {
            // The light's own channels as they are at 10%, turned down from there (never scaled up first,
            // or a mix whose strongest channel is under 255 would come out brighter than 10%).
            full = mix.map { Double($0) }
        } else {
            switch mode {
            case .white(let kelvin):
                // Warm white channel for warm, cool white channel for cool, blended in between.
                let cool = min(1, max(0, Double(kelvin - 2700) / 3800))
                let top = max(cool, 1 - cool)
                // Warmer than the warm-white channel (e.g. 2200K): a touch of red, as WiZ mixes it.
                let red = 255 * 0.4 * min(1, max(0, Double(2700 - kelvin) / 500))
                full = [red, 0, 0, 255 * cool / top, 255 * (1 - cool) / top]
            case .colour(let red, let green, let blue):
                let top = Double(max(red, green, blue, 1))
                full = [Double(red), Double(green), Double(blue)].map { $0 * 255 / top } + [0, 0]
            case .scene:
                return nil
            }
        }
        let share = Double(max(1, brightness)) / 10
        return full.map { value in value > 0 ? max(1, Int((value * share).rounded())) : 0 }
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
        // A WiZ colour bulb Lumen set below 10% reports the dimmer at 10 and the turned-down channels:
        // that's still the same low setting, so it's kept as it was set (and goes back up exactly).
        if let low = fallback.lowChannels, (int("dimming") ?? 10) == 10, (int("sceneId") ?? 0) == 0, pilot["temp"] == nil {
            let read = ["r", "g", "b", "c", "w"].map { int($0) ?? 0 }
            let switchedOff = (pilot["state"] as? Bool) == false && read.allSatisfy { $0 == 0 }
            if switchedOff || zip(read, low).allSatisfy({ abs($0 - $1) <= 2 }) {
                self = fallback
                if let state = pilot["state"] as? Bool { on = state }
                return
            }
        }
        on = (pilot["state"] as? Bool) ?? fallback.on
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

    var short: String {
        switch kind {
        case .needsPermission: "Needs WiZ permission"
        case .keyRejected: "WiZ key not accepted"
        case .refused: "Refused" + (code.map { " (\($0))" } ?? "")
        case .noAnswer: "Didn't respond"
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
    var reachable: Bool
    var signal: Int?
    /// Why the last change didn't work, if it didn't. Cleared when a change works.
    var issue: LightIssue? = nil
    /// Combined with another bulb (e.g. two bulbs in one lamp): that bulb's id. This one then has no tile
    /// of its own and does whatever that one is told.
    var joinedTo: String? = nil

    /// One line for under the light's name.
    var statusLine: String {
        if let issue { return issue.short }
        return reachable ? state.summary : "Not responding"
    }

    var kelvinRange: ClosedRange<Int> { minKelvin...max(minKelvin + 100, maxKelvin) }

    var symbol: String {
        switch kind {
        case .plug: "powerplug.fill"
        case .dimmable: "lightbulb.led.fill"
        case .lamp: "lamp.table.fill"
        default: "lightbulb.fill"
        }
    }
}

struct Room: Codable, Identifiable, Hashable {
    var id: UUID
    var name: String
    var symbol: String
}

/// A saved look for some or all lights, e.g. "Dinner" or "Film night".
struct Mood: Codable, Identifiable, Hashable {
    var id: UUID
    var name: String
    var symbol: String
    /// Light id to how it should look. Lights not listed are left alone.
    var settings: [String: LightState]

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
    func playable(_ changes: [String: LightChange]) -> [String: LightChange] {
        changes.filter { id, change in
            guard case .mode(.scene(let sceneID, _)) = change, let bulb = bulbs.first(where: { $0.id == id }) else { return true }
            return WizScene.find(sceneID)?.works(on: bulb.kind) ?? false
        }
    }

    /// The same lights plus every bulb combined into them, so combined bulbs always move together.
    func withPartners(_ ids: [String]) -> [String] {
        let wanted = Set(ids)
        return ids + bulbs.filter { bulb in bulb.joinedTo.map { wanted.contains($0) } == true && !wanted.contains(bulb.id) }.map(\.id)
    }

    func withPartners(_ changes: [String: LightChange]) -> [String: LightChange] {
        var all = changes
        for bulb in bulbs where all[bulb.id] == nil {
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
    case candle, warm, soft, neutral, daylight, cool

    var id: Self { self }

    var kelvin: Int {
        switch self {
        case .candle: 2200
        case .warm: 2700
        case .soft: 3200
        case .neutral: 4000
        case .daylight: 5000
        case .cool: 6500
        }
    }

    var name: String {
        switch self {
        case .candle: "Candlelight"
        case .warm: "Warm white"
        case .soft: "Soft white"
        case .neutral: "Neutral"
        case .daylight: "Daylight"
        case .cool: "Cool white"
        }
    }

    static func name(for kelvin: Int) -> String {
        let nearest = allCases.min { abs($0.kelvin - kelvin) < abs($1.kelvin - kelvin) } ?? .warm
        return nearest.name
    }
}

enum ColourNamer {
    static func name(red: Int, green: Int, blue: Int) -> String {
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
