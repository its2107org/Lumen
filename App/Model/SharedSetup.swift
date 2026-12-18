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
    static let maxBytes = 2_000_000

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

    /// Reads a shared file; nil if it's too big, not a Lumen setup, or from a newer Lumen.
    static func read(_ url: URL) -> SharedSetup? {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size < maxBytes,
              let data = try? Data(contentsOf: url), data.count < maxBytes,
              let setup = try? JSONDecoder().decode(SharedSetup.self, from: data), setup.version == 1 else { return nil }
        return setup
    }

    /// Only a private home-network address is taken from a file; anything else is left for this phone to find.
    static func homeAddress(_ address: String) -> String {
        let parts = address.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }),
              address.split(separator: ".").count == 4 else { return "" }
        let isPrivate = parts[0] == 10 || (parts[0] == 172 && (16...31).contains(parts[1])) || (parts[0] == 192 && parts[1] == 168)
        return isPrivate ? address : ""
    }

    /// Takes it in: rooms, names, combined lamps, icons and moods as shared. Lights this phone already has keep
    /// how they look now; lights it hasn't found yet are added and looked for.
    /// Light ids as this phone stores them (WiZ hardware addresses in one form).
    static func lightID(_ id: String) -> String { LightLink.isGovee(id) ? id : WizKey.normalisedMac(id) }

    func merge(into home: inout HomeSetup) {
        for room in rooms {
            if let index = home.rooms.firstIndex(where: { $0.id == room.id }) { home.rooms[index] = room } else { home.rooms.append(room) }
        }
        for light in lights {
            let id = Self.lightID(light.id)
            let joinedTo = light.joinedTo.map(Self.lightID)
            guard !id.isEmpty else { continue }
            if let index = home.bulbs.firstIndex(where: { $0.id == id }) {
                home.bulbs[index].name = light.name
                home.bulbs[index].roomID = light.roomID
                home.bulbs[index].joinedTo = joinedTo
                home.bulbs[index].icon = light.icon
                home.bulbs[index].inAllOff = light.inAllOff
                if home.bulbs[index].model.isEmpty { home.bulbs[index].model = light.model; home.bulbs[index].kind = light.kind }
            } else {
                var bulb = Bulb(id: id, name: light.name, address: Self.homeAddress(light.address), kind: light.kind, model: light.model,
                                minKelvin: light.minKelvin, maxKelvin: light.maxKelvin, roomID: light.roomID,
                                state: LightState(on: false, brightness: 50, mode: .white(kelvin: 2700)), reachable: false, signal: nil)
                bulb.joinedTo = joinedTo
                bulb.missingSince = Date()
                bulb.icon = light.icon
                bulb.inAllOff = light.inAllOff
                bulb.lowFloor = light.lowFloor
                home.bulbs.append(bulb)
            }
        }
        // Combined lamps: only one step (a light joined to a lead that is itself on its own), never to itself,
        // and never to a light this phone doesn't know. Anything else is left on its own.
        let byID = Dictionary(home.bulbs.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for index in home.bulbs.indices {
            guard let lead = home.bulbs[index].joinedTo else { continue }
            if lead == home.bulbs[index].id || byID[lead] == nil || byID[lead]?.joinedTo != nil { home.bulbs[index].joinedTo = nil }
        }
        // Moods: theirs replace the same moods here, but this phone's Apple Home looks are kept.
        for var mood in moods {
            mood.settings = Dictionary(mood.settings.map { (Self.lightID($0.key), $0.value) }, uniquingKeysWith: { first, _ in first })
            mood.homeLooks = nil
            if let index = home.moods.firstIndex(where: { $0.id == mood.id }) {
                mood.homeLooks = home.moods[index].homeLooks
                home.moods[index] = mood
            } else {
                home.moods.append(mood)
            }
        }
        for colour in favouriteColours where !home.favouriteColours.contains(colour) { home.favouriteColours.append(colour) }
    }
}


/// Makes the shared file only when it's actually shared (not every time Settings redraws).
struct SetupExport: Transferable {
    let home: HomeSetup

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(exportedContentType: .lumenSetup) { export in
            guard let url = SharedSetup(home: export.home, from: "").file() else { throw CocoaError(.fileWriteUnknown) }
            return SentTransferredFile(url)
        }
    }
}

extension UTType {
    static let lumenSetup = UTType(exportedAs: (Bundle.main.bundleIdentifier ?? "lumen") + ".setup")
}
