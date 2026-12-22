import AppIntents
import Foundation

// These actions run inside the Lumen app itself (in the background), which is where permission to
// reach lights on the home Wi-Fi lives. That's why they're marked as live-activity actions.

struct ToggleRoomIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Toggle Lights"
    static let description = IntentDescription("Switches a room's lights on if they're off, or off if any are on.")

    @Parameter(title: "Room")
    var room: RoomEntity

    init() {}
    init(room: RoomEntity) { self.room = room }

    static var parameterSummary: some ParameterSummary { Summary("Toggle \(\.$room)") }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let (on, report) = await LightControl.toggleRoom(room.id)
        return .result(dialog: "\(report.sentence(room.name, done: on ? "on" : "off"))")
    }
}

struct TurnOnIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Turn On Lights"
    static let description = IntentDescription("Switches a room's lights on, just as they were.")

    @Parameter(title: "Room")
    var room: RoomEntity

    init() {}

    static var parameterSummary: some ParameterSummary { Summary("Turn on \(\.$room)") }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let report = await LightControl.setRoom(room.id, .power(true))
        return .result(dialog: "\(report.sentence(room.name, done: "on"))")
    }
}

struct TurnOffIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Turn Off Lights"
    static let description = IntentDescription("Switches a room's lights off.")

    @Parameter(title: "Room")
    var room: RoomEntity

    init() {}

    static var parameterSummary: some ParameterSummary { Summary("Turn off \(\.$room)") }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let report = await LightControl.setRoom(room.id, .power(false))
        return .result(dialog: "\(report.sentence(room.name, done: "off"))")
    }
}

struct AllOffIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "All Lights Off"
    static let description = IntentDescription("Switches every light off.")

    init() {}

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let report = await LightControl.setRoom(RoomEntity.everywhereID, .power(false))
        return .result(dialog: "\(report.sentence("All lights", done: "off"))")
    }
}

struct SetBrightnessIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Set Brightness"
    static let description = IntentDescription("Sets how bright a room's lights are, from 1 to 100 per cent.")

    @Parameter(title: "Room")
    var room: RoomEntity

    @Parameter(title: "Brightness", default: 50, inclusiveRange: (1, 100))
    var brightness: Int

    init() {}

    static var parameterSummary: some ParameterSummary { Summary("Set \(\.$room) to \(\.$brightness)%") }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let report = await LightControl.setRoom(room.id, .brightness(brightness))
        return .result(dialog: "\(report.sentence(room.name, done: "at \(brightness)%"))")
    }
}

struct SetColourIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Set Colour"
    static let description = IntentDescription("Sets a room's lights to a colour or a shade of white.")

    @Parameter(title: "Colour")
    var colour: ColourChoice

    @Parameter(title: "Room")
    var room: RoomEntity

    init() {}

    static var parameterSummary: some ParameterSummary { Summary("Set \(\.$room) to \(\.$colour)") }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let report = await LightControl.setRoom(room.id, .mode(colour.mode))
        return .result(dialog: "\(report.sentence(room.name, done: "set"))")
    }
}

struct SetSceneIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Play Scene"
    static let description = IntentDescription("Plays one of the lights' built-in scenes, such as Fireplace or Ocean.")

    @Parameter(title: "Scene")
    var scene: SceneChoice

    @Parameter(title: "Room")
    var room: RoomEntity

    init() {}

    static var parameterSummary: some ParameterSummary { Summary("Play \(\.$scene) in \(\.$room)") }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let report = await LightControl.setRoom(room.id, .mode(.scene(id: scene.sceneID, speed: 100)))
        return .result(dialog: "\(report.sentence(room.name, done: "set"))")
    }
}

struct ApplyMoodIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Set Mood"
    static let description = IntentDescription("Sets your lights to one of your saved moods.")

    @Parameter(title: "Mood")
    var mood: MoodEntity

    init() {}
    init(mood: MoodEntity) { self.mood = mood }

    static var parameterSummary: some ParameterSummary { Summary("Set \(\.$mood)") }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let report = await LightControl.applyMood(mood.id)
        return .result(dialog: "\(report.sentence(mood.name, done: "set"))")
    }
}

// MARK: - Control Centre

/// The on/off switch behind the Control Centre room control.
struct SetRoomPowerIntent: SetValueIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Switch Room"
    static let description = IntentDescription("Switches a room's lights on or off.")
    static let isDiscoverable = false

    @Parameter(title: "Room")
    var room: RoomEntity?

    @Parameter(title: "On")
    var value: Bool

    init() {}
    init(room: RoomEntity?) { self.room = room }

    func perform() async throws -> some IntentResult {
        // A Control Centre tap: like a widget's, a light changed after it (in the app) is left to that change.
        await LightControl.setRoom(room?.id ?? RoomEntity.everywhereID, .power(value), tappedAt: Date())
        return .result()
    }
}

struct RoomControlConfiguration: ControlConfigurationIntent {
    static let title: LocalizedStringResource = "Room"
    static let isDiscoverable = false

    @Parameter(title: "Room")
    var room: RoomEntity?

    init() {}
}

struct MoodControlConfiguration: ControlConfigurationIntent {
    static let title: LocalizedStringResource = "Mood"
    static let isDiscoverable = false

    @Parameter(title: "Mood")
    var mood: MoodEntity?

    init() {}
}

/// Used by the Control Centre mood button.
struct RunMoodIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Run Mood"
    static let isDiscoverable = false

    @Parameter(title: "Mood")
    var mood: MoodEntity?

    init() {}
    init(mood: MoodEntity?) { self.mood = mood }

    func perform() async throws -> some IntentResult {
        if let mood { await LightControl.applyMood(mood.id, tappedAt: Date()) }
        return .result()
    }
}

/// Used by the Lock Screen and Home Screen room widgets.
struct RoomWidgetConfiguration: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Room"
    static let description = IntentDescription("Choose a room, or particular lights, for this widget to switch.")

    @Parameter(title: "Room")
    var room: RoomEntity?

    @Parameter(title: "Lights", description: "Pick particular lights, or leave empty to use the whole room.")
    var lights: [LightEntity]?

    init() {}
}

struct LightsWidgetConfiguration: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Lights and moods"
    static let description = IntentDescription("Choose which lights this widget shows, or leave empty for all of them.")

    @Parameter(title: "Lights", description: "Pick lights in the order to show them, or leave empty for all, room by room.")
    var lights: [LightEntity]?

    init() {}
}

/// Used by widget buttons: toggles a room without opening the app.
struct WidgetToggleRoomIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Toggle Room"
    static let isDiscoverable = false

    @Parameter(title: "Room ID")
    var roomID: String

    init() {}
    init(roomID: String) { self.roomID = roomID }

    func perform() async throws -> some IntentResult {
        // The widget shows the new state at once; the lights are switched just after (shown back as they
        // really are if one doesn't take it).
        let roomID = roomID
        await WidgetPending.tap {
            let (turnOn, looks) = LightControl.plannedToggle(roomID)
            return (looks, { await LightControl.toggleRoom(roomID, decided: turnOn) })
        }
        return .result()
    }
}

/// Used by widget buttons: sets a mood without opening the app.
struct WidgetMoodIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Set Mood"
    static let isDiscoverable = false

    @Parameter(title: "Mood ID")
    var moodID: String

    init() {}
    init(moodID: String) { self.moodID = moodID }

    func perform() async throws -> some IntentResult {
        let moodID = moodID, tapped = Date()
        await WidgetPending.tap {
            (LightControl.plannedMood(moodID), { await LightControl.applyMood(moodID, tappedAt: tapped) })
        }
        return .result()
    }
}

// MARK: - Dimmer widget and Control Centre brightness and colour

/// Used by the dimmer widget's level bar: sets a room to one brightness.
struct WidgetBrightnessIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Set Room Brightness"
    static let isDiscoverable = false

    @Parameter(title: "Room ID")
    var roomID: String

    @Parameter(title: "Brightness")
    var level: Int

    init() {}
    init(roomID: String, level: Int) {
        self.roomID = roomID
        self.level = level
    }

    func perform() async throws -> some IntentResult {
        let roomID = roomID, level = level, tapped = Date()
        await WidgetPending.tap {
            (LightControl.plannedBrightness(roomID, level), { await LightControl.setRoom(roomID, .brightness(level), tappedAt: tapped) })
        }
        return .result()
    }
}

/// Used by the dimmer widget's minus and plus buttons.
struct WidgetStepBrightnessIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Brighter or Dimmer"
    static let isDiscoverable = false

    @Parameter(title: "Room ID")
    var roomID: String

    @Parameter(title: "Step")
    var step: Int

    init() {}
    init(roomID: String, step: Int) {
        self.roomID = roomID
        self.step = step
    }

    func perform() async throws -> some IntentResult {
        // Shown at once (a quick second tap steps on from the first); the lights follow just after.
        let roomID = roomID, step = step
        await WidgetPending.tap { LightControl.plannedStep(roomID, by: step) }
        return .result()
    }
}

/// Used by the dimmer widget's colour swatches. A kelvin above zero means a shade of white.
struct WidgetColourIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Set Room Colour"
    static let isDiscoverable = false

    @Parameter(title: "Room ID")
    var roomID: String

    @Parameter(title: "White temperature")
    var kelvin: Int

    @Parameter(title: "Red")
    var red: Int

    @Parameter(title: "Green")
    var green: Int

    @Parameter(title: "Blue")
    var blue: Int

    init() {}
    init(roomID: String, kelvin: Int, red: Int, green: Int, blue: Int) {
        self.roomID = roomID
        self.kelvin = kelvin
        self.red = red
        self.green = green
        self.blue = blue
    }

    func perform() async throws -> some IntentResult {
        let mode: LightMode = kelvin > 0 ? .white(kelvin: kelvin) : .colour(red: red, green: green, blue: blue)
        // Shown on at once; the lights are sent the look just after.
        let roomID = roomID, tapped = Date()
        await WidgetPending.tap {
            (LightControl.plannedBrightness(roomID, nil), { await LightControl.setRoom(roomID, .mode(mode), tappedAt: tapped) })
        }
        return .result()
    }
}

/// Used by the dimmer widget to choose its room.
struct DimmerWidgetConfiguration: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Room"
    static let description = IntentDescription("Choose a room, or particular lights, for this widget to dim and colour.")

    @Parameter(title: "Room")
    var room: RoomEntity?

    @Parameter(title: "Lights", description: "Pick particular lights, or leave empty to use the whole room.")
    var lights: [LightEntity]?

    init() {}
}

/// Control Centre: brighter or dimmer buttons for a room.
struct ControlStepBrightnessIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Brighter or Dimmer"
    static let isDiscoverable = false

    @Parameter(title: "Room")
    var room: RoomEntity?

    @Parameter(title: "Step")
    var step: Int

    init() {}
    init(room: RoomEntity?, step: Int) {
        self.room = room
        self.step = step
    }

    func perform() async throws -> some IntentResult {
        let roomID = room?.id ?? RoomEntity.everywhereID, step = step
        await WidgetPending.tap { LightControl.plannedStep(roomID, by: step) }
        return .result()
    }
}

struct ColourControlConfiguration: ControlConfigurationIntent {
    static let title: LocalizedStringResource = "Room colour"
    static let isDiscoverable = false

    @Parameter(title: "Room")
    var room: RoomEntity?

    @Parameter(title: "Colour")
    var colour: ColourChoice?

    init() {}
}

/// Control Centre: sets a room to a chosen colour.
struct ControlColourIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Set Room Colour"
    static let isDiscoverable = false

    @Parameter(title: "Room")
    var room: RoomEntity?

    @Parameter(title: "Colour")
    var colour: ColourChoice?

    init() {}
    init(room: RoomEntity?, colour: ColourChoice?) {
        self.room = room
        self.colour = colour
    }

    func perform() async throws -> some IntentResult {
        await LightControl.setRoom(room?.id ?? RoomEntity.everywhereID, .mode((colour ?? .warmWhite).mode), tappedAt: Date())
        return .result()
    }
}

/// Opens Lumen (a Control Centre, Lock Screen or Action button button).
struct OpenLumenIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Lumen"
    static let description = IntentDescription("Opens Lumen.")
    static let openAppWhenRun = true

    init() {}

    func perform() async throws -> some IntentResult { .result() }
}
