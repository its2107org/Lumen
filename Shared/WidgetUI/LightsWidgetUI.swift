import AppIntents
import SwiftUI

// The "Lights and moods" widget: each light with an on/off tap, and the saved moods. Shared with the
// app so the build checks can take pictures of it.

enum LightsLayout {
    case small, medium, large

    /// How many lights fit, and how many moods.
    var lightCount: Int { switch self { case .small: 4; case .medium: 4; case .large: 12 } }
    var moodCount: Int { switch self { case .small: 0; case .medium: 3; case .large: 4 } }
    var columns: Int { self == .small ? 2 : 4 }
}

struct LightsWidgetView: View {
    let home: HomeSetup
    /// Lights picked for this widget, in order. Empty: every light, room by room.
    var picked: [String] = []
    let layout: LightsLayout

    /// The lights to show, each as a one-light target (bulbs combined into it come along).
    static func lights(in home: HomeSetup, picked: [String]) -> [RoomInfo] {
        let shown = home.shownBulbs
        let order: [Bulb]
        if picked.isEmpty {
            func key(_ bulb: Bulb) -> (Int, String) {
                (home.rooms.firstIndex { $0.id == bulb.roomID } ?? Int.max, bulb.name)
            }
            order = shown.sorted { first, second in
                let a = key(first), b = key(second)
                return a.0 != b.0 ? a.0 < b.0 : a.1.localizedStandardCompare(b.1) == .orderedAscending
            }
        } else {
            order = picked.compactMap { id in shown.first { $0.id == id } }
        }
        return order.map { bulb in
            RoomInfo.make(roomID: LightControl.lightsPrefix + bulb.id, name: bulb.name, symbol: bulb.symbol, home: home)
        }
    }

    var body: some View {
        let lights = Array(Self.lights(in: home, picked: picked).prefix(layout.lightCount))
        let moods = Array(home.moods.prefix(layout.moodCount))
        if lights.isEmpty {
            VStack(spacing: 6) {
                Image(systemName: "lightbulb.2").font(.title2).foregroundStyle(.secondary)
                Text("Open Lumen to find your lights").font(.caption).multilineTextAlignment(.center).foregroundStyle(.secondary)
            }
        } else {
            VStack(alignment: .leading, spacing: layout == .large ? 14 : 10) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: layout.columns),
                          spacing: layout == .large ? 12 : 8) {
                    ForEach(lights) { light in
                        Button(intent: WidgetToggleRoomIntent(roomID: light.id)) {
                            VStack(spacing: 4) {
                                RoomBubble(room: light, size: layout == .medium ? 40 : 44)
                                Text(light.name)
                                    .font(.caption2.weight(.semibold))
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.75)
                                if layout == .large {
                                    Text(light.isOn ? "\(light.brightness)%" : "Off")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(light.name), \(light.isOn ? "on" : "off")")
                    }
                }
                if !moods.isEmpty {
                    if layout == .large { Divider() }
                    MoodChips(moods: moods, columns: layout == .large ? 2 : 3, compact: layout == .medium)
                }
            }
        }
    }
}

/// Saved moods as small tappable chips.
struct MoodChips: View {
    let moods: [Mood]
    let columns: Int
    var compact = false

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: columns), spacing: 6) {
            ForEach(moods) { mood in
                Button(intent: WidgetMoodIntent(moodID: mood.id.uuidString)) {
                    HStack(spacing: 6) {
                        ZStack {
                            Circle().fill(AngularGradient(colors: mood.previewColors + [mood.previewColors.first ?? .orange], center: .center))
                            Image(systemName: mood.symbol)
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(.white)
                                .shadow(radius: 1)
                        }
                        .frame(width: compact ? 20 : 26, height: compact ? 20 : 26)
                        Text(mood.name)
                            .font(.caption2.weight(.semibold))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 6)
                    .frame(maxWidth: .infinity, minHeight: compact ? 30 : 38)
                    .background(Color.secondary.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }
}
