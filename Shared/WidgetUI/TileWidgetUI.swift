import AppIntents
import SwiftUI

// Apple Home-style widget tiles: one big rounded tile per room, light, plug or mood. A tap anywhere on a
// tile switches it (or sets the mood). Lit tiles turn bright, with the light's own colour in the icon.
// Shared with the app so the build checks can take pictures of them.

struct TileInfo: Identifiable {
    enum Action {
        case room(String)
        case home(String)
        case mood(String)
        case openApp
        /// A row of brightness levels, or of whites, for a room, all lights or one light.
        case levels(String)
        case whites(String)
    }

    let id: String
    let name: String
    let symbol: String
    let isOn: Bool
    let status: String
    let colors: [Color]
    let action: Action
    var isMood = false
    var isApp = false
    /// Shown as a small tile (a quarter of a row: icon and a short name).
    var small = false
    /// A brightness or whites row: takes a whole row of the widget.
    var isControl: Bool { if case .levels = action { true } else if case .whites = action { true } else { false } }
    /// For a whites row: the white the lights are at now, or the deep amber (to mark it), and whether
    /// any of its lights do colour (the deep ambers are offered only then).
    var kelvin: Int?
    var shade: String?
    var hasColour = true
    /// For rooms and lights: what the brightness buttons act on.
    var roomID: String?
    var brightness = 0

    // MARK: Building tiles

    static func room(_ roomID: String, name: String, symbol: String, home: HomeSetup, homeTiles: [HomeTile]) -> TileInfo {
        let info = RoomInfo.make(roomID: roomID, name: name, symbol: symbol, home: home, homeTiles: homeTiles)
        let ids = Set(LightControl.ids(forRoom: roomID, in: home))
        let bulbs = home.bulbs.filter { ids.contains($0.id) && $0.joinedTo == nil }
        // Apple Home lights and plugs shown in this room count too (as in the app).
        // Apple Home lights and plugs that switch with it count too (for All lights: every one that All off reaches).
        let extra: [HomeTile] = roomID.hasPrefix(LightControl.lightsPrefix) ? []
            : roomID == RoomEntity.everywhereID ? homeTiles.filter(\.withRoom)
            : homeTiles.filter { $0.withRoom && $0.room.lowercased() == name.lowercased() }
        let onCount = bulbs.filter(\.state.on).count + extra.filter(\.isOn).count
        let total = bulbs.count + extra.count
        let status: String
        if onCount == 0 {
            status = "Off"
        } else if total > 1 && onCount < total {
            status = "\(onCount) of \(total) on"
        } else {
            // A percentage only where something lit dims (not a plug on its own).
            let levels = bulbs.filter { $0.state.on && $0.kind.hasBrightness }.map(\.state.brightness)
                + extra.filter { $0.isOn && $0.dimmable }.map(\.brightness)
            status = levels.isEmpty ? "On" : "On · \(levels.reduce(0, +) / levels.count)%"
        }
        return TileInfo(id: "room:" + roomID, name: name, symbol: symbol, isOn: onCount > 0, status: status,
                        colors: info.colors, action: .room(roomID), roomID: roomID, brightness: info.brightness)
    }

    static func light(_ bulb: Bulb, home: HomeSetup) -> TileInfo {
        let target = LightControl.lightsPrefix + bulb.id
        // Shown as it last was while it's being reconnected; after a minute of no answers, as not responding.
        let on = bulb.state.on && !bulb.longMissing
        let status: String
        if bulb.longMissing {
            status = "Not responding"
        } else if !bulb.state.on {
            status = "Off"
        } else {
            status = bulb.kind.hasBrightness ? "\(bulb.state.brightness)%" : "On"
        }
        return TileInfo(id: "light:" + bulb.id, name: bulb.name, symbol: bulb.symbol, isOn: on, status: status,
                        colors: on ? bulb.state.displayColors : [], action: .room(target), roomID: target, brightness: bulb.state.brightness)
    }

    static func home(_ tile: HomeTile) -> TileInfo {
        TileInfo(id: "home:" + tile.id, name: tile.name, symbol: tile.isPlug ? "powerplug.fill" : "lightbulb.fill", isOn: tile.isOn,
                 status: tile.isOn ? (tile.dimmable ? "\(tile.brightness)%" : "On") : "Off",
                 colors: tile.isOn ? [Color(red: 1, green: 0.8, blue: 0.35)] : [], action: .home(tile.id))
    }

    static func mood(_ mood: Mood) -> TileInfo {
        TileInfo(id: "mood:" + mood.id.uuidString, name: mood.name, symbol: mood.symbol, isOn: false, status: "Mood",
                 colors: mood.previewColors, action: .mood(mood.id.uuidString), isMood: true)
    }

    /// Tiles for picked items ("room:…", "light:…", "home:…", "mood:…"), in order. None picked: rooms, then moods.
    static func tiles(for items: [String], home: HomeSetup, homeTiles: [HomeTile], small: Set<String> = []) -> [TileInfo] {
        if items.isEmpty { return rooms(home: home, homeTiles: homeTiles) + home.moods.map(mood) }
        return items.compactMap { item -> TileInfo? in
            guard var tile = tile(for: item, home: home, homeTiles: homeTiles) else { return nil }
            tile.small = small.contains(item) && !tile.isControl
            return tile
        }
    }

    private static func tile(for item: String, home: HomeSetup, homeTiles: [HomeTile]) -> TileInfo? {
        do {
            let parts = item.split(separator: ":", maxSplits: 1).map(String.init)
            guard parts.count == 2 else { return nil }
            let id = parts[1]
            switch parts[0] {
            case "room":
                if id == RoomEntity.everywhereID {
                    return room(id, name: "All lights", symbol: "house.fill", home: home, homeTiles: homeTiles)
                }
                guard let found = home.rooms.first(where: { $0.id.uuidString == id }) else { return nil }
                return room(id, name: found.name, symbol: found.symbol, home: home, homeTiles: homeTiles)
            case "light":
                return home.bulbs.first { $0.id == id }.map { light($0, home: home) }
            case "home":
                return homeTiles.first { $0.id == id }.map(Self.home)
            case "mood":
                return home.moods.first { $0.id.uuidString == id }.map(mood)
            case "dim", "white":
                guard let found = target(id, home: home, homeTiles: homeTiles) else { return nil }
                let (name, info) = found
                var kelvin: Int?
                var shade: String?
                switch info.mode {
                case .white(let k)?: kelvin = k
                case .colour(let r, let g, let b)?: shade = WhitePreset.deepWarm.first { $0.red == r && $0.green == g && $0.blue == b }?.name
                default: break
                }
                return TileInfo(id: item, name: name, symbol: parts[0] == "dim" ? "sun.max.fill" : "thermometer.sun.fill",
                                isOn: info.isOn, status: info.isOn ? "\(info.brightness)%" : "Off", colors: info.colors,
                                action: parts[0] == "dim" ? .levels(id) : .whites(id), kelvin: kelvin, shade: shade,
                                hasColour: info.hasColour, roomID: id,
                                brightness: info.isOn ? info.brightness : 0)
            case "app":
                return TileInfo(id: "app:open", name: "Lumen", symbol: "arrow.up.forward.app", isOn: false, status: "Open",
                                colors: [.orange, .yellow], action: .openApp, isApp: true)
            default:
                return nil
            }
        }
    }

    /// A brightness or whites row's target (all lights, a room, or "lights:<id>"), with how it is now.
    static func target(_ id: String, home: HomeSetup, homeTiles: [HomeTile]) -> (String, RoomInfo)? {
        if id == RoomEntity.everywhereID {
            return ("All lights", RoomInfo.make(roomID: id, name: "All lights", symbol: "house.fill", home: home, homeTiles: homeTiles))
        }
        if id.hasPrefix(LightControl.lightsPrefix) {
            let bulbID = String(id.dropFirst(LightControl.lightsPrefix.count))
            guard let bulb = home.bulbs.first(where: { $0.id == bulbID }) else { return nil }
            return (bulb.name, RoomInfo.make(roomID: id, name: bulb.name, symbol: bulb.symbol, home: home))
        }
        guard let room = home.rooms.first(where: { $0.id.uuidString == id }) else { return nil }
        return (room.name, RoomInfo.make(roomID: id, name: room.name, symbol: room.symbol, home: home, homeTiles: homeTiles))
    }

    /// Rooms with lights in them: Lumen's own, or only Apple Home lights and plugs of the same room name.
    static func rooms(home: HomeSetup, homeTiles: [HomeTile]) -> [TileInfo] {
        let names = Set(homeTiles.map { $0.room.lowercased() })
        return home.rooms.filter { room in home.bulbs.contains { $0.roomID == room.id } || names.contains(room.name.lowercased()) }
            .map { found in room(found.id.uuidString, name: found.name, symbol: found.symbol, home: home, homeTiles: homeTiles) }
    }

    /// Every light, room by room (or the picked ones, in order). Apple Home lights follow, then plugs.
    static func lights(home: HomeSetup, picked: [String], homeTiles: [HomeTile]) -> [TileInfo] {
        LightsWidgetView.lights(in: home, picked: picked).compactMap { info in
            let id = String(info.id.dropFirst(LightControl.lightsPrefix.count))
            return home.bulbs.first { $0.id == id }.map { light($0, home: home) }
        } + (picked.isEmpty ? homeTiles.filter { !$0.isPlug }.map(Self.home) : [])
    }

    static func plugs(home: HomeSetup, homeTiles: [HomeTile]) -> [TileInfo] {
        home.shownBulbs.filter { $0.kind.switchOnly }.map { light($0, home: home) } + homeTiles.filter(\.isPlug).map(Self.home)
    }

    /// A room as one tile, then each of its lights and plugs.
    static func roomAndLights(_ roomID: String?, home: HomeSetup, homeTiles: [HomeTile]) -> [TileInfo] {
        if roomID == RoomEntity.everywhereID {
            return [room(RoomEntity.everywhereID, name: "All lights", symbol: "house.fill", home: home, homeTiles: homeTiles)]
                + lights(home: home, picked: [], homeTiles: homeTiles)
        }
        guard let roomID, let room = home.rooms.first(where: { $0.id.uuidString == roomID }) ?? home.rooms.first else {
            return rooms(home: home, homeTiles: homeTiles)
        }
        let roomTile = Self.room(room.id.uuidString, name: room.name, symbol: room.symbol, home: home, homeTiles: homeTiles)
        let bulbs = home.bulbs(in: room).map { light($0, home: home) }
        let extra = homeTiles.filter { $0.room.lowercased() == room.name.lowercased() }.map(Self.home)
        return [roomTile] + bulbs + extra
    }
}

/// How a widget lays its tiles out: Apple Home's sizes (two tiles in a small widget, four in a medium,
/// eight in a large).
enum TileLayout {
    case small, medium, large

    var capacity: Int { switch self { case .small: 2; case .medium: 4; case .large: 8 } }
}

/// A tile's tap: switch the room or light, or set the mood.
struct TileButton<Label: View>: View {
    let tile: TileInfo
    @ViewBuilder let label: () -> Label

    var body: some View {
        switch tile.action {
        case .room(let roomID):
            Button(intent: WidgetToggleRoomIntent(roomID: roomID)) { label() }.buttonStyle(.plain)
        case .home(let id):
            Button(intent: WidgetToggleHomeIntent(homeID: id)) { label() }.buttonStyle(.plain)
        case .mood(let id):
            Button(intent: WidgetMoodIntent(moodID: id)) { label() }.buttonStyle(.plain)
        case .openApp:
            // A plain link: opens Lumen straight away, with nothing to run first.
            Link(destination: URL(string: "lumen://open")!) { label() }
        case .levels, .whites:
            label()
        }
    }
}

/// One tile. A tap anywhere on it acts.
struct TileView: View {
    let tile: TileInfo
    /// Small widgets: icon beside the name, so two tiles fit one above the other.
    var wide = false
    /// Small tiles: icon above a one-line name, four across.
    var compact = false
    /// In a small widget: a smaller icon and name, so names fit whole.
    var narrow = false

    var body: some View {
        TileButton(tile: tile) { face }
    }

    private var lit: Bool { tile.isOn }

    private var icon: some View {
        ZStack {
            Circle().fill(iconFill)
            Image(systemName: tile.symbol)
                .font(.system(size: compact ? 14 : wide ? 15 : 17, weight: .semibold))
                .foregroundStyle(glyph)
                .shadow(color: .black.opacity(glyph == .white ? 0.25 : 0), radius: 1)
        }
        .frame(width: iconSize, height: iconSize)
        // Lit and unlit fade into each other, as Apple Home's tiles do.
        .animation(.smooth(duration: 0.45), value: lit)
    }

    private var iconSize: CGFloat { narrow ? 28 : compact ? 30 : wide ? 34 : 38 }
    private var nameSize: CGFloat { narrow ? 12 : 13 }

    /// White on strong colours, dark on pale ones (cool white, pastels), grey when off.
    private var glyph: Color {
        guard lit || tile.isMood || tile.isApp else { return .secondary }
        let fills = tile.colors.isEmpty ? [Color(red: 1, green: 0.78, blue: 0.3)] : tile.colors
        let resolved = fills.map { $0.resolve(in: EnvironmentValues()) }
        let light = resolved.map { 0.299 * Double($0.red) + 0.587 * Double($0.green) + 0.114 * Double($0.blue) }.reduce(0, +) / Double(resolved.count)
        return light > 0.82 ? Color.black.opacity(0.7) : .white
    }

    private var iconFill: AnyShapeStyle {
        if tile.isMood || tile.isApp {
            return AnyShapeStyle(AngularGradient(colors: tile.colors + [tile.colors.first ?? .orange], center: .center))
        }
        guard lit else { return AnyShapeStyle(Color.secondary.opacity(0.22)) }
        let colors = tile.colors.isEmpty ? [Color(red: 1, green: 0.78, blue: 0.3)] : tile.colors
        return AnyShapeStyle(LinearGradient(colors: colors.count == 1 ? [colors[0], colors[0].opacity(0.8)] : colors,
                                            startPoint: .topLeading, endPoint: .bottomTrailing))
    }

    private var labels: some View {
        VStack(alignment: .leading, spacing: 1) {
            // One fixed size on every tile: a long name is cut short, never shrunk.
            Text(tile.name)
                .font(.system(size: nameSize, weight: .semibold))
                .foregroundStyle(lit ? Color.black : Color.primary)
                .lineLimit(wide ? 1 : 2)
                .truncationMode(.tail)
            Text(tile.status)
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .contentTransition(.numericText())
                // Shown as waiting from the moment it's tapped until the lights have answered.
                .invalidatableContent()
                .minimumScaleFactor(0.75)
                .foregroundStyle(lit ? Color.black.opacity(0.55) : Color.secondary)
                .lineLimit(1)
        }
    }

    private var face: some View {
        Group {
            if compact {
                VStack(spacing: 4) {
                    icon
                    // One size for every small tile (a long name is cut short, not shrunk).
                    Text(tile.name)
                        .font(.system(size: narrow ? 11 : 12, weight: .semibold))
                        .foregroundStyle(lit ? Color.black : Color.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 4)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if wide {
                HStack(spacing: narrow ? 6 : 8) {
                    icon
                    labels
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, narrow ? 7 : 8)
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    icon
                    Spacer(minLength: 4)
                    labels
                }
                .padding(10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(lit ? AnyShapeStyle(Color.white.opacity(0.94)) : AnyShapeStyle(Color.primary.opacity(0.08)))
                .animation(.smooth(duration: 0.45), value: lit)
        )
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(tile.name), \(tile.status)")
    }
}

/// Tiles on a grid of quarter-row cells, as Control Centre lays out mixed sizes: a big tile is half a row
/// (the whole row of a small widget), a small one a quarter, a brightness or colour row a whole row.
/// Small and medium widgets have two rows, large ones four. Tiles keep their picked order.
struct TileGrid: View {
    let tiles: [TileInfo]
    let layout: TileLayout

    private struct Placed: Identifiable {
        let tile: TileInfo
        let width: Int
        var id: String { tile.id }
    }

    private var columns: Int { layout == .small ? 2 : 4 }
    private var rowCount: Int { layout == .large ? 4 : 2 }

    private func width(_ tile: TileInfo) -> Int {
        if tile.isControl { return columns }
        return min(columns, tile.small ? 1 : 2)
    }

    /// Rows top to bottom, each tile with its width in cells. What doesn't fit is left out.
    private var rows: [[Placed]] {
        var rows: [[Placed]] = []
        var current: [Placed] = []
        var used = 0
        for tile in tiles {
            let w = width(tile)
            if used + w > columns {
                rows.append(current)
                current = []
                used = 0
                if rows.count == rowCount { break }
            }
            current.append(Placed(tile: tile, width: w))
            used += w
        }
        if !current.isEmpty && rows.count < rowCount { rows.append(current) }
        return rows
    }

    var body: some View {
        let rows = rows
        if rows.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "lightbulb.2").font(.title2).foregroundStyle(.secondary)
                Text("Open Lumen to find your lights").font(.caption).multilineTextAlignment(.center).foregroundStyle(.secondary)
            }
        } else {
            GeometryReader { geometry in
                let gap: CGFloat = 8
                let cell = (geometry.size.width - gap * CGFloat(columns - 1)) / CGFloat(columns)
                let rowHeight = max(30, (geometry.size.height - gap * CGFloat(rowCount - 1)) / CGFloat(rowCount))
                VStack(alignment: .leading, spacing: gap) {
                    ForEach(rows.indices, id: \.self) { index in
                        HStack(spacing: gap) {
                            ForEach(rows[index]) { item in
                                Group {
                                    if item.tile.isControl {
                                        ControlRow(tile: item.tile, layout: layout)
                                    } else {
                                        TileView(tile: item.tile, wide: !item.tile.small, compact: item.tile.small, narrow: layout == .small)
                                    }
                                }
                                .frame(width: cell * CGFloat(item.width) + gap * CGFloat(item.width - 1))
                            }
                            Spacer(minLength: 0)
                        }
                        .frame(height: rowHeight)
                    }
                    Spacer(minLength: 0)
                }
            }
        }
    }
}

/// One line for all lights, a room or one light. Brightness: minus, a bar filled to the level in the
/// lights' own colour (tapping along it sets that level), plus. Colour: plain square swatches, deep ambers
/// then warm to cool whites, the one it's at outlined.
struct ControlRow: View {
    let tile: TileInfo
    var layout: TileLayout = .medium

    static let levels = [1, 5, 10, 20, 30, 40, 50, 60, 70, 80, 90, 100]
    static let whites = [2200, 3000, 4500, 6500]
    static let allWhites = [2200, 2500, 2900, 3400, 4200, 5200, 6500]

    private enum Swatch: Hashable { case white(Int), deep(WhitePreset.DeepWarm) }

    private var target: String { tile.roomID ?? RoomEntity.everywhereID }
    private var isColour: Bool { if case .whites = tile.action { true } else { false } }
    private var gap: CGFloat { layout == .small ? 4 : 6 }

    var body: some View {
        Group {
            if isColour { swatches } else { dimmer }
        }
        .padding(.horizontal, layout == .small ? 6 : 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.primary.opacity(0.08)))
    }

    // MARK: Brightness

    /// The colour the lights are showing (the swatch picked below), warm yellow if unknown.
    private var fill: Color {
        if let name = tile.shade, let shade = WhitePreset.deepWarm.first(where: { $0.name == name }) { return shade.color }
        if let kelvin = tile.kelvin { return Color.kelvin(kelvin) }
        return tile.colors.first ?? Color(red: 1, green: 0.82, blue: 0.4)
    }

    private var dimmer: some View {
        let level = tile.isOn ? tile.brightness : 0
        let levels = Self.levels
        let index = levels.lastIndex(where: { $0 <= max(1, level) }) ?? 0
        let down = levels[max(0, (levels.firstIndex(where: { $0 >= level }) ?? index) - 1)]
        let up = tile.isOn ? levels[min(levels.count - 1, index + 1)] : levels[0]
        let height: CGFloat = layout == .small ? 22 : 26
        return HStack(spacing: layout == .small ? 5 : 8) {
            // Off, minus does nothing (it never switches a light on).
            stepButton("minus", level: tile.isOn ? down : nil, label: "Dimmer")
            GeometryReader { geometry in
                let width = geometry.size.width
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.14))
                        .frame(height: height)
                    Capsule()
                        .fill(LinearGradient(colors: [fill.opacity(0.85), fill], startPoint: .leading, endPoint: .trailing))
                        .frame(width: level == 0 ? 0 : max(height, width * CGFloat(level) / 100), height: height)
                        .animation(.smooth(duration: 0.4), value: level)
                    // Tapping along the bar sets the level under the finger: each level's slice runs from halfway
                    // to the one below to halfway to the one above, matching the fill. The whole row's height
                    // can be tapped. Not in a small widget: too short to aim.
                    if layout != .small {
                        HStack(spacing: 0) {
                            ForEach(levels.indices, id: \.self) { i in
                                let low = i == 0 ? 0 : Double(levels[i - 1] + levels[i]) / 2
                                let high = i == levels.count - 1 ? 100 : Double(levels[i] + levels[i + 1]) / 2
                                Button(intent: WidgetBrightnessIntent(roomID: target, level: levels[i])) {
                                    Color.clear.contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .frame(width: width * CGFloat(high - low) / 100)
                                .accessibilityLabel("\(tile.name) \(levels[i]) percent")
                            }
                        }
                    }
                }
                .frame(maxHeight: .infinity)
            }
            stepButton("plus", level: up, label: "Brighter")
        }
    }

    @ViewBuilder
    private func stepButton(_ symbol: String, level: Int?, label: String) -> some View {
        let face = Image(systemName: symbol)
            .font(.system(size: layout == .small ? 11 : 13, weight: .bold))
            .foregroundStyle(level == nil ? Color.secondary : Color.primary)
            .frame(width: layout == .small ? 24 : 30, height: layout == .small ? 24 : 30)
            .background(Circle().fill(Color.primary.opacity(level == nil ? 0.07 : 0.14)))
        if let level {
            Button(intent: WidgetBrightnessIntent(roomID: target, level: level)) { face }
                .buttonStyle(.plain)
                .accessibilityLabel("\(tile.name) \(label.lowercased())")
        } else {
            face.accessibilityLabel("\(tile.name) \(label.lowercased()), off")
        }
    }

    // MARK: Colour

    private var choices: [Swatch] {
        let deep = Array(WhitePreset.deepWarm.dropFirst())
        if layout == .small {
            return tile.hasColour ? deep.prefix(1).map(Swatch.deep) + Self.whites.map(Swatch.white)
                : [2200, 2700, 3500, 5000, 6500].map(Swatch.white)
        }
        // Steps far enough apart to tell at a glance.
        return tile.hasColour ? deep.map(Swatch.deep) + [2200, 2700, 3500, 5000, 6500].map(Swatch.white)
            : Self.allWhites.map(Swatch.white)
    }

    /// The one outlined: the deep amber it's at, or the nearest white within reach.
    private var marked: Swatch? {
        guard tile.isOn else { return nil }
        if let name = tile.shade, let shade = WhitePreset.deepWarm.first(where: { $0.name == name }) { return .deep(shade) }
        let whites = choices.compactMap { if case .white(let k) = $0 { k } else { nil } }
        guard let kelvin = tile.kelvin, let nearest = whites.min(by: { abs($0 - kelvin) < abs($1 - kelvin) }),
              abs(nearest - kelvin) <= 300 else { return nil }
        return .white(nearest)
    }

    private var swatches: some View {
        let picked = marked
        return HStack(spacing: gap) {
            ForEach(choices, id: \.self) { choice in
                swatch(choice, picked: picked == choice)
            }
        }
        .padding(.vertical, layout == .small ? 8 : 10)
    }

    @ViewBuilder
    private func swatch(_ choice: Swatch, picked: Bool) -> some View {
        switch choice {
        case .white(let kelvin):
            square(Color.kelvin(kelvin), picked: picked, intent: WidgetColourIntent(roomID: target, kelvin: kelvin, red: 0, green: 0, blue: 0))
                .accessibilityLabel("\(tile.name) \(WhitePreset.name(for: kelvin))")
        case .deep(let shade):
            square(shade.color, picked: picked, intent: WidgetColourIntent(roomID: target, kelvin: 0, red: shade.red, green: shade.green, blue: shade.blue))
                .accessibilityLabel("\(tile.name) \(shade.name)")
        }
    }

    private func square(_ color: Color, picked: Bool, intent: WidgetColourIntent) -> some View {
        Button(intent: intent) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(color)
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.black.opacity(0.15), lineWidth: 0.5))
                .padding(picked ? 3 : 0)
                .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary, lineWidth: picked ? 2 : 0))
                .aspectRatio(1, contentMode: .fit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(.smooth(duration: 0.35), value: picked)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(picked ? .isSelected : [])
    }
}

/// A tile with big Dimmer and Brighter buttons under it (rooms and lights that dim).
struct TileWithDimmer: View {
    let tile: TileInfo
    let layout: TileLayout

    var body: some View {
        if layout == .small {
            VStack(spacing: 8) {
                TileView(tile: tile, wide: true, narrow: true)
                steps(height: nil)
            }
        } else {
            HStack(spacing: 8) {
                TileView(tile: tile)
                VStack(spacing: 8) {
                    step(10, symbol: "sun.max.fill", label: "Brighter")
                    step(-10, symbol: "sun.min", label: "Dimmer")
                }
            }
        }
    }

    private func steps(height: CGFloat?) -> some View {
        HStack(spacing: 8) {
            step(-10, symbol: "sun.min", label: "Dimmer")
            step(10, symbol: "sun.max.fill", label: "Brighter")
        }
    }

    private func step(_ amount: Int, symbol: String, label: String) -> some View {
        Button(intent: WidgetStepBrightnessIntent(roomID: tile.roomID ?? RoomEntity.everywhereID, step: amount)) {
            VStack(spacing: 2) {
                Image(systemName: symbol).font(.system(size: 18, weight: .semibold))
                if layout != .small { Text(label).font(.system(size: 11, weight: .semibold)) }
            }
            .foregroundStyle(.primary)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Color.primary.opacity(0.08)))
            .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityLabel("\(tile.name) \(label.lowercased())")
    }
}
