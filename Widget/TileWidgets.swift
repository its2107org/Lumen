import AppIntents
import SwiftUI
import WidgetKit

// Apple Home-style tile widgets: big rounded tiles, a tap anywhere on a tile switches it.

struct TilesEntry: TimelineEntry {
    let date: Date
    let tiles: [TileInfo]
}

extension TileLayout {
    init(_ family: WidgetFamily) {
        switch family {
        case .systemSmall: self = .small
        case .systemLarge, .systemExtraLarge: self = .large
        default: self = .medium
        }
    }
}

/// What the widgets read: the saved home (or the sample one in the widget gallery) and Apple Home's lights and plugs.
enum TileSource {
    /// For the widget gallery's previews.
    static let samplePlugs = [HomeTile(id: "sample-plug", name: "Floor lamp", room: "Living room", isPlug: true, isOn: true,
                                       dimmable: false, brightness: 0, withRoom: true)]

    /// Without any taps still shown as asked (how widgets look once those run out).
    static func loadSaved() -> (HomeSetup, [HomeTile]) { (HomeStore.load(), HomeTileStore.load()) }

    static func load(preview: Bool) -> (HomeSetup, [HomeTile]) {
        let home = HomeStore.loadForWidget()
        if home.bulbs.isEmpty && preview { return (WidgetSample.home, samplePlugs) }
        return (home, HomeTileStore.loadForWidget())
    }

}

/// Widgets with nothing to pick: rooms, moods, plugs.
struct FixedTilesProvider: TimelineProvider {
    let make: (HomeSetup, [HomeTile]) -> [TileInfo]

    func placeholder(in context: Context) -> TilesEntry { TilesEntry(date: .now, tiles: make(WidgetSample.home, TileSource.samplePlugs)) }

    func getSnapshot(in context: Context, completion: @escaping (TilesEntry) -> Void) {
        let (home, tiles) = TileSource.load(preview: context.isPreview)
        completion(TilesEntry(date: .now, tiles: make(home, tiles)))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<TilesEntry>) -> Void) {
        let (home, tiles) = TileSource.load(preview: false)
        completion(Timeline(entries: [TilesEntry(date: .now, tiles: make(home, tiles))], policy: .after(WidgetPending.nextRefresh())))
    }
}

struct TilesView: View {
    let entry: TilesEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        switch family {
        case .accessoryCircular, .accessoryRectangular, .accessoryInline:
            AccessoryTileView(tile: entry.tiles.first)
        default:
            TileGrid(tiles: entry.tiles, layout: TileLayout(family))
        }
    }
}

/// Lock Screen: the first picked item, tap to switch.
struct AccessoryTileView: View {
    let tile: TileInfo?
    @Environment(\.widgetFamily) private var family

    var body: some View {
        if let tile {
            switch family {
            case .accessoryInline:
                Label("\(tile.name) \(tile.status.lowercased())", systemImage: tile.symbol)
            case .accessoryCircular:
                TileButton(tile: tile) {
                    ZStack {
                        AccessoryWidgetBackground()
                        Image(systemName: tile.symbol)
                            .font(.title2.weight(.semibold))
                            .opacity(tile.isOn || tile.isMood ? 1 : 0.5)
                    }
                }
                .accessibilityLabel("\(tile.name), \(tile.status)")
            default:
                TileButton(tile: tile) {
                    HStack(spacing: 8) {
                        Image(systemName: tile.symbol).font(.title3.weight(.semibold))
                        VStack(alignment: .leading, spacing: 0) {
                            Text(tile.name).font(.headline).lineLimit(1)
                            Text(tile.isMood ? "Mood" : tile.status)
                                .font(.caption).lineLimit(1).minimumScaleFactor(0.75)
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
        } else {
            Image(systemName: "lightbulb.2")
        }
    }
}

// MARK: - Anything (free for all)

struct AnyTilesProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> TilesEntry {
        TilesEntry(date: .now, tiles: TileInfo.tiles(for: [], home: WidgetSample.home, homeTiles: []))
    }

    func snapshot(for configuration: AnyTilesConfiguration, in context: Context) async -> TilesEntry {
        entry(configuration, preview: context.isPreview)
    }

    func timeline(for configuration: AnyTilesConfiguration, in context: Context) async -> Timeline<TilesEntry> {
        var entries = [entry(configuration, preview: false)]
        // A tap shown as asked: a second entry already lined up for when it runs out (iOS may not redraw the
        // widget that soon if asked), showing the saved state by then.
        if let expiry = WidgetPending.soonestExpiry(), expiry > .now {
            entries.append(entry(configuration, preview: false, at: expiry.addingTimeInterval(0.5), saved: TileSource.loadSaved()))
        }
        return Timeline(entries: entries, policy: .after(WidgetPending.nextRefresh()))
    }

    private func entry(_ configuration: AnyTilesConfiguration, preview: Bool, at date: Date = .now,
                       saved: (HomeSetup, [HomeTile])? = nil) -> TilesEntry {
        let (home, homeTiles) = saved ?? TileSource.load(preview: preview)
        return TilesEntry(date: date, tiles: TileInfo.tiles(for: configuration.items?.map(\.id) ?? [], home: home, homeTiles: homeTiles,
                                                            small: Set(configuration.small?.map(\.id) ?? [])))
    }
}

struct AnythingWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "LumenAnything", intent: AnyTilesConfiguration.self, provider: AnyTilesProvider()) { entry in
            TilesView(entry: entry).containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Pick and mix")
        .description("Any rooms, lights, plugs, moods, brightness and whites rows together. Hold the widget and choose Edit to pick them and set their order.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge, .accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

// MARK: - Rooms, moods, plugs

struct RoomsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "LumenRooms", provider: FixedTilesProvider { TileInfo.rooms(home: $0, homeTiles: $1) }) { entry in
            TilesView(entry: entry).containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Rooms")
        .description("Switch rooms on and off with a tap.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

struct MoodsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "LumenMoods", provider: FixedTilesProvider { home, _ in home.moods.map(TileInfo.mood) }) { entry in
            Group {
                if entry.tiles.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "sparkles").font(.title2).foregroundStyle(.secondary)
                        Text("No moods yet").font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    TilesView(entry: entry)
                }
            }
            .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Moods")
        .description("Set a saved mood with a tap.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

struct PlugsWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "LumenPlugs", provider: FixedTilesProvider { TileInfo.plugs(home: $0, homeTiles: $1) }) { entry in
            Group {
                if entry.tiles.isEmpty {
                    VStack(spacing: 6) {
                        Image(systemName: "powerplug").font(.title2).foregroundStyle(.secondary)
                        Text("No plugs yet").font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    TilesView(entry: entry)
                }
            }
            .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Plugs")
        .description("Switch your plugs on and off.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

// MARK: - Lights and moods (picked lights, then moods)

struct LightsWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "LumenLights", intent: LightsWidgetConfiguration.self, provider: LightsProvider()) { entry in
            LightsWidgetEntryView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Lights and moods")
        .description("Each light with an on/off tap, then your moods.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

struct LightsWidgetEntryView: View {
    let entry: LightsEntry
    @Environment(\.widgetFamily) private var family

    var body: some View {
        let layout = TileLayout(family)
        let lights = TileInfo.lights(home: entry.home, picked: entry.picked, homeTiles: entry.homeTiles)
        let moods = entry.home.moods.map(TileInfo.mood)
        // Moods get the bottom row when there's more than fits (none in a small one unless there are no lights).
        let moodSlots = lights.count + moods.count <= layout.capacity ? moods.count
            : layout == .small ? (lights.isEmpty ? 2 : 0) : min(2, moods.count)
        TileGrid(tiles: Array(lights.prefix(layout.capacity - moodSlots)) + Array(moods.prefix(moodSlots)), layout: layout)
    }
}

// MARK: - A room and its lights

struct RoomLightsProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> TilesEntry {
        TilesEntry(date: .now, tiles: TileInfo.roomAndLights(WidgetSample.home.rooms.first?.id.uuidString, home: WidgetSample.home,
                                                             homeTiles: TileSource.samplePlugs))
    }

    func snapshot(for configuration: RoomLightsConfiguration, in context: Context) async -> TilesEntry {
        entry(configuration, preview: context.isPreview)
    }

    func timeline(for configuration: RoomLightsConfiguration, in context: Context) async -> Timeline<TilesEntry> {
        Timeline(entries: [entry(configuration, preview: false)], policy: .after(WidgetPending.nextRefresh()))
    }

    private func entry(_ configuration: RoomLightsConfiguration, preview: Bool) -> TilesEntry {
        let (home, homeTiles) = TileSource.load(preview: preview)
        // No room picked yet: the first room (All lights shows every light).
        let roomID = configuration.room?.id ?? home.rooms.first?.id.uuidString
        return TilesEntry(date: .now, tiles: TileInfo.roomAndLights(roomID, home: home, homeTiles: homeTiles))
    }
}

struct RoomLightsWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "LumenRoomLights", intent: RoomLightsConfiguration.self, provider: RoomLightsProvider()) { entry in
            TilesView(entry: entry).containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("A room and its lights")
        .description("The whole room as one tile, then each light in it.")
        .supportedFamilies([.systemMedium, .systemLarge])
    }
}

// MARK: - A room (or picked lights) with big dimmer buttons

struct TileDimmerEntry: TimelineEntry {
    let date: Date
    let tile: TileInfo?
}

struct TileDimmerProvider: AppIntentTimelineProvider {
    func placeholder(in context: Context) -> TileDimmerEntry {
        TileDimmerEntry(date: .now, tile: TileInfo.rooms(home: WidgetSample.home, homeTiles: []).first)
    }

    func snapshot(for configuration: RoomWidgetConfiguration, in context: Context) async -> TileDimmerEntry {
        entry(configuration, preview: context.isPreview)
    }

    func timeline(for configuration: RoomWidgetConfiguration, in context: Context) async -> Timeline<TileDimmerEntry> {
        Timeline(entries: [entry(configuration, preview: false)], policy: .after(WidgetPending.nextRefresh()))
    }

    private func entry(_ configuration: RoomWidgetConfiguration, preview: Bool) -> TileDimmerEntry {
        let (home, homeTiles) = TileSource.load(preview: preview)
        let target = WidgetTarget(room: configuration.room, lights: configuration.lights)
        if home.bulbs.isEmpty && homeTiles.isEmpty { return TileDimmerEntry(date: .now, tile: nil) }
        if let lights = configuration.lights, lights.count == 1, let bulb = home.bulbs.first(where: { $0.id == lights[0].id }) {
            return TileDimmerEntry(date: .now, tile: TileInfo.light(bulb, home: home))
        }
        return TileDimmerEntry(date: .now, tile: TileInfo.room(target.id, name: target.name, symbol: target.symbol, home: home, homeTiles: homeTiles))
    }
}

struct TileDimmerWidget: Widget {
    var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: "LumenTileDimmer", intent: RoomWidgetConfiguration.self, provider: TileDimmerProvider()) { entry in
            Group {
                if let tile = entry.tile {
                    TileDimmerFamilyView(tile: tile)
                } else {
                    Text("Open Lumen to find your lights").font(.caption).foregroundStyle(.secondary)
                }
            }
            .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Switch and dimmer")
        .description("A room or lights, with big Brighter and Dimmer buttons.")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

private struct TileDimmerFamilyView: View {
    let tile: TileInfo
    @Environment(\.widgetFamily) private var family

    var body: some View { TileWithDimmer(tile: tile, layout: TileLayout(family)) }
}

// MARK: - Control Centre: one light, plug or room

struct ItemControlConfiguration: ControlConfigurationIntent {
    static let title: LocalizedStringResource = "Light or plug"
    static let isDiscoverable = false

    @Parameter(title: "Light, plug or room", optionsProvider: SwitchableItems())
    var item: WidgetItemEntity?

    init() {}
}

struct ItemControlValue {
    var isOn: Bool
    var item: WidgetItemEntity?
}

struct ItemControlProvider: AppIntentControlValueProvider {
    func previewValue(configuration: ItemControlConfiguration) -> ItemControlValue {
        ItemControlValue(isOn: true, item: configuration.item)
    }

    func currentValue(configuration: ItemControlConfiguration) async throws -> ItemControlValue {
        guard let item = configuration.item else { return ItemControlValue(isOn: false, item: nil) }
        let home = HomeStore.loadForWidget()
        let tile = TileInfo.tiles(for: [item.id], home: home, homeTiles: HomeTileStore.loadForWidget()).first
        return ItemControlValue(isOn: tile?.isOn ?? false, item: item)
    }
}

struct ItemToggleControl: ControlWidget {
    var body: some ControlWidgetConfiguration {
        AppIntentControlConfiguration(kind: "LumenItemControl", provider: ItemControlProvider()) { value in
            ControlWidgetToggle(value.item?.name ?? "Light", isOn: value.isOn, action: SetItemPowerIntent(item: value.item)) { isOn in
                Label(isOn ? "On" : "Off", systemImage: value.item?.symbol ?? (isOn ? "lightbulb.fill" : "lightbulb"))
            }
            .tint(.orange)
        }
        .displayName("Light or plug")
        .description("Switch one light, plug or room on or off.")
        .promptsForUserConfiguration()
    }
}
