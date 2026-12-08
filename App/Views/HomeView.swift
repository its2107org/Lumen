import SwiftUI
import UIKit

/// Remembers when the page last moved, so a finger that was scrolling (or stopping a scroll) doesn't also
/// switch a light.
@MainActor
enum ScrollGuard {
    static var moving = false
    static var lastMoved = Date.distantPast

    static func moved() { lastMoved = Date() }

    static func phase(_ phase: ScrollPhase) {
        moving = phase != .idle
        lastMoved = Date()
    }

    /// True when a tap is a real tap, not the end of a scroll.
    static var allowsTap: Bool { !moving && Date().timeIntervalSince(lastMoved) > 0.35 }
}

struct HomeView: View {
    @State private var model = LightsModel.shared
    @State private var router = Router.shared
    @State private var hub = HomeHub.shared

    private let columns = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 28) {
                    if model.hasUnseenFinds && !model.waiting.isEmpty {
                        foundBanner
                            .transition(.move(edge: .top).combined(with: .opacity))
                    } else if !model.newLightIDs.isEmpty {
                        newLightsBanner
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                    if let problem = model.networkProblem {
                        networkBanner(problem)
                    } else if !model.lightsNeedingPermission.isEmpty {
                        permissionBanner
                    }
                    if let wake = hub.nextWakeUp {
                        WakeUpCard(automation: wake)
                    }
                    moodsRow
                    if !model.home.unassigned.isEmpty && !model.rooms.isEmpty {
                        setUpBanner
                    }
                    ForEach(model.rooms) { room in
                        let lights = model.bulbs(in: room)
                        if !lights.isEmpty {
                            roomSection(room: room, lights: lights)
                        }
                    }
                    let others = model.home.unassigned
                    if !others.isEmpty {
                        roomSection(room: nil, lights: others)
                    }
                    let roomNames = Set(model.rooms.filter { !model.bulbs(in: $0).isEmpty }.map { $0.name.lowercased() })
                    let homeLights = hub.homeOnlyLights.filter { !roomNames.contains($0.room.lowercased()) }
                    if !homeLights.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Apple Home").font(.title3.weight(.semibold))
                            LazyVGrid(columns: columns, spacing: 12) {
                                ForEach(homeLights) { HomeLightTile(light: $0) }
                            }
                        }
                    }
                    if !hub.plugs.isEmpty {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("Plugs").font(.title3.weight(.semibold))
                            LazyVGrid(columns: columns, spacing: 12) {
                                ForEach(hub.plugs) { PlugTile(plug: $0) }
                            }
                        }
                    }
                    if model.bulbs.isEmpty {
                        noLightsCard
                    } else if model.rooms.isEmpty {
                        setUpBanner
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 40)
                .animation(.smooth, value: model.newLightIDs)
            }
            .onScrollPhaseChange { _, phase in ScrollGuard.phase(phase) }
            .background(AmbientBackground(colors: litColors))
            .overlay(alignment: .bottom) {
                if model.undoAllOff != nil {
                    Button { model.undoLastAllOff() } label: {
                        Label("All off · Undo", systemImage: "arrow.uturn.backward")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 20)
                            .padding(.vertical, 12)
                            .background(.regularMaterial, in: Capsule())
                            .shadow(color: .black.opacity(0.15), radius: 12, y: 4)
                    }
                    .buttonStyle(PressableStyle())
                    .padding(.bottom, 12)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.snappy, value: model.undoAllOff != nil)
            .navigationTitle("Lumen")
            .task {
                hub.start()
                // Once Apple Home has answered, match up any lights that show twice.
                for _ in 0..<30 where hub.status != .ready { try? await Task.sleep(for: .milliseconds(500)) }
                try? await Task.sleep(for: .seconds(3))
                await HomeMatcher.run()
            }
            .refreshable { await model.refreshNow(); hub.refreshIfStarted() }
            .toolbar {
                ToolbarItemGroup(placement: .topBarLeading) {
                    Button { router.sheet = .settings } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("Settings")
                    Button { router.sheet = .automations } label: {
                        Image(systemName: "clock.arrow.2.circlepath")
                    }
                    .accessibilityLabel("Automations")
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    Menu {
                        Button { router.sheet = .newMood } label: { Label("Save a mood", systemImage: "sparkles") }
                        Button { router.sheet = .newRoom } label: { Label("Add a room", systemImage: "square.split.bottomrightquarter") }
                        Button { router.sheet = .setUpLights } label: { Label("Name and arrange lights", systemImage: "lightbulb.2") }
                        Button { router.sheet = .automations } label: { Label("Wake-up light, timers and more", systemImage: "clock.arrow.2.circlepath") }
                        Divider()
                        Button { router.sheet = .findLights } label: { Label("Find lights on my Wi-Fi", systemImage: "magnifyingglass") }
                        Button { Task { await HomeHub.shared.addLight(); try? await Task.sleep(for: .seconds(3)); router.sheet = .findLights } } label: { Label("Set up a brand-new light", systemImage: "qrcode.viewfinder") }
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("Add")
                    Button { model.allOff() } label: {
                        Image(systemName: "power")
                    }
                    .disabled(!model.anyOn)
                    .accessibilityLabel("All lights off")
                }
            }
        }
    }

    private var litColors: [Color] {
        let lit = model.bulbs.filter { $0.state.on && $0.reachable }
        var colors: [Color] = []
        for bulb in lit { for color in bulb.state.displayColors where !colors.contains(color) { colors.append(color) } }
        return Array(colors.prefix(4))
    }

    // MARK: Moods

    private var moodsRow: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Moods")
                .font(.title3.weight(.semibold))
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 10) {
                    ForEach(model.moods) { mood in
                        Button { if ScrollGuard.allowsTap { model.applyMood(mood) } } label: { MoodChip(mood: mood, isActive: model.isShowing(mood)) }
                            .buttonStyle(PressableStyle())
                            .contextMenu {
                                Button { router.sheet = .editMood(mood.id) } label: { Label("Edit", systemImage: "pencil") }
                                Button(role: .destructive) { model.deleteMood(mood) } label: { Label("Delete", systemImage: "trash") }
                            }
                    }
                    Button { router.sheet = .newMood } label: {
                        Label(model.moods.isEmpty ? "New mood" : "New", systemImage: "plus")
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 16)
                            .frame(height: 52)
                            .background(.thinMaterial, in: Capsule())
                    }
                    .buttonStyle(PressableStyle())
                }
                .padding(.vertical, 2)
            }
            .scrollClipDisabled()
            .onScrollPhaseChange { _, phase in ScrollGuard.phase(phase) }
        }
    }

    // MARK: Rooms

    private func roomSection(room: Room?, lights: [Bulb]) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            RoomHeader(room: room, lights: lights)
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(lights) { bulb in
                    LightTile(bulb: bulb)
                }
                // Lights reached through Apple Home join the room of the same name.
                if let room {
                    ForEach(hub.homeOnlyLights.filter { $0.room.lowercased() == room.name.lowercased() }) { HomeLightTile(light: $0) }
                }
            }
        }
    }

    @State private var addingAddress = false
    @State private var address = ""

    private var noLightsCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(model.isSearching ? "Looking for lights…" : "No lights yet")
                .font(.headline)
            if let message = model.lastSearchMessage, !model.isSearching {
                Text(message).font(.subheadline).foregroundStyle(.secondary)
            }
            if !WizLink.lastSearchReport.isEmpty {
                Text(WizLink.lastSearchReport)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
            }
            Button { router.sheet = .findLights } label: {
                Label("Find lights on my Wi-Fi", systemImage: "magnifyingglass")
            }
            Button { Task { await HomeHub.shared.addLight(); try? await Task.sleep(for: .seconds(3)); router.sheet = .findLights } } label: {
                Label("Set up a brand-new light", systemImage: "qrcode.viewfinder")
            }
            Button { addingAddress = true } label: {
                Label("Add a light by its address", systemImage: "number")
            }
        }
        .font(.subheadline.weight(.semibold))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .alert("Add a light", isPresented: $addingAddress) {
            TextField("For example 192.168.1.40", text: $address)
                .keyboardType(.decimalPad)
            Button("Add") {
                let value = address.trimmingCharacters(in: .whitespaces)
                address = ""
                Task { await model.findLights(extraAddress: value) }
            }
            Button("Cancel", role: .cancel) {}
        }
    }

    private func networkBanner(_ problem: LightsModel.NetworkProblem) -> some View {
        let viaHome = problem == .offWiFi && model.bulbs.contains { hub.twin(for: $0) != nil }
        return HStack(spacing: 14) {
            Image(systemName: viaHome ? "house.fill" : "wifi.exclamationmark")
                .font(.title2)
                .foregroundStyle(viaHome ? Color.accentColor : .orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(viaHome ? "Away · through Apple Home" : problem == .offWiFi ? "This phone isn't on Wi-Fi" : "No access to local network")
                    .font(.subheadline.weight(.semibold))
                if problem == .localNetworkBlocked {
                    Text("Turn on Local Network in Settings")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            if problem == .localNetworkBlocked {
                Button("Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
            }
        }
        .padding(16)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var permissionBanner: some View {
        let count = model.lightsNeedingPermission.count
        return HStack(spacing: 14) {
            Image(systemName: "lock.fill")
                .font(.title2)
                .foregroundStyle(.orange)
            VStack(alignment: .leading, spacing: 2) {
                Text(count == 1 ? "1 light needs WiZ permission" : "\(count) lights need WiZ permission")
                    .font(.subheadline.weight(.semibold))
            }
            Spacer()
            Button("Fix") { router.sheet = .checkLights }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
        }
        .padding(16)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var foundBanner: some View {
        let count = model.waiting.count
        return HStack(spacing: 14) {
            Image(systemName: "sparkles")
                .font(.title2)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(count == 1 ? "New light on your Wi-Fi" : "\(count) new lights on your Wi-Fi")
                    .font(.subheadline.weight(.semibold))
            }
            Spacer()
            Button("Review") { router.sheet = .findLights }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
            Button { model.markFindsSeen() } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
            }
            .accessibilityLabel("Dismiss")
        }
        .padding(16)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var newLightsBanner: some View {
        let count = model.newLightIDs.count
        return HStack(spacing: 14) {
            Image(systemName: "sparkles")
                .font(.title2)
                .foregroundStyle(.tint)
            VStack(alignment: .leading, spacing: 2) {
                Text(count == 1 ? "New light found" : "\(count) new lights found")
                    .font(.subheadline.weight(.semibold))
            }
            Spacer()
            Button("Set up") { router.sheet = .setUpLights }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
            Button { model.dismissNewLights() } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 28, height: 28)
            }
            .accessibilityLabel("Dismiss")
        }
        .padding(16)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
    }

    private var setUpBanner: some View {
        Button { router.sheet = .setUpLights } label: {
            HStack(spacing: 14) {
                Image(systemName: "square.grid.2x2.fill")
                    .font(.title2)
                    .foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Set up lights")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .foregroundStyle(.tertiary)
            }
            .padding(16)
            .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        }
        .buttonStyle(PressableStyle())
    }
}

// MARK: - Pieces

/// A room's name, how many lights are on, its power button, and a sideways slide to dim the whole room.
struct RoomHeader: View {
    let room: Room?
    let lights: [Bulb]
    @State private var model = LightsModel.shared
    @State private var router = Router.shared
    @State private var dragStart: Int?
    @State private var dragLevel = 0
    @State private var width: CGFloat = 300
    @State private var suppressTap = false

    private var ids: [String] { lights.map(\.id) }
    private var lit: [Bulb] { lights.filter { $0.state.on && $0.kind.hasBrightness } }
    private var level: Int { lit.isEmpty ? 0 : lit.map(\.state.brightness).reduce(0, +) / lit.count }

    var body: some View {
        let onCount = lights.filter { $0.state.on }.count
        HStack(spacing: 10) {
            Button {
                guard !suppressTap, ScrollGuard.allowsTap else { return }
                router.openRoom(room)
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: room?.symbol ?? "lightbulb.2")
                        .font(.headline)
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(room?.name ?? "Other lights")
                            .font(.title3.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text(dragStart != nil ? "\(dragLevel)%" : onCount == 0 ? "All off" : onCount == lights.count ? (lit.isEmpty ? "All on" : "All on · \(level)%") : "\(onCount) of \(lights.count) on")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .contentTransition(.numericText())
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Spacer()
            PowerButton(isOn: onCount > 0) { if !suppressTap && ScrollGuard.allowsTap { model.toggle(ids) } }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
        .simultaneousGesture(
            DragGesture(minimumDistance: 12)
                .onChanged { drag in
                    ScrollGuard.moved()
                    guard lights.contains(where: \.kind.hasBrightness) else { return }
                    if dragStart == nil {
                        guard abs(drag.translation.width) > abs(drag.translation.height) * 1.5 else { return }
                        dragStart = lit.isEmpty ? 10 : level
                        suppressTap = true
                    }
                    guard let start = dragStart else { return }
                    let next = min(100, max(10, start + Int(drag.translation.width / max(1, width) * 100)))
                    if next != dragLevel {
                        dragLevel = next
                        model.preview(.brightness(next), to: ids)
                    }
                }
                .onEnded { _ in
                    guard dragStart != nil else { return }
                    dragStart = nil
                    model.commit(.brightness(dragLevel), to: ids)
                    Task { try? await Task.sleep(for: .milliseconds(350)); suppressTap = false }
                }
        )
        .sensoryFeedback(.selection, trigger: dragStart == nil ? -1 : dragLevel / 10)
        .contextMenu {
            QuickLooks(ids: ids, kinds: Set(lights.map(\.kind)))
        }
    }
}

/// Quick brightness and white choices for a long press.
struct QuickLooks: View {
    let ids: [String]
    let kinds: Set<LightKind>
    @State private var model = LightsModel.shared

    var body: some View {
        if kinds.contains(where: \.hasBrightness) {
            Section {
                ForEach([100, 50, 25, 10], id: \.self) { level in
                    Button { model.apply(.brightness(level), to: ids) } label: { Text("\(level)%") }
                }
            }
        }
        if kinds.contains(where: \.hasWhiteTuning) {
            Section {
                ForEach([WhitePreset.candle, .warm, .neutral, .daylight]) { preset in
                    Button { model.apply(.mode(.white(kelvin: preset.kelvin)), to: ids) } label: { Text(preset.name) }
                }
            }
        }
    }
}

/// The next wake-up light, with a switch, on the home screen.
struct WakeUpCard: View {
    let automation: Automation
    @State private var hub = HomeHub.shared
    @State private var router = Router.shared

    var body: some View {
        HStack(spacing: 14) {
            Button { router.sheet = .automations } label: {
                HStack(spacing: 14) {
                    Image(systemName: "sunrise.fill")
                        .font(.title2)
                        .symbolRenderingMode(.multicolor)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Wake-up · \(automation.time)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        Text("\(automation.dayText) · \(hub.names(for: automation.lightIDs))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Toggle("Wake-up", isOn: Binding(get: { automation.enabled }, set: { on in Task { await hub.setEnabled(automation, on) } }))
                .labelsHidden()
        }
        .padding(16)
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .onAppear { hub.start() }
    }
}

/// A plug or switch from Apple Home: tap to switch on or off.
struct PlugTile: View {
    let plug: HomeHub.Light
    @State private var hub = HomeHub.shared

    var body: some View {
        Button {
            guard ScrollGuard.allowsTap else { return }
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
            hub.setPower(plug.id, on: !plug.isOn)
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                ZStack {
                    Circle().fill(plug.isOn ? AnyShapeStyle(Color.accentColor.gradient) : AnyShapeStyle(Color.secondary.opacity(0.18)))
                    Image(systemName: "powerplug.fill")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(plug.isOn ? Color.black.opacity(0.75) : Color.secondary)
                }
                .frame(width: 44, height: 44)
                Spacer(minLength: 14)
                Text(plug.name).font(.subheadline.weight(.semibold)).foregroundStyle(.primary).lineLimit(1)
                Text(plug.isOn ? "On" : "Off").font(.caption).foregroundStyle(.secondary)
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 118, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(.regularMaterial))
        }
        .buttonStyle(PressableStyle())
        .accessibilityLabel(plug.isOn ? "Turn off \(plug.name)" : "Turn on \(plug.name)")
    }
}

struct LightTile: View {
    let bulb: Bulb
    @State private var model = LightsModel.shared
    @State private var router = Router.shared
    @State private var renaming = false
    @State private var newName = ""
    /// Sliding a finger sideways across a tile dims or brightens it, as in Control Centre.
    @State private var dragStart: Int?
    @State private var dragLevel = 0
    @State private var tileWidth: CGFloat = 170
    /// After a slide, lifting the finger shouldn't also count as a tap.
    @State private var suppressTap = false

    private var isLit: Bool { bulb.state.on && bulb.reachable }
    /// Shown only if a light takes a while to confirm, so quick taps don't flicker.
    @State private var slowToConfirm = false
    private var isSending: Bool { model.sending.contains(bulb.id) }

    private var dimDrag: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { drag in
                ScrollGuard.moved()
                guard bulb.kind.hasBrightness else { return }
                if dragStart == nil {
                    // Only sideways movement; up and down still scrolls the page.
                    guard abs(drag.translation.width) > abs(drag.translation.height) * 1.5 else { return }
                    dragStart = bulb.state.on ? bulb.state.brightness : 10
                    suppressTap = true
                }
                guard let start = dragStart else { return }
                let level = min(100, max(10, start + Int((drag.translation.width / max(1, tileWidth)) * 100)))
                if level != dragLevel || !bulb.state.on {
                    dragLevel = level
                    model.preview(.brightness(level), to: [bulb.id])
                }
            }
            .onEnded { _ in
                guard dragStart != nil else { return }
                dragStart = nil
                model.commit(.brightness(dragLevel), to: [bulb.id])
                Task { try? await Task.sleep(for: .milliseconds(350)); suppressTap = false }
            }
    }

    var body: some View {
        Button {
            guard !suppressTap, ScrollGuard.allowsTap else { return }
            router.openLight(bulb)
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                HStack(alignment: .top) {
                    Button { if !suppressTap && ScrollGuard.allowsTap { model.toggle([bulb.id]) } } label: {
                        ZStack {
                            Circle()
                                .fill(isLit ? AnyShapeStyle(bulb.state.displayColor.gradient) : AnyShapeStyle(Color.secondary.opacity(0.18)))
                                .shadow(color: isLit ? bulb.state.displayColor.opacity(0.7) : .clear, radius: 10)
                            Image(systemName: bulb.symbol)
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundStyle(isLit ? (bulb.state.isDarkColour ? Color.white : Color.black.opacity(0.75)) : Color.secondary)
                        }
                        .frame(width: 44, height: 44)
                        .contentShape(Circle())
                    }
                    .buttonStyle(PressableStyle(scale: 0.88))
                    .accessibilityLabel(bulb.state.on ? "Turn off \(bulb.name)" : "Turn on \(bulb.name)")
                    Spacer()
                    if bulb.state.on && bulb.kind.hasBrightness && bulb.reachable {
                        Text("\(bulb.state.brightness)%")
                            .font(.subheadline.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .contentTransition(.numericText())
                    }
                }
                Spacer(minLength: 14)
                Text(bulb.name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                HStack(spacing: 4) {
                    if slowToConfirm {
                        ProgressView().controlSize(.mini)
                    }
                    Text(slowToConfirm ? "Sending…" : bulb.statusLine)
                        .font(.caption)
                        .foregroundStyle(bulb.issue != nil || !bulb.reachable ? Color.orange : Color.secondary)
                        .lineLimit(1)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 118, alignment: .leading)
            .overlay(alignment: .bottom) {
                if isLit && bulb.kind.hasBrightness {
                    GeometryReader { geo in
                        Capsule()
                            .fill(bulb.state.displayColor.opacity(0.9))
                            .frame(width: max(6, (geo.size.width - 28) * CGFloat(bulb.state.brightness) / 100), height: 3)
                            .padding(.horizontal, 14)
                    }
                    .frame(height: 3)
                    .padding(.bottom, 7)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { tileWidth = $0 }
            .background {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(.regularMaterial)
                    .overlay {
                        if isLit {
                            RoundedRectangle(cornerRadius: 22, style: .continuous)
                                .fill(LinearGradient(colors: bulb.state.displayColors.map { $0.opacity(0.32) } + [.clear],
                                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                        }
                    }
            }
            .opacity(bulb.reachable ? 1 : 0.6)
        }
        .buttonStyle(PressableStyle())
        .simultaneousGesture(dimDrag)
        .task(id: isSending) {
            guard isSending else { slowToConfirm = false; return }
            try? await Task.sleep(for: .milliseconds(700))
            if !Task.isCancelled && isSending { slowToConfirm = true }
        }
        .sensoryFeedback(.selection, trigger: dragStart == nil ? -1 : dragLevel / 10)
        .animation(dragStart == nil ? .smooth(duration: 0.25) : nil, value: bulb.state)
        .contextMenu {
            Button { model.toggle([bulb.id]) } label: {
                Label(bulb.state.on ? "Turn off" : "Turn on", systemImage: "power")
            }
            QuickLooks(ids: [bulb.id], kinds: [bulb.kind])
            Button { model.identify(bulb) } label: { Label("Flash to find it", systemImage: "light.max") }
            Button { newName = bulb.name; renaming = true } label: { Label("Rename", systemImage: "pencil") }
            Menu {
                ForEach(model.rooms) { room in
                    Button { model.move(bulb.id, to: room.id) } label: {
                        if bulb.roomID == room.id { Label(room.name, systemImage: "checkmark") } else { Text(room.name) }
                    }
                }
                Button { model.move(bulb.id, to: nil) } label: { Text("No room") }
            } label: { Label("Move to room", systemImage: "arrow.right.square") }
        }
        .alert("Rename light", isPresented: $renaming) {
            TextField("Name", text: $newName)
            Button("Save") { model.rename(bulb, to: newName) }
            Button("Cancel", role: .cancel) {}
        }
    }
}

struct MoodChip: View {
    let mood: Mood
    var isActive = false

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle().fill(AngularGradient(colors: mood.previewColors + [mood.previewColors.first ?? .orange], center: .center))
                Image(systemName: mood.symbol)
                    .font(.system(size: 13, weight: .bold))
                    .foregroundStyle(.white)
                    .shadow(radius: 2)
            }
            .frame(width: 34, height: 34)
            Text(mood.name)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
        }
        .padding(.leading, 9)
        .padding(.trailing, 16)
        .frame(height: 52)
        .background(.thinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.accentColor, lineWidth: isActive ? 2 : 0))
        .accessibilityAddTraits(isActive ? .isSelected : [])
    }
}

struct PowerButton: View {
    let isOn: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "power")
                .font(.system(size: 15, weight: .bold))
                .foregroundStyle(isOn ? Color.black.opacity(0.8) : Color.secondary)
                .frame(width: 40, height: 40)
                .background(isOn ? AnyShapeStyle(Color.accentColor.gradient) : AnyShapeStyle(.thinMaterial), in: Circle())
        }
        .buttonStyle(PressableStyle(scale: 0.88))
        .accessibilityLabel(isOn ? "Turn off" : "Turn on")
    }
}

/// A soft wash of the colours currently lit, behind everything.
struct AmbientBackground: View {
    var colors: [Color]

    var body: some View {
        ZStack(alignment: .top) {
            Color(.systemGroupedBackground)
            if !colors.isEmpty {
                LinearGradient(colors: colors.map { $0.opacity(0.28) }, startPoint: .leading, endPoint: .trailing)
                    .frame(height: 420)
                    .blur(radius: 60)
                    .mask(LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom))
                    .transition(.opacity)
            }
        }
        .ignoresSafeArea()
        .animation(.smooth(duration: 0.6), value: colors)
    }
}

struct PressableStyle: ButtonStyle {
    var scale: CGFloat = 0.96

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? scale : 1)
            .animation(.snappy(duration: 0.18), value: configuration.isPressed)
    }
}
