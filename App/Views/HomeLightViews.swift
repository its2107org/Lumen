import SwiftUI
import UIKit

extension HomeHub.Light {
    /// Roughly how the light looks now.
    var displayColor: Color {
        if showsColour { return Color(hue: hue / 360, saturation: min(1, saturation / 100), brightness: 1) }
        return warmth ? Color.kelvin(kelvin) : Color.kelvin(2700)
    }

    var summary: String {
        guard isOn else { return "Off" }
        let level = dimmable ? "\(brightness)%" : "On"
        if showsColour {
            let rgb = Color.rgb(hue: hue / 360, saturation: saturation / 100)
            return level + " · " + ColourNamer.name(red: rgb.red, green: rgb.green, blue: rgb.blue)
        }
        return warmth ? level + " · \(kelvin)K" : level
    }
}

/// A light that Lumen reaches through Apple Home (such as a Matter-only light). Tap the circle to switch it,
/// tap the tile for its controls.
struct HomeLightTile: View {
    let light: HomeHub.Light
    @State private var hub = HomeHub.shared
    @State private var router = Router.shared

    var body: some View {
        Button {
            guard ScrollGuard.allowsTap else { return }
            router.sheet = .homeLight(light.id)
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top) {
                    Button {
                        guard ScrollGuard.allowsTap else { return }
                        UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                        hub.setPower(light.id, on: !light.isOn)
                    } label: {
                        ZStack {
                            Circle()
                                .fill(light.isOn ? AnyShapeStyle(light.displayColor.gradient) : AnyShapeStyle(Color.secondary.opacity(0.18)))
                                .shadow(color: light.isOn ? light.displayColor.opacity(0.7) : .clear, radius: 10)
                            Image(systemName: "lightbulb.fill")
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(light.isOn ? Color.black.opacity(0.75) : Color.secondary)
                        }
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                    }
                    .buttonStyle(PressableStyle(scale: 0.88))
                    .accessibilityLabel(light.isOn ? "Turn off \(light.name)" : "Turn on \(light.name)")
                    Spacer()
                    if light.isOn && light.dimmable {
                        Text("\(light.brightness)%")
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .contentTransition(.numericText())
                    }
                }
                Spacer(minLength: 14)
                Text(light.name).font(.subheadline.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                Text(light.isOn ? (light.room.isEmpty ? "On" : light.room) : "Off").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 118, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(.regularMaterial)
                    .overlay {
                        if light.isOn {
                            RoundedRectangle(cornerRadius: 22, style: .continuous)
                                .fill(LinearGradient(colors: [light.displayColor.opacity(0.32), .clear], startPoint: .topLeading, endPoint: .bottomTrailing))
                        }
                    }
            }
        }
        .buttonStyle(PressableStyle())
        .animation(.smooth(duration: 0.25), value: light)
        .contextMenu {
            Button { hub.setPower(light.id, on: !light.isOn) } label: {
                Label(light.isOn ? "Turn off" : "Turn on", systemImage: "power")
            }
            if light.dimmable {
                ForEach([100, 50, 25, 10], id: \.self) { level in
                    Button { hub.setBrightness(light.id, level) } label: { Text("\(level)%") }
                }
            }
            Button { hub.setShown(light.id, false) } label: { Label("Hide from Lumen", systemImage: "eye.slash") }
        }
    }
}

/// Brightness, colour and warmth for a light reached through Apple Home.
struct HomeLightSheet: View {
    let id: String
    @State private var hub = HomeHub.shared
    @State private var showColour = false
    @Environment(\.dismiss) private var dismiss

    private static let swatches: [(hue: Double, saturation: Double)] = [
        (5, 90), (28, 100), (45, 85), (130, 75), (195, 100), (228, 85), (270, 80), (325, 75)
    ]
    private static let whites = WhitePreset.allCases.map(\.kelvin)

    var body: some View {
        NavigationStack {
            ScrollView {
                if let light = hub.light(id) {
                    VStack(spacing: 22) {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(light.name).font(.largeTitle.weight(.bold)).lineLimit(1).minimumScaleFactor(0.7)
                                Text(light.summary).font(.subheadline).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Toggle("Power", isOn: Binding(get: { light.isOn }, set: { hub.setPower(id, on: $0) }))
                                .labelsHidden()
                                .controlSize(.large)
                                .sensoryFeedback(.impact(weight: .medium), trigger: light.isOn)
                        }
                        .padding(.top, 4)
                        if light.dimmable {
                            BrightnessSlider(value: max(1, light.brightness), isOn: light.isOn, colors: [light.displayColor], lowest: 1,
                                             onChange: { hub.setBrightness(id, $0) }, onCommit: { hub.setBrightness(id, $0) })
                        }
                        if light.colour && light.warmth {
                            Picker("Mode", selection: $showColour) {
                                Text("White").tag(false)
                                Text("Colour").tag(true)
                            }
                            .pickerStyle(.segmented)
                        }
                        if light.colour && (showColour || !light.warmth) {
                            colour(light)
                        } else if light.warmth {
                            white(light)
                        }
                    }
                    .padding(.horizontal, 20)
                    .padding(.bottom, 30)
                } else {
                    ContentUnavailableView("Not in Apple Home", systemImage: "lightbulb.slash")
                }
            }
            .background(AmbientBackground(colors: hub.light(id).map { $0.isOn ? [$0.displayColor] : [] } ?? []))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close")
                }
            }
        }
        .homeFailureNotice()
        .presentationDragIndicator(.visible)
        .onAppear { showColour = hub.light(id)?.showsColour ?? false }
    }

    private func white(_ light: HomeHub.Light) -> some View {
        let range = (1_000_000 / max(1, light.miredRange.upperBound))...(1_000_000 / max(1, light.miredRange.lowerBound))
        return VStack(spacing: 20) {
            KelvinSlider(value: light.kelvin, range: range, isActive: light.isOn && !light.showsColour,
                         onChange: { hub.setWarmth(id, kelvin: $0) }, onCommit: { hub.setWarmth(id, kelvin: $0) })
            // Warmest first: deep ambers (if it does colour), then every white it can make.
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 5), spacing: 12) {
                if light.colour {
                    ForEach(WhitePreset.deepWarm) { shade in
                        Button {
                            let point = shade.hueSaturation
                            hub.setColour(id, hue: point.hue * 360, saturation: point.saturation * 100)
                        } label: {
                            Circle()
                                .fill(shade.color.gradient)
                                .frame(width: 46, height: 46)
                                .overlay(Circle().strokeBorder(Color.primary.opacity(0.1), lineWidth: 1))
                        }
                        .buttonStyle(PressableStyle(scale: 0.9))
                        .accessibilityLabel(shade.name)
                    }
                }
                ForEach(Self.whites.filter { range.contains($0) }, id: \.self) { kelvin in
                    Button { hub.setWarmth(id, kelvin: kelvin) } label: {
                        Circle()
                            .fill(Color.kelvin(kelvin).gradient)
                            .frame(width: 46, height: 46)
                            .overlay(Circle().strokeBorder(Color.primary.opacity(0.1), lineWidth: 1))
                    }
                    .buttonStyle(PressableStyle(scale: 0.9))
                    .accessibilityLabel(WhitePreset.name(for: kelvin))
                }
            }
        }
    }

    private func colour(_ light: HomeHub.Light) -> some View {
        let selection = light.showsColour ? Color.rgb(hue: light.hue / 360, saturation: light.saturation / 100) : nil
        return VStack(spacing: 24) {
            ColourWheel(
                selection: selection,
                onChange: { pick($0) },
                onCommit: { pick($0) }
            )
            .frame(maxWidth: 300)
            .frame(maxWidth: .infinity)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 8), spacing: 12) {
                ForEach(Self.swatches.indices, id: \.self) { index in
                    let swatch = Self.swatches[index]
                    Button { hub.setColour(id, hue: swatch.hue, saturation: swatch.saturation) } label: {
                        Circle()
                            .fill(Color(hue: swatch.hue / 360, saturation: swatch.saturation / 100, brightness: 1).gradient)
                            .aspectRatio(1, contentMode: .fit)
                            .overlay(Circle().strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
                    }
                    .buttonStyle(PressableStyle(scale: 0.88))
                }
            }
        }
    }

    private func pick(_ rgb: RGB) {
        let point = Color.hueSaturation(red: rgb.red, green: rgb.green, blue: rgb.blue)
        hub.setColour(id, hue: point.hue * 360, saturation: point.saturation * 100)
    }
}

/// "Lamp didn't respond", shown for a few seconds when Apple Home doesn't take a change (on the home
/// screen and on top of a light's controls).
struct HomeFailureNotice: ViewModifier {
    @State private var hub = HomeHub.shared

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if let name = hub.lastFailure {
                    Label("\(name) didn't respond", systemImage: "exclamationmark.circle")
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .background(.regularMaterial, in: Capsule())
                        .padding(.top, 6)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.snappy, value: hub.lastFailure)
    }
}

extension View {
    func homeFailureNotice() -> some View { modifier(HomeFailureNotice()) }
}
