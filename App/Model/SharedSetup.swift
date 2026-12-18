import Foundation
import SwiftUI
import UniformTypeIdentifiers

/// "Share my setup": a file with the rooms, light names, combined lamps, icons and moods, so someone
/// else in the home gets the same Lumen with one tap. Nothing private goes in it (no WiZ key, no Apple
/// Home ids, no hub secret), and the lights themselves are still found on the Wi-Fi by the other phone.
struct SharedSetup: Codable {
    struct Light: Codable {
        var id: String
        var name: String
        var address: String
        var kind: LightKind
        var model: String
        var minKelvin: Int
        var maxKelvin: Int
        var roomID: UUID?
        var joinedTo: String?
        var icon: String?
        var inAllOff: Bool?
        var lowFloor: Int?
    }

    var version = 1
    var from: String
    var rooms: [Room]
    var lights: [Light]
    var moods: [Mood]
    var favouriteColours: [RGB]

    static let fileExtension = "lumensetup"

    init(home: HomeSetup, from: String) {
        self.from = from
        rooms = home.rooms
        lights = home.bulbs.map {
            Light(id: $0.id, name: $0.name, address: $0.address, kind: $0.kind, model: $0.model, minKelvin: $0.minKelvin,
                  maxKelvin: $0.maxKelvin, roomID: $0.roomID, joinedTo: $0.joinedTo, icon: $0.icon, inAllOff: $0.inAllOff,
                  lowFloor: $0.lowFloor)
        }
        // Apple Home's ids differ on every phone, so moods carry only the Lumen lights' looks.
        moods = home.moods.map { var mood = $0; mood.homeLooks = nil; return mood }
        favouriteColours = home.favouriteColours
    }

    /// Writes the file to share.
    func file() -> URL? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Lumen setup.\(Self.fileExtension)")
        do { try data.write(to: url, options: .atomic) } catch { return nil }
        return url
    }

    static func read(_ url: URL) -> SharedSetup? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url), data.count < 2_000_000 else { return nil }
        return try? JSONDecoder().decode(SharedSetup.self, from: data)
    }

    /// Takes it in: rooms, names, combined lamps, icons and moods as shared. Lights this phone already has keep
    /// how they look now; lights it hasn't found yet are added and looked for.
    func merge(into home: inout HomeSetup) {
        for room in rooms {
            if let index = home.rooms.firstIndex(where: { $0.id == room.id }) { home.rooms[index] = room } else { home.rooms.append(room) }
        }
        for light in lights {
            if let index = home.bulbs.firstIndex(where: { $0.id == light.id }) {
                home.bulbs[index].name = light.name
                home.bulbs[index].roomID = light.roomID
                home.bulbs[index].joinedTo = light.joinedTo
                home.bulbs[index].icon = light.icon
                home.bulbs[index].inAllOff = light.inAllOff
                if home.bulbs[index].model.isEmpty { home.bulbs[index].model = light.model; home.bulbs[index].kind = light.kind }
            } else {
                var bulb = Bulb(id: light.id, name: light.name, address: light.address, kind: light.kind, model: light.model,
                                minKelvin: light.minKelvin, maxKelvin: light.maxKelvin, roomID: light.roomID,
                                state: LightState(on: false, brightness: 50, mode: .white(kelvin: 2700)), reachable: false, signal: nil)
                bulb.joinedTo = light.joinedTo
                bulb.icon = light.icon
                bulb.inAllOff = light.inAllOff
                bulb.lowFloor = light.lowFloor
                home.bulbs.append(bulb)
            }
        }
        // A light combined into one this phone doesn't know is left on its own.
        let known = Set(home.bulbs.map(\.id))
        for index in home.bulbs.indices where home.bulbs[index].joinedTo.map({ !known.contains($0) }) == true {
            home.bulbs[index].joinedTo = nil
        }
        for mood in moods {
            if let index = home.moods.firstIndex(where: { $0.id == mood.id }) { home.moods[index] = mood } else { home.moods.append(mood) }
        }
        home.favouriteColours = favouriteColours
    }
}
