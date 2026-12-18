import AppIntents
import SwiftUI

@main
struct LumenApp: App {
    @Environment(\.scenePhase) private var scenePhase

    init() {
        Demo.prepareIfRequested()
        // Not needed for the first screen, so it waits until the app is showing.
        Task(priority: .utility) { LumenShortcuts.updateAppShortcutParameters() }
        // On the Mac mini: run as the light hub for as long as Lumen is open, window or not.
        if LightsModel.isHub { Task { @MainActor in await LightsModel.shared.runHub() } }
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .onOpenURL { Router.shared.handle($0) }
                .modifier(SetupImportPrompt())
                .task { LightsModel.shared.ensurePolling() }
                .task { await Demo.runIfRequested() }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                LightsModel.shared.appBecameActive()
                HomeHub.shared.refreshIfStarted()
            case .background:
                LightsModel.shared.appWentToBackground()
                Task { await HomeHub.shared.flushWidgetCache() }
            default: break
            }
        }
    }
}

/// Which sheet is showing. Widgets and links can open one.
@MainActor
@Observable
final class Router {
    static let shared = Router()

    var sheet: Sheet?

    enum Sheet: Identifiable, Hashable {
        case lights(ids: [String], title: String, roomID: UUID?, tab: ControlTab?)
        case settings
        case newMood
        case editMood(UUID)
        case newRoom
        case setUpLights
        case automations
        case findLights
        case checkLights
        case homeLight(String)
        case lightSettings(String)

        var id: String {
            switch self {
            case .lights(let ids, let title, _, _): "lights-\(title)-\(ids.joined())"
            case .settings: "settings"
            case .newMood: "new-mood"
            case .editMood(let id): "mood-\(id)"
            case .newRoom: "new-room"
            case .setUpLights: "set-up"
            case .automations: "automations"
            case .findLights: "find-lights"
            case .checkLights: "check-lights"
            case .homeLight(let id): "home-light-\(id)"
            case .lightSettings(let id): "light-settings-\(id)"
            }
        }
    }

    private init() {}

    func openRoom(_ room: Room?, tab: ControlTab? = nil) {
        let model = LightsModel.shared
        let ids = model.bulbs(in: room).map(\.id)
        let homeInRoom = room.map { !HomeHub.shared.inRoom($0.name).isEmpty } ?? false
        guard !ids.isEmpty || homeInRoom else { return }
        sheet = .lights(ids: ids, title: room?.name ?? "Other lights", roomID: room?.id, tab: tab)
    }

    func openLight(_ bulb: Bulb, tab: ControlTab? = nil) {
        sheet = .lights(ids: [bulb.id], title: bulb.name, roomID: nil, tab: tab)
    }

    /// A shared setup opened from Messages, Mail or AirDrop, waiting for a yes.
    var incomingSetup: SharedSetup?
    /// A file was opened that couldn't be read as a Lumen setup.
    var unreadableSetup = false

    /// lumen://room/<id> opens a room's controls; a .lumensetup file asks to load that setup.
    func handle(_ url: URL) {
        if url.isFileURL, url.pathExtension.lowercased() == SharedSetup.fileExtension {
            incomingSetup = SharedSetup.read(url)
            unreadableSetup = incomingSetup == nil
            return
        }
        guard url.scheme == "lumen" else { return }
        let model = LightsModel.shared
        switch url.host() {
        case "room":
            let id = url.lastPathComponent
            if id == RoomEntity.everywhereID {
                sheet = .lights(ids: model.bulbs.filter(\.includedInAllOff).map(\.id), title: "All lights", roomID: nil, tab: nil)
            } else if let room = model.rooms.first(where: { $0.id.uuidString == id }) {
                openRoom(room)
            }
        case "settings":
            sheet = .settings
        default:
            sheet = nil
        }
    }
}


/// Asks before taking in a shared setup opened from a message or AirDrop.
struct SetupImportPrompt: ViewModifier {
    @State private var router = Router.shared

    func body(content: Content) -> some View {
        content
            .alert("Load this Lumen setup?",
                   isPresented: Binding(get: { router.incomingSetup != nil }, set: { if !$0 { router.incomingSetup = nil } })) {
                Button("Load") {
                    if let setup = router.incomingSetup { LightsModel.shared.importSetup(setup) }
                    router.incomingSetup = nil
                }
                Button("Cancel", role: .cancel) { router.incomingSetup = nil }
            } message: {
                if let setup = router.incomingSetup {
                    Text("\(setup.rooms.count) rooms, \(setup.lights.count) lights and \(setup.moods.count) moods. Names, rooms, combined lamps, icons, All off choices and matching moods here are replaced with these. No light is switched.")
                }
            }
            .alert("Couldn't open that setup", isPresented: Binding(get: { router.unreadableSetup }, set: { router.unreadableSetup = $0 })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("The file isn't a Lumen setup, or it's from a newer version of Lumen. Update Lumen in TestFlight and try again.")
            }
    }
}
