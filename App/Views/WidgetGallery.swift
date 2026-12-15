import SwiftUI

/// Shows the dimmer widget at each size, for the build checks' screenshots.
struct WidgetGallery: View {
    @State private var model = LightsModel.shared

    var body: some View {
        let home = model.home
        let rooms = RoomInfo.all(in: home)
        let living = rooms.first
        let bedroom = rooms.dropFirst().first ?? living
        ScrollView {
            if ProcessInfo.processInfo.arguments.contains("-LumenDemoTiles") {
                let homeTiles = [HomeTile(id: "plug", name: "Floor lamp", room: home.rooms.first?.name ?? "", isPlug: true,
                                          isOn: true, dimmable: false, brightness: 0, withRoom: true)]
                VStack(spacing: 18) {
                    tile(width: 338, height: 158) { TileGrid(tiles: TileInfo.tiles(for: [], home: home, homeTiles: homeTiles), layout: .medium) }
                    // The super widget: lights, a brightness row and a whites row for all lights, Open Lumen.
                    tile(width: 338, height: 354) {
                        let everywhere = RoomEntity.everywhereID
                        let picks = home.bulbs.prefix(2).map { "light:" + $0.id } + ["dim:" + everywhere, "white:" + everywhere]
                            + (home.rooms.first.map { ["room:" + $0.id.uuidString] } ?? []) + ["app:open"]
                        TileGrid(tiles: TileInfo.tiles(for: picks, home: home, homeTiles: homeTiles), layout: .large)
                    }
                    // Big and small tiles mixed: a room big, lights and moods small, then brightness and colour rows.
                    tile(width: 338, height: 354) {
                        let everywhere = RoomEntity.everywhereID
                        let lights = home.bulbs.prefix(4).map { "light:" + $0.id }
                        let moods = home.moods.prefix(2).map { "mood:" + $0.id.uuidString }
                        let room = home.rooms.first.map { ["room:" + $0.id.uuidString] } ?? []
                        let picks = room + lights + moods + ["dim:" + everywhere, "white:" + everywhere]
                        TileGrid(tiles: TileInfo.tiles(for: picks, home: home, homeTiles: homeTiles, small: Set(lights + moods)), layout: .large)
                    }
                    tile(width: 338, height: 158) {
                        let everywhere = RoomEntity.everywhereID
                        let lights = home.bulbs.prefix(2).map { "light:" + $0.id }
                        TileGrid(tiles: TileInfo.tiles(for: ["room:" + everywhere] + lights + ["dim:" + everywhere], home: home, homeTiles: homeTiles,
                                                       small: Set(lights)), layout: .medium)
                    }
                    tile(width: 158, height: 158) {
                        TileGrid(tiles: TileInfo.tiles(for: ["dim:" + RoomEntity.everywhereID, "white:" + RoomEntity.everywhereID], home: home, homeTiles: homeTiles), layout: .small)
                    }
                    // A smaller phone's widget sizes (the tightest fit).
                    HStack(spacing: 22) {
                        tile(width: 158, height: 158) { TileGrid(tiles: TileInfo.rooms(home: home, homeTiles: homeTiles), layout: .small) }
                        tile(width: 158, height: 158) {
                            if let first = TileInfo.rooms(home: home, homeTiles: homeTiles).first { TileWithDimmer(tile: first, layout: .small) }
                        }
                    }
                    tile(width: 338, height: 158) {
                        if let first = TileInfo.rooms(home: home, homeTiles: homeTiles).first { TileWithDimmer(tile: first, layout: .medium) }
                    }
                    tile(width: 338, height: 354) {
                        TileGrid(tiles: TileInfo.roomAndLights(home.rooms.first?.id.uuidString, home: home, homeTiles: homeTiles)
                                 + home.moods.map(TileInfo.mood), layout: .large)
                    }
                }
                .padding(.top, 60)
                .frame(maxWidth: .infinity)
            } else if ProcessInfo.processInfo.arguments.contains("-LumenDemoLightsWidget") {
                VStack(spacing: 18) {
                    tile(width: 364, height: 170) { LightsWidgetView(home: home, layout: .medium) }
                    HStack(spacing: 22) {
                        tile(width: 170, height: 170) { LightsWidgetView(home: home, layout: .small) }
                        Spacer().frame(width: 172)
                    }
                    tile(width: 364, height: 382) { LightsWidgetView(home: home, layout: .large) }
                }
                .padding(.top, 60)
                .frame(maxWidth: .infinity)
            } else {
            VStack(spacing: 18) {
                tile(width: 364, height: 170) { DimmerWidgetView(room: living, home: home, layout: .medium) }
                HStack(spacing: 22) {
                    tile(width: 170, height: 170) { DimmerWidgetView(room: bedroom, home: home, layout: .small) }
                    DimmerWidgetView(room: living, home: home, layout: .lockScreen)
                        .foregroundStyle(.white)
                        .frame(width: 160, height: 72)
                        .padding(6)
                        .background(LinearGradient(colors: [.indigo, .black], startPoint: .top, endPoint: .bottom),
                                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                        .environment(\.colorScheme, .dark)
                }
                tile(width: 364, height: 382) { DimmerWidgetView(room: bedroom, home: home, layout: .large) }
            }
            .padding(.top, 60)
            .frame(maxWidth: .infinity)
            }
        }
        .background(LinearGradient(colors: [Color(red: 0.55, green: 0.6, blue: 0.8), Color(red: 0.85, green: 0.7, blue: 0.75)],
                                   startPoint: .top, endPoint: .bottom).ignoresSafeArea())
    }

    private func tile(width: CGFloat, height: CGFloat, @ViewBuilder content: () -> some View) -> some View {
        content()
            .padding(16)
            .frame(width: width, height: height)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }
}
