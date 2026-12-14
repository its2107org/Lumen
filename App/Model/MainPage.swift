import Foundation

/// What the main page shows, top to bottom: the same rules HomeView uses, in one place so the full check
/// and the self-test can list it and spot a light shown twice.
@MainActor
enum MainPage {
    struct Tile {
        let section: String
        let name: String
        /// "WiZ", "Govee", "Apple Home" or "plug".
        let source: String
        let id: String
    }

    static func tiles(model: LightsModel = .shared, hub: HomeHub = .shared) -> [Tile] {
        var tiles: [Tile] = []
        let homeOnly = hub.homeOnlyLights
        let roomsWithLights = model.rooms.filter { !model.bulbs(in: $0).isEmpty }
        for room in roomsWithLights {
            for bulb in model.bulbs(in: room) {
                tiles.append(Tile(section: room.name, name: bulb.name, source: LightLink.isGovee(bulb.id) ? "Govee" : "WiZ", id: bulb.id))
            }
            for light in hub.inRoom(room.name) {
                tiles.append(Tile(section: room.name, name: light.name, source: light.isPlug ? "plug" : "Apple Home", id: light.id))
            }
        }
        for bulb in model.home.unassigned {
            tiles.append(Tile(section: "Other lights", name: bulb.name, source: LightLink.isGovee(bulb.id) ? "Govee" : "WiZ", id: bulb.id))
        }
        let shownRooms = Set(roomsWithLights.map { $0.name.lowercased() })
        for light in homeOnly where !shownRooms.contains(light.room.lowercased()) {
            tiles.append(Tile(section: "More lights", name: light.name, source: "Apple Home", id: light.id))
        }
        for plug in hub.plugs where !shownRooms.contains(plug.room.lowercased()) {
            tiles.append(Tile(section: "Plugs", name: plug.name, source: "plug", id: plug.id))
        }
        return tiles
    }

    /// Physical lights that appear more than once: a WiZ or Govee tile and an Apple Home tile for the same
    /// light, or two tiles with the same name.
    static func duplicates(model: LightsModel = .shared, hub: HomeHub = .shared) -> [String] {
        let all = tiles(model: model, hub: hub)
        var found: [String] = []
        let names = Dictionary(grouping: all, by: { $0.name.lowercased() }).filter { $0.value.count > 1 }
        found += names.keys.sorted()
        let homeTiles = Set(all.filter { $0.source == "Apple Home" }.map(\.id))
        for bulb in model.bulbs {
            if let twin = hub.twin(for: bulb), homeTiles.contains(twin.id) { found.append("\(bulb.name) also as \(twin.name)") }
        }
        // Apple Home WiZ or Govee lights shown as their own tiles are copies of lights Lumen already shows.
        for tile in all where tile.source == "Apple Home" {
            if let light = hub.light(tile.id), light.isWiZ { found.append("\(light.name) (a WiZ light shown again from Apple Home)") }
            if let light = hub.light(tile.id), light.isGovee, model.bulbs.contains(where: { LightLink.isGovee($0.id) }) {
                found.append("\(light.name) (the Govee lamp shown again from Apple Home)")
            }
        }
        return found
    }
}
