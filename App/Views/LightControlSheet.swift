import SwiftUI

enum ControlTab: String, CaseIterable, Identifiable, Hashable {
    case white = "White"
    case colour = "Colour"
    case scenes = "Scenes"

    var id: Self { self }
}

/// Controls for one light, a room, or every light.
struct LightControlSheet: View {
    let ids: [String]
    let title: String
    let roomID: UUID?
    let initialTab: ControlTab?

    @State private var model = LightsModel.shared
    @State private var hub = HomeHub.shared
    @State private var tab: ControlTab = .white
    @Environment(\.dismiss) private var dismiss

    private var lights: [Bulb] { model.bulbs(ids) }
    /// Apple Home lights in this room (a Matter-only lamp, say): the room's controls change them too.
    private var homeLights: [HomeHub.Light] {
        guard let roomID, let room = model.rooms.first(where: { $0.id == roomID }) else { return [] }
        return hub.inRoom(room.name)
    }
    private var homeIDs: [String] { homeLights.map(\.id) }
    private var kinds: Set<LightKind> { Set(lights.map(\.kind)) }
    /// The light whose settings the controls show (the first one that's on).
    private var lead: Bulb? { lights.first { $0.state.on } ?? lights.first }
    private var state: LightState { lead?.state ?? .default }
    /// For a room: only what its switch switches (not a plug left out of it), so the switch never snaps back.
    private var isOn: Bool {
        if roomID == nil { return lights.contains { $0.state.on } || homeLights.contains(where: \.isOn) }
        return lights.contains { $0.state.on && $0.includedInAllOff } || homeLights.contains { $0.isOn && (!$0.isPlug || hub.inAllOff($0)) }
    }
    /// For the scenes list: a light that plays scenes (not the Govee lamp or a plug), so the current one shows.
    private var sceneState: LightState { (lights.first { $0.state.on && $0.kind.hasScenes } ?? lead)?.state ?? .default }
    /// Below 10% where any of these lights can go there (scenes stop at 10).
    private var lowestBrightness: Int {
        // Based on the lights that can go lower (a scene or white-only light mustn't snap the whole room back to 10).
        let dimmable = lights.filter { light in
            guard light.kind.hasBrightness else { return false }
            if case .scene = light.state.mode { return false }
            return true
        }
        return dimmable.map(\.lowestBrightness).min() ?? 10
    }

    /// Each light's level when a drag began, so a room dims in proportion: lights set dimmer than the
    /// others stay dimmer, and dragging back up returns them to exactly where they were.
    @State private var dragStart: (lead: Int, levels: [String: Int])?

    /// What the slider shows: the brightest lit light that dims (not a plug), or the lead's level.
    private var anchorLevel: Int {
        let levels = lights.filter { $0.state.on && $0.kind.hasBrightness }.map(\.state.brightness)
            + homeLights.filter { $0.isOn && $0.dimmable }.map(\.brightness)
        return levels.max() ?? state.brightness
    }

    private func levels(_ level: Int) -> [String: LightChange] {
        let lit = lights.filter { $0.state.on && $0.kind.hasBrightness }.map { ($0.id, $0.state.brightness) }
            + homeLights.filter { $0.isOn && $0.dimmable }.map { ($0.id, $0.brightness) }
        let all = ids + homeIDs
        guard all.count > 1 else {
            return Dictionary(all.map { ($0, LightChange.brightness(level)) }, uniquingKeysWith: { a, _ in a })
        }
        // Taken on the drag's first move, before anything changes (Apple Home lights only change on letting
        // go, so levels read mid-drag would be mixed).
        if dragStart == nil {
            // Anchored on the brightest, so the slider moves it exactly and every other light keeps
            // its share below it (never pushed past 100%, so dragging back returns each exactly).
            dragStart = (max(1, anchorLevel), Dictionary(lit, uniquingKeysWith: { a, _ in a }))
        }
        guard let start = dragStart else { return [:] }
        return LightsModel.roomLevels(ids: all, startLevels: start.levels, lead: start.lead, level: level).mapValues { .brightness($0) }
    }

    /// Wi-Fi lights get the change as it's dragged; Apple Home lights once, when the drag ends.
    private func commitLevels(_ level: Int) {
        let changes = levels(level)
        let home = Set(homeIDs)
        model.commit(changes.filter { !home.contains($0.key) })
        let homeLevels = changes.compactMapValues { change -> Int? in
            if case .brightness(let value) = change { return value } else { return nil }
        }.filter { home.contains($0.key) }
        model.applyToHomeLights(.brightness(level), ids: Array(homeLevels.keys), levels: homeLevels)
    }

    private var tabs: [ControlTab] {
        var tabs: [ControlTab] = []
        if kinds.contains(where: \.hasWhiteTuning) || homeLights.contains(where: \.warmth) { tabs.append(.white) }
        if kinds.contains(where: \.hasColour) || homeLights.contains(where: \.colour) { tabs.append(.colour) }
        if kinds.contains(where: \.hasScenes) { tabs.append(.scenes) }
        return tabs
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 22) {
                    header
                    if kinds.contains(where: \.hasBrightness) || homeLights.contains(where: \.dimmable) {
                        BrightnessSlider(
                            value: anchorLevel,
                            isOn: isOn,
                            colors: state.displayColors,
                            darkFill: state.isDarkColour,
                            lowest: lowestBrightness,
                            onChange: { let home = Set(homeIDs); model.preview(levels($0).filter { !home.contains($0.key) }) },
                            onCommit: { commitLevels($0); dragStart = nil }
                        )
                    }
                    if tabs.count > 1 {
                        Picker("Mode", selection: $tab) {
                            ForEach(tabs) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                    }
                    // A plug (or a plain dimmable bulb) has no white, colour or scene choices: show none.
                    if !tabs.isEmpty {
                    Group {
                        switch tab {
                        case .white: whiteControls
                        case .colour: ColourControls(ids: ids, homeIDs: homeIDs, state: state)
                        case .scenes: ScenePicker(ids: ids, kinds: kinds, state: sceneState)
                        }
                    }
                    .transition(.opacity)
                    }
                    if ids.count + homeIDs.count > 1 { membersList }
                }
                .padding(.horizontal, 20)
                .padding(.bottom, 30)
                .animation(.smooth(duration: 0.25), value: tab)
            }
            .background(AmbientBackground(colors: isOn ? state.displayColors : []))
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button { dismiss() } label: { Image(systemName: "xmark") }
                        .accessibilityLabel("Close")
                }
            }
        }
        .homeFailureNotice()
        .presentationDragIndicator(.visible)
        // A drag cut short (sheet closed mid-drag) never commits; don't carry its starting levels over.
        .onDisappear { dragStart = nil }
        .onAppear {
            if let initialTab, tabs.contains(initialTab) {
                tab = initialTab
            } else {
                tab = defaultTab
            }
        }
    }

    private var defaultTab: ControlTab {
        switch state.mode {
        case .colour where tabs.contains(.colour): .colour
        case .scene where tabs.contains(.scenes): .scenes
        default: tabs.first ?? .white
        }
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 14) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.largeTitle.weight(.bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .contentTransition(.opacity)
            }
            Spacer()
            Toggle("Power", isOn: Binding(get: { isOn }, set: {
                // A room's switch leaves out plugs not chosen to switch with it (a single light's sheet doesn't).
                model.apply(.power($0), to: roomID == nil ? ids : model.bulbs(ids).filter(\.includedInAllOff).map(\.id))
                model.applyToHomeLights(.power($0), ids: homeLights.filter { !$0.isPlug || hub.inAllOff($0) }.map(\.id))
            }))
                .labelsHidden()
                .controlSize(.large)
                .sensoryFeedback(.impact(weight: .medium), trigger: isOn)
        }
        .padding(.top, 4)
    }

    private var subtitle: String {
        if lights.allSatisfy({ !$0.reachable }) && homeLights.isEmpty { return lights.allSatisfy(\.longMissing) ? "Not responding" : "Reconnecting…" }
        if !isOn { return "Off" }
        let onCount = lights.filter { $0.state.on }.count + homeLights.filter(\.isOn).count
        let total = lights.count + homeLights.count
        let prefix = total > 1 ? "\(onCount) of \(total) on · " : ""
        return prefix + state.summary
    }

    // MARK: White

    private var kelvinRange: ClosedRange<Int> {
        let tunable = lights.filter { $0.kind.hasWhiteTuning }
        let low = tunable.map(\.minKelvin).min() ?? 2200
        let high = tunable.map(\.maxKelvin).max() ?? 6500
        return low...max(low + 100, high)
    }

    private var currentKelvin: Int? {
        if case .white(let kelvin) = state.mode { return kelvin }
        return nil
    }

    private var whiteControls: some View {
        VStack(spacing: 20) {
            KelvinSlider(
                value: currentKelvin ?? 2700,
                range: kelvinRange,
                isActive: currentKelvin != nil && isOn,
                onChange: { model.preview(.mode(.white(kelvin: $0)), to: ids) },
                onCommit: {
                    model.commit(.mode(.white(kelvin: $0)), to: ids)
                    model.applyToHomeLights(.mode(.white(kelvin: $0)), ids: homeIDs)
                }
            )
            // Warmest first: deep ambers (colour bulbs) then every white, down to cool daylight.
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 4), spacing: 14) {
                if kinds.contains(where: \.hasColour) || homeLights.contains(where: \.colour) {
                    ForEach(WhitePreset.deepWarm) { shade in
                        let selected = state.mode == shade.mode
                        shadeButton(name: shade.name, color: shade.color, selected: selected) {
                            let change = LightChange.mode(shade.mode)
                            model.apply(change, to: ids)
                            model.applyToHomeLights(change, ids: homeIDs)
                        }
                    }
                }
                let shownWhites = WhitePreset.allCases.filter { kelvinRange.contains($0.kelvin) || $0 == .candle || $0 == .cool }
                // Only the nearest white is marked (they're as little as 300 K apart), and only when close.
                let nearestWhite = currentKelvin.flatMap { now in
                    shownWhites.min { abs($0.kelvin - now) < abs($1.kelvin - now) }.flatMap { abs($0.kelvin - now) <= 250 ? $0 : nil }
                }
                ForEach(shownWhites) { preset in
                    let selected = nearestWhite == preset
                    shadeButton(name: preset.name, color: Color.kelvin(preset.kelvin), selected: selected) {
                        let change = LightChange.mode(.white(kelvin: min(kelvinRange.upperBound, max(kelvinRange.lowerBound, preset.kelvin))))
                        model.apply(change, to: ids)
                        model.applyToHomeLights(change, ids: homeIDs)
                    }
                }
            }
        }
    }

    private func shadeButton(name: String, color: Color, selected: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Circle()
                    .fill(color.gradient)
                    .frame(width: 48, height: 48)
                    .overlay(Circle().strokeBorder(Color.primary.opacity(selected ? 0.9 : 0.08), lineWidth: selected ? 3 : 1))
                    .shadow(color: color.opacity(0.6), radius: selected ? 10 : 0)
                Text(name)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .buttonStyle(PressableStyle(scale: 0.9))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    // MARK: Lights in a room

    private var membersList: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Lights")
                .font(.headline)
            VStack(spacing: 0) {
                ForEach(lights) { bulb in
                    HStack(spacing: 12) {
                        Circle()
                            .fill(bulb.state.on && bulb.reachable ? AnyShapeStyle(bulb.state.displayColor.gradient) : AnyShapeStyle(Color.secondary.opacity(0.2)))
                            .frame(width: 30, height: 30)
                            .overlay(Image(systemName: bulb.symbol).font(.caption.weight(.bold)).foregroundStyle(bulb.state.on ? Color.black.opacity(0.7) : .secondary))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(bulb.name).font(.body)
                            Text(bulb.reachable ? (bulb.state.on ? "\(bulb.state.brightness)% · \(bulb.state.summary)" : "Off") : bulb.statusLine)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle(bulb.name, isOn: Binding(get: { bulb.state.on }, set: { model.apply(.power($0), to: [bulb.id]) }))
                            .labelsHidden()
                    }
                    .padding(.vertical, 10)
                    .padding(.horizontal, 14)
                    if bulb.id != lights.last?.id || !homeLights.isEmpty { Divider().padding(.leading, 56) }
                }
                ForEach(homeLights) { light in
                    HStack(spacing: 12) {
                        Circle()
                            .fill(light.isOn ? AnyShapeStyle(Color.accentColor.gradient) : AnyShapeStyle(Color.secondary.opacity(0.2)))
                            .frame(width: 30, height: 30)
                            .overlay(Image(systemName: light.isPlug ? "powerplug.fill" : "lightbulb.fill").font(.caption.weight(.bold)).foregroundStyle(light.isOn ? Color.black.opacity(0.7) : .secondary))
                        VStack(alignment: .leading, spacing: 1) {
                            Text(light.name).font(.body)
                            Text(light.isOn ? (light.dimmable ? "\(light.brightness)%" : "On") : "Off")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Toggle(light.name, isOn: Binding(get: { light.isOn }, set: { hub.setPower(light.id, on: $0) }))
                            .labelsHidden()
                    }
                    .padding(.vertical, 10)
                    .padding(.horizontal, 14)
                    if light.id != homeLights.last?.id { Divider().padding(.leading, 56) }
                }
            }
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .padding(.top, 6)
    }
}

// MARK: - Sliders

/// A big, chunky brightness slider in the style of Control Centre.
struct BrightnessSlider: View {
    let value: Int
    let isOn: Bool
    let colors: [Color]
    var darkFill = false
    /// The dimmest setting allowed (10, or 1 for lights that can go lower).
    var lowest = 10
    let onChange: (Int) -> Void
    let onCommit: (Int) -> Void

    @State private var dragValue: Double?
    @State private var startValue: Double = 0
    /// Cleared however a drag ends, including when scrolling takes the touch over (onEnded isn't called then).
    @GestureState private var touching = false

    private var shown: Double { dragValue ?? Double(value) }

    var body: some View {
        GeometryReader { geo in
            let width = geo.size.width
            let fraction = min(1, max(0, (shown - Double(lowest)) / Double(max(1, 100 - lowest))))
            ZStack(alignment: .leading) {
                Rectangle().fill(.regularMaterial)
                Rectangle()
                    .fill(LinearGradient(colors: isOn ? colors.map { $0.opacity(0.95) } : [Color.secondary.opacity(0.35)],
                                         startPoint: .leading, endPoint: .trailing))
                    .frame(width: max(56, width * (0.12 + 0.88 * fraction)))
                HStack {
                    Image(systemName: shown < 40 ? "sun.min.fill" : "sun.max.fill")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(isOn ? (darkFill ? Color.white : Color.black.opacity(0.72)) : Color.secondary)
                    Spacer()
                    Text("\(Int(shown.rounded()))%")
                        .font(.title3.weight(.semibold).monospacedDigit())
                        .contentTransition(.numericText())
                        // The number sits on the filled part only near full brightness.
                        .foregroundStyle(isOn && fraction > 0.85 ? (darkFill ? Color.white : Color.black.opacity(0.72)) : Color.primary)
                }
                .padding(.horizontal, 20)
            }
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($touching) { _, state, _ in state = true }
                    .onChanged { drag in
                        // Ignore touches before the slider has a real width (avoids dividing by zero).
                        guard width >= 1, width.isFinite, drag.translation.width.isFinite else { return }
                        // An off light starts from its dimmest, so touching the slider at night never
                        // flashes it on at its old (often full) brightness.
                        let base = dragValue == nil ? (isOn ? Double(value) : Double(lowest)) : startValue
                        if dragValue == nil { startValue = base }
                        let delta = drag.translation.width / width * Double(max(0, 100 - lowest))
                        let next = min(100, max(Double(lowest), base + delta))
                        guard next.isFinite else { return }
                        if Int(next.rounded()) != Int(shown.rounded()) {
                            onChange(Int(next.rounded()))
                        }
                        dragValue = next
                    }
                    .onEnded { _ in
                        if let dragValue { onCommit(Int(dragValue.rounded())) }
                        dragValue = nil
                    }
            )
        }
        .frame(height: 68)
        // A drag cut short still sends where it got to, and the slider doesn't stay stuck there.
        .onChange(of: touching) { _, now in
            if !now, let dragValue { onCommit(Int(dragValue.rounded())); self.dragValue = nil }
        }
        // A light tick every 10 per cent, like a physical dimmer.
        .sensoryFeedback(.selection, trigger: dragValue.map { Int($0.rounded()) / 10 } ?? -1)
        .accessibilityElement()
        .accessibilityLabel("Brightness")
        .accessibilityValue("\(value) per cent")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: onCommit(min(100, value + 10))
            case .decrement: onCommit(max(lowest, value - 10))
            @unknown default: break
            }
        }
    }
}

/// Warm to cool white.
struct KelvinSlider: View {
    let value: Int
    let range: ClosedRange<Int>
    let isActive: Bool
    let onChange: (Int) -> Void
    let onCommit: (Int) -> Void

    @State private var dragValue: Double?
    @GestureState private var touching = false

    private var shown: Double { dragValue ?? Double(min(range.upperBound, max(range.lowerBound, value))) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            GeometryReader { geo in
                let width = geo.size.width
                let track = width - 44
                let span = Double(range.upperBound - range.lowerBound)
                let fraction = span > 0 ? min(1, max(0, (shown - Double(range.lowerBound)) / span)) : 0
                let stops = stride(from: range.lowerBound, through: range.upperBound, by: max(100, (range.upperBound - range.lowerBound) / 8)).map { Color.kelvin($0) }
                ZStack(alignment: .leading) {
                    Capsule().fill(LinearGradient(colors: stops, startPoint: .leading, endPoint: .trailing))
                    Circle()
                        .fill(Color.kelvin(Int(shown)))
                        .overlay(Circle().strokeBorder(.white, lineWidth: 4))
                        .shadow(color: .black.opacity(0.25), radius: 4, y: 1)
                        .frame(width: 44, height: 44)
                        .offset(x: max(0, track) * fraction)
                        .opacity(isActive || dragValue != nil ? 1 : 0.35)
                }
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .updating($touching) { _, state, _ in state = true }
                        .onChanged { drag in
                            // Ignore touches when there isn't room for a track beyond the handle.
                            guard track >= 1, track.isFinite, drag.location.x.isFinite else { return }
                            let position = min(1, max(0, (drag.location.x - 22) / track))
                            let kelvin = Double(range.lowerBound) + position * span
                            let snapped = (kelvin / 50).rounded() * 50
                            guard snapped.isFinite else { return }
                            if Int(snapped) != Int(shown) { onChange(Int(snapped)) }
                            dragValue = snapped
                        }
                        .onEnded { _ in
                            if let dragValue { onCommit(Int(dragValue)) }
                            dragValue = nil
                        }
                )
            }
            .frame(height: 44)
            .sensoryFeedback(.selection, trigger: dragValue.map { Int($0) / 500 } ?? -1)
            .onChange(of: touching) { _, now in
                if !now, let dragValue { onCommit(Int(dragValue)); self.dragValue = nil }
            }
            HStack {
                Text("Warm")
                Spacer()
                Text("\(Int(shown))K")
                    .monospacedDigit()
                    .opacity(isActive || dragValue != nil ? 1 : 0)
                Spacer()
                Text("Cool")
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(.secondary)
        }
        .accessibilityElement()
        .accessibilityLabel("Warmth")
        .accessibilityValue("\(value) kelvin")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: onCommit(min(range.upperBound, value + 300))
            case .decrement: onCommit(max(range.lowerBound, value - 300))
            @unknown default: break
            }
        }
    }
}
