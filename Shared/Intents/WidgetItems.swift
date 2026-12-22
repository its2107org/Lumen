import AppIntents
import Foundation

/// Anything a widget can show as a tile: a room (or all lights), one light, an Apple Home light or plug,
/// or a mood. Ids: "room:<id>", "light:<id>", "home:<id>", "mood:<id>".
struct WidgetItemEntity: AppEntity, Identifiable {
    let id: String
    let name: String
    let kindLabel: String
    let symbol: String

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "Light, room, plug or mood"
    static let defaultQuery = WidgetItemQuery()

    var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(name)", subtitle: "\(kindLabel)", image: .init(systemName: symbol))
    }

    static func all() -> [WidgetItemEntity] {
        let home = HomeStore.load()
        var items: [WidgetItemEntity] = [WidgetItemEntity(id: "room:" + RoomEntity.everywhereID, name: "All lights", kindLabel: "Room", symbol: "house.fill")]
        let homeTiles = HomeTileStore.load()
        let homeRooms = Set(homeTiles.map { $0.room.lowercased() })
        for room in home.rooms where home.bulbs.contains(where: { $0.roomID == room.id }) || homeRooms.contains(room.name.lowercased()) {
            items.append(WidgetItemEntity(id: "room:" + room.id.uuidString, name: room.name, kindLabel: "Room", symbol: room.symbol))
        }
        func roomName(_ bulb: Bulb) -> String { home.room(bulb.roomID)?.name ?? "No room" }
        for bulb in home.shownBulbs.sorted(by: { (roomName($0), $0.name) < (roomName($1), $1.name) }) {
            items.append(WidgetItemEntity(id: "light:" + bulb.id, name: bulb.name,
                                          kindLabel: (bulb.kind == .plug ? "Plug · " : bulb.kind == .unknown ? "Device · " : "Light · ") + roomName(bulb), symbol: bulb.symbol))
        }
        for tile in homeTiles {
            items.append(WidgetItemEntity(id: "home:" + tile.id, name: tile.name,
                                          kindLabel: (tile.isPlug ? "Plug · " : "Light · ") + tile.room,
                                          symbol: tile.isPlug ? "powerplug.fill" : "lightbulb.fill"))
        }
        for mood in home.moods {
            items.append(WidgetItemEntity(id: "mood:" + mood.id.uuidString, name: mood.name, kindLabel: "Mood", symbol: mood.symbol))
        }
        // Brightness and whites rows (Pick and mix), for all lights, each room and each light.
        var targets: [(String, String)] = [(RoomEntity.everywhereID, "All lights")]
        for room in home.rooms where home.bulbs.contains(where: { $0.roomID == room.id && $0.kind.hasBrightness }) {
            targets.append((room.id.uuidString, room.name))
        }
        for bulb in home.shownBulbs where bulb.kind.hasBrightness {
            targets.append((LightControl.lightsPrefix + bulb.id, bulb.name))
        }
        for (id, name) in targets {
            items.append(WidgetItemEntity(id: "dim:" + id, name: name + " brightness", kindLabel: "Brightness row", symbol: "sun.max.fill"))
        }
        // Whites only where a light can change its white.
        var whiteTargets: [(String, String)] = [(RoomEntity.everywhereID, "All lights")]
        for room in home.rooms where home.bulbs.contains(where: { $0.roomID == room.id && $0.kind.hasWhiteTuning }) {
            whiteTargets.append((room.id.uuidString, room.name))
        }
        for bulb in home.shownBulbs where bulb.kind.hasWhiteTuning {
            whiteTargets.append((LightControl.lightsPrefix + bulb.id, bulb.name))
        }
        for (id, name) in whiteTargets {
            items.append(WidgetItemEntity(id: "white:" + id, name: name + " colours", kindLabel: "Colour row", symbol: "paintpalette.fill"))
        }
        // A tile that opens the app (Pick and mix; a Control Centre switch ignores it).
        items.append(WidgetItemEntity(id: "app:open", name: "Open Lumen", kindLabel: "App", symbol: "arrow.up.forward.app"))
        return items
    }
}

/// Only what can be switched on and off (for a Control Centre switch: not a brightness row or Open Lumen).
struct SwitchableItems: DynamicOptionsProvider {
    func results() async throws -> [WidgetItemEntity] {
        WidgetItemEntity.all().filter { item in ["room:", "light:", "home:", "mood:"].contains { item.id.hasPrefix($0) } }
    }
}

struct WidgetItemQuery: EntityStringQuery {
    func entities(for identifiers: [String]) async throws -> [WidgetItemEntity] {
        let all = WidgetItemEntity.all()
        return identifiers.compactMap { id in all.first { $0.id == id } }
    }

    func entities(matching string: String) async throws -> [WidgetItemEntity] {
        let query = string.lowercased()
        return WidgetItemEntity.all().filter { $0.name.lowercased().contains(query) || $0.kindLabel.lowercased().contains(query) }
    }

    func suggestedEntities() async throws -> [WidgetItemEntity] { WidgetItemEntity.all() }
}

/// "Anything" widget: pick any mix, in order.
struct AnyTilesConfiguration: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "Lights, rooms, plugs and moods"
    static let description = IntentDescription("Pick anything, in the order to show it. Leave empty for your rooms and moods.")

    @Parameter(title: "Show", description: "Rooms, lights, plugs and moods, in order.")
    var items: [WidgetItemEntity]?

    @Parameter(title: "Small", description: "Which of them show as small tiles (a quarter of a row) so more fit.")
    var small: [WidgetItemEntity]?

    init() {}
}

/// A room and its lights, one tile each.
struct RoomLightsConfiguration: WidgetConfigurationIntent {
    static let title: LocalizedStringResource = "A room and its lights"
    static let description = IntentDescription("The room as one tile, then each of its lights.")

    @Parameter(title: "Room")
    var room: RoomEntity?

    init() {}
}

/// Switches an Apple Home light or plug from a widget (the app does it, in the background).
struct WidgetToggleHomeIntent: LiveActivityIntent {
    static let title: LocalizedStringResource = "Switch Light or Plug"
    static let isDiscoverable = false

    @Parameter(title: "ID")
    var homeID: String

    /// No longer used (the direction is decided when tapped); kept so widgets saved by the last version still open.
    @Parameter(title: "On")
    var on: Bool?

    init() {}
    init(homeID: String) { self.homeID = homeID }

    func perform() async throws -> some IntentResult {
        // Shown switched at once (from what the widget shows); Apple Home is told just after.
        let homeID = homeID
        await WidgetPending.tap {
            guard let tile = HomeTileStore.loadForWidget().first(where: { $0.id == homeID }) else {
                return ([:], { await Self.switchPower(homeID) })
            }
            let on = !tile.isOn
            return (["home:" + homeID: (on, nil)], { await Self.switchPower(homeID, to: on) })
        }
        return .result()
    }

    // Let one tap finish writing before the next one reads the light.
    private static let queue = SerialRunner()

    static func switchPower(_ id: String, to value: Bool? = nil) async {
        #if LUMEN_APP
        await queue.run {
            let hub = await HomeHub.shared
            await hub.ensureReady()
            let on: Bool
            var sentBefore: Int?
            if let value {
                on = value
            } else {
                // Read now; if Apple Home can't say, go by what Lumen last knew.
                sentBefore = await hub.actionCount(id)
                let read = await hub.powerNow(id)
                let known = await MainActor.run { hub.light(id)?.isOn }
                guard let current = read ?? known else { return }
                on = !current
            }
            // Checked and sent together: if Lumen changed it while it was being read (All off from the
            // app), that newer change stands.
            let looked = sentBefore
            let tapped = LightControl.tappedAt, deadline = LightControl.sendBy
            let sent = await MainActor.run { () -> Bool in
                if let looked, hub.actionCount(id) != looked { return false }
                // A widget tap gives way to a change made after it in the app, and isn't sent once its time is up.
                if let tapped, hub.changedOutside(id, since: tapped) { return false }
                if let deadline, Date() >= deadline { return false }
                hub.setPower(id, on: on)
                return true
            }
            guard sent else { return }
            HomeTileStore.setOn(id, on)
            HomeStore.refreshSystemSurfaces()
            await hub.waitForWrites()
            await hub.flushWidgetCache(force: true)
        }
        #endif
    }
}

/// Control Centre: switches one light, plug or room (a mood is set when switched on).
struct SetItemPowerIntent: SetValueIntent, LiveActivityIntent {
    static let title: LocalizedStringResource = "Switch Light or Plug"
    static let isDiscoverable = false

    @Parameter(title: "Light, plug or room", optionsProvider: SwitchableItems())
    var item: WidgetItemEntity?

    @Parameter(title: "On")
    var value: Bool

    init() {}
    init(item: WidgetItemEntity?) { self.item = item }

    func perform() async throws -> some IntentResult {
        guard let item else { return .result() }
        let parts = item.id.split(separator: ":", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return .result() }
        switch parts[0] {
        case "room":
            await LightControl.setRoom(parts[1], .power(value))
        case "light":
            await LightControl.setRoom(LightControl.lightsPrefix + parts[1], .power(value))
        case "home":
            // (Stamped as asked for now, like the other outside changes.)
            await LightControl.$touchedAt.withValue(Date()) { await WidgetToggleHomeIntent.switchPower(parts[1], to: value) }
        case "mood":
            if value { await LightControl.applyMood(parts[1]) }
        default:
            break
        }
        return .result()
    }
}
