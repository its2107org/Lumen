import SwiftUI

/// Wake-up lights, timers and arriving/leaving, run by the home hub.
struct AutomationsView: View {
    @State private var hub = HomeHub.shared
    @State private var editing: Automation?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL

    var body: some View {
        NavigationStack {
            Group {
                switch hub.status {
                case .starting:
                    ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
                case .notAllowed:
                    ContentUnavailableView {
                        Label("Lumen needs Apple Home", systemImage: "house.badge.exclamationmark")
                    } description: {
                        Text("Automations run on your Apple TV or HomePod. Allow Lumen to use Home in Settings.")
                    } actions: {
                        Button("Open Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) }
                        }
                        .buttonStyle(.borderedProminent)
                    }
                case .noHome:
                    ContentUnavailableView("No home in Apple Home", systemImage: "house",
                                           description: Text("Open the Home app once to set up your home, then come back."))
                case .ready:
                    list
                }
            }
            .navigationTitle("Automations")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                if hub.status == .ready && !hub.lights.isEmpty {
                    ToolbarItem(placement: .topBarLeading) {
                        Menu {
                            ForEach(Automation.Kind.allCases) { kind in
                                Button { editing = Automation(kind: kind) } label: { Label(kind.title, systemImage: kind.symbol) }
                            }
                        } label: { Image(systemName: "plus") }
                        .accessibilityLabel("New automation")
                    }
                }
            }
            .sheet(item: $editing) { AutomationEditor(automation: $0) }
            .alert("Something went wrong", isPresented: Binding(get: { hub.lastError != nil && editing == nil }, set: { if !$0 { hub.lastError = nil } })) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(hub.lastError ?? "")
            }
        }
        .onAppear { hub.start() }
    }

    private var list: some View {
        List {
            if !hub.hasHub {
                Section {
                    Label("Apple Home can't see your Apple TV or HomePod right now, so automations won't run. Check it's switched on and signed in to your Apple Account.", systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                }
            }
            if hub.lights.isEmpty {
                Section {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Add your lights to Apple Home first")
                            .font(.headline)
                        Text("Automations run on your home hub, which needs to know your lights. Tap Add a light, then scan the code on the light or its box.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                    addLightButton
                } footer: {
                    Text(wizHelp)
                }
            } else {
                if hub.automations.isEmpty {
                    Section {
                        ForEach(Automation.Kind.allCases) { kind in
                            Button { editing = Automation(kind: kind) } label: { KindRow(kind: kind) }
                        }
                    } header: {
                        Text("Start with one of these")
                    }
                } else {
                    Section {
                        ForEach(hub.automations) { automation in
                            AutomationRow(automation: automation) { editing = automation }
                        }
                        .onDelete { offsets in
                            let doomed = offsets.map { hub.automations[$0] }
                            Task { for automation in doomed { await hub.delete(automation) } }
                        }
                    } footer: {
                        Text("These run on your Apple TV or HomePod, so they work even when your phone is away or switched off.")
                    }
                }
                Section {
                    addLightButton
                } footer: {
                    Text(wizHelp)
                }
            }
        }
    }

    private var wizHelp: String {
        "New lights: scan the code on the box. Lights you already use: in the WiZ app, open Settings, then Integrations, then Matter, to get their code."
    }

    private var addLightButton: some View {
        Button {
            Task { await hub.addLight() }
        } label: {
            Label("Add a light to Apple Home", systemImage: "qrcode.viewfinder")
        }
    }
}

private struct KindRow: View {
    let kind: Automation.Kind

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: kind.symbol)
                .font(.title3)
                .foregroundStyle(.tint)
                .frame(width: 30)
            VStack(alignment: .leading, spacing: 2) {
                Text(kind.title).foregroundStyle(.primary)
                Text(kind.detail).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct AutomationRow: View {
    let automation: Automation
    let open: () -> Void
    @State private var hub = HomeHub.shared

    var body: some View {
        HStack(spacing: 14) {
            Button(action: open) {
                HStack(spacing: 14) {
                    Image(systemName: automation.kind.symbol)
                        .font(.title3)
                        .foregroundStyle(automation.enabled ? AnyShapeStyle(.tint) : AnyShapeStyle(.secondary))
                        .frame(width: 30)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(automation.kind.title).foregroundStyle(.primary)
                        Text(hub.names(for: automation.lightIDs)).font(.subheadline).foregroundStyle(.secondary)
                        Text(automation.summary).font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            Toggle(automation.kind.title, isOn: Binding(get: { automation.enabled }, set: { on in Task { await hub.setEnabled(automation, on) } }))
                .labelsHidden()
                .disabled(hub.busy)
        }
        .padding(.vertical, 2)
    }
}

/// Setting up or changing one automation.
struct AutomationEditor: View {
    @State var automation: Automation
    @State private var hub = HomeHub.shared
    @State private var saving = false
    @State private var confirmDelete = false
    @Environment(\.dismiss) private var dismiss

    private var isNew: Bool { !hub.automations.contains { $0.id == automation.id } }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    KindRow(kind: automation.kind)
                }
                lightsSection
                if automation.kind.usesTime { timeSection }
                lookSection
                if automation.kind == .arrive {
                    Section {
                        Toggle("Only when it's dark", isOn: $automation.onlyAfterDark)
                    } footer: {
                        Text("Between sunset and sunrise.")
                    }
                }
                if let error = hub.lastError {
                    Section { Label(error, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
                }
                if !isNew {
                    Section {
                        Button("Delete automation", role: .destructive) { confirmDelete = true }
                    }
                }
            }
            .navigationTitle(isNew ? "New automation" : "Edit automation")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    if saving {
                        ProgressView()
                    } else {
                        Button("Save") {
                            saving = true
                            Task {
                                await hub.save(automation)
                                saving = false
                                if hub.lastError == nil { dismiss() }
                            }
                        }
                        .disabled(automation.lightIDs.isEmpty)
                    }
                }
            }
            .confirmationDialog("Delete this automation?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete", role: .destructive) {
                    Task { await hub.delete(automation); dismiss() }
                }
            }
            .interactiveDismissDisabled(saving)
            .onAppear { hub.lastError = nil }
        }
    }

    private var lightsSection: some View {
        ForEach(hub.rooms, id: \.self) { room in
            let lights = hub.lights(in: room)
            let ids = lights.map(\.id)
            let all = ids.allSatisfy(automation.lightIDs.contains)
            Section {
                ForEach(lights) { light in
                    Button {
                        if let index = automation.lightIDs.firstIndex(of: light.id) {
                            automation.lightIDs.remove(at: index)
                        } else {
                            automation.lightIDs.append(light.id)
                        }
                    } label: {
                        HStack {
                            Text(light.name).foregroundStyle(.primary)
                            Spacer()
                            Image(systemName: automation.lightIDs.contains(light.id) ? "checkmark.circle.fill" : "circle")
                                .font(.title3)
                                .foregroundStyle(automation.lightIDs.contains(light.id) ? Color.accentColor : .secondary)
                        }
                    }
                }
            } header: {
                HStack {
                    Text(room.isEmpty ? "Lights" : room)
                    Spacer()
                    Button(all ? "None" : "All") {
                        if all {
                            automation.lightIDs.removeAll { ids.contains($0) }
                        } else {
                            for id in ids where !automation.lightIDs.contains(id) { automation.lightIDs.append(id) }
                        }
                    }
                    .font(.caption.weight(.semibold))
                    .textCase(nil)
                }
            }
        }
    }

    private var timeSection: some View {
        Section {
            DatePicker(automation.kind == .wakeUp ? "Start at" : "At", selection: timeBinding, displayedComponents: .hourAndMinute)
            DayPicker(days: $automation.days)
        } footer: {
            if automation.kind == .wakeUp {
                Text("Fully bright at \(endTime). Set it to finish when your alarm goes off.")
            }
        }
    }

    private var endTime: String {
        var copy = automation
        let total = (automation.hour * 60 + automation.minute + automation.minutes) % 1440
        copy.hour = total / 60
        copy.minute = total % 60
        return copy.time
    }

    @ViewBuilder
    private var lookSection: some View {
        switch automation.kind {
        case .wakeUp:
            Section("Sunrise") {
                SunrisePreview(automation: automation, endTime: endTime)
                Stepper("Over \(automation.minutes) minutes", value: $automation.minutes, in: 5...90, step: 5)
                LevelRow(title: "Starts at", value: $automation.startBrightness)
                LevelRow(title: "Ends at", value: $automation.endBrightness)
                WarmthRow(kelvin: $automation.kelvin)
            }
        case .timedOn, .arrive:
            Section("How they look") {
                LevelRow(title: "Brightness", value: $automation.endBrightness)
                WarmthRow(kelvin: $automation.kelvin)
            }
            if automation.kind == .timedOn {
                Section {
                    Picker("Switch off after", selection: $automation.minutes) {
                        Text("Never").tag(0)
                        ForEach([5, 10, 15, 20, 30, 45, 60, 90, 120], id: \.self) { Text("\($0) min").tag($0) }
                    }
                }
            }
        case .autoOff:
            Section {
                Picker("Switch off after", selection: $automation.minutes) {
                    ForEach([1, 2, 5, 10, 15, 20, 30, 45, 60, 90, 120], id: \.self) { Text("\($0) min").tag($0) }
                }
            } footer: {
                Text("Whenever one of these lights is switched on, from anywhere, it goes off again after this long.")
            }
        case .timedOff, .leave:
            EmptyView()
        }
    }

    private var timeBinding: Binding<Date> {
        Binding {
            var components = DateComponents()
            components.hour = automation.hour
            components.minute = automation.minute
            return Calendar.current.date(from: components) ?? .now
        } set: { date in
            let parts = Calendar.current.dateComponents([.hour, .minute], from: date)
            automation.hour = parts.hour ?? 7
            automation.minute = parts.minute ?? 0
        }
    }
}

private struct LevelRow: View {
    let title: String
    @Binding var value: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                Spacer()
                Text("\(value)%").monospacedDigit().foregroundStyle(.secondary)
            }
            Slider(value: Binding(get: { Double(value) }, set: { value = Int($0.rounded()) }), in: 1...100, step: 1)
        }
    }
}

private struct WarmthRow: View {
    @Binding var kelvin: Int?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Warmth")
            HStack(spacing: 10) {
                choice(nil, label: "As is")
                ForEach([2200, 2700, 3500, 4500, 6500], id: \.self) { value in choice(value, label: nil) }
            }
        }
        .padding(.vertical, 2)
    }

    private func choice(_ value: Int?, label: String?) -> some View {
        let selected = kelvin == value
        return Button { kelvin = value } label: {
            Group {
                if let label {
                    Text(label).font(.caption2.weight(.semibold)).foregroundStyle(.primary)
                } else {
                    Color.clear
                }
            }
            .frame(width: 40, height: 40)
            .background(value.map { AnyShapeStyle(Color.kelvin($0).gradient) } ?? AnyShapeStyle(Color.secondary.opacity(0.15)), in: Circle())
            .overlay(Circle().strokeBorder(Color.primary.opacity(selected ? 0.9 : 0.1), lineWidth: selected ? 3 : 1))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(value.map { WhitePreset.name(for: $0) } ?? "Leave warmth as it is")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

private struct DayPicker: View {
    @Binding var days: Set<Int>

    var body: some View {
        let symbols = Calendar.current.veryShortWeekdaySymbols
        HStack(spacing: 6) {
            ForEach([2, 3, 4, 5, 6, 7, 1], id: \.self) { day in
                let on = days.isEmpty || days.contains(day)
                Button {
                    var next = days.isEmpty ? Set(1...7) : days
                    if next.contains(day) { next.remove(day) } else { next.insert(day) }
                    if next.isEmpty { return }
                    days = next.count == 7 ? [] : next
                } label: {
                    Text(symbols[day - 1])
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .foregroundStyle(on ? Color.black.opacity(0.8) : .secondary)
                        .background(on ? AnyShapeStyle(Color.accentColor) : AnyShapeStyle(Color.secondary.opacity(0.12)), in: Circle())
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.vertical, 4)
    }
}

/// The fade drawn as a strip, from the first brightness to the last.
private struct SunrisePreview: View {
    let automation: Automation
    let endTime: String

    var body: some View {
        let colour = Color.kelvin(automation.kelvin ?? 2700)
        VStack(spacing: 6) {
            LinearGradient(colors: [colour.opacity(0.15 + 0.85 * Double(automation.startBrightness) / 100),
                                    colour.opacity(0.15 + 0.85 * Double(automation.endBrightness) / 100)],
                           startPoint: .leading, endPoint: .trailing)
                .frame(height: 28)
                .clipShape(Capsule())
            HStack {
                Text("\(automation.time) · \(automation.startBrightness)%")
                Spacer()
                Text("\(endTime) · \(automation.endBrightness)%")
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)
        }
        .padding(.vertical, 4)
        .animation(.smooth, value: automation)
    }
}
