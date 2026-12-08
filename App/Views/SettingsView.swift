import SwiftUI

struct SettingsView: View {
    @State private var model = LightsModel.shared
    @State private var router = Router.shared
    @State private var editingRoom: Room?
    @State private var editingMood: Mood?
    @State private var addingRoom = false
    @State private var addingAddress = false
    @State private var address = ""
    @State private var invalidAddress = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Lights") {
                    ForEach(model.bulbs) { bulb in
                        NavigationLink {
                            BulbDetailView(bulbID: bulb.id)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: bulb.symbol)
                                    .foregroundStyle(bulb.reachable ? (bulb.state.on ? Color.accentColor : .secondary) : .orange)
                                    .frame(width: 24)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(bulb.name)
                                    Text(model.home.room(bulb.roomID)?.name ?? "No room")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                if bulb.issue != nil || !bulb.reachable {
                                    Text(bulb.statusLine).font(.caption).foregroundStyle(.orange)
                                }
                            }
                        }
                    }
                    Button {
                        router.sheet = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { router.sheet = .findLights }
                    } label: {
                        HStack {
                            Label(model.isSearching ? "Searching…" : "Find new lights", systemImage: "magnifyingglass")
                            Spacer()
                            if model.isSearching { ProgressView() }
                        }
                    }
                    .disabled(model.isSearching)
                    if let message = model.lastSearchMessage {
                        Text(message).font(.footnote).foregroundStyle(.secondary)
                    }
                    Button { addingAddress = true } label: {
                        Label("Add a light by its address", systemImage: "number")
                    }
                    Button {
                        router.sheet = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { router.sheet = .checkLights }
                    } label: {
                        Label("Check my lights", systemImage: "stethoscope")
                    }
                }

                Section("Rooms") {
                    ForEach(model.rooms) { room in
                        Button { editingRoom = room } label: {
                            HStack(spacing: 12) {
                                Image(systemName: room.symbol).foregroundStyle(.secondary).frame(width: 24)
                                Text(room.name).foregroundStyle(.primary)
                                Spacer()
                                Text("\(model.bulbs(in: room).count)").foregroundStyle(.secondary)
                            }
                        }
                    }
                    .onMove { model.moveRooms(from: $0, to: $1) }
                    .onDelete { offsets in offsets.map { model.rooms[$0] }.forEach(model.deleteRoom) }
                    Button { addingRoom = true } label: { Label("Add a room", systemImage: "plus") }
                }

                Section("Moods") {
                    ForEach(model.moods) { mood in
                        Button { editingMood = mood } label: {
                            HStack(spacing: 12) {
                                Image(systemName: mood.symbol).foregroundStyle(.secondary).frame(width: 24)
                                Text(mood.name).foregroundStyle(.primary)
                                Spacer()
                                Text("\(mood.settings.count) lights").foregroundStyle(.secondary)
                            }
                        }
                    }
                    .onMove { model.moveMoods(from: $0, to: $1) }
                    .onDelete { offsets in offsets.map { model.moods[$0] }.forEach(model.deleteMood) }
                    Button { router.sheet = nil; DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { router.sheet = .newMood } } label: {
                        Label("Save a mood", systemImage: "plus")
                    }
                }

                AwayFromHomeSection()

                AppleHomeLightsSection()

                SpeedSection()

                Section {
                    LabeledContent("Lights", value: "\(model.bulbs.count)")
                    LabeledContent("This phone's address", value: LocalNetwork.ownAddress() ?? "Not on Wi-Fi")
                } header: {
                    Text("About")
                }

                Section {
                    Label("No account or internet", systemImage: "wifi.slash")
                    Label("Stored encrypted on this iPhone", systemImage: "lock.shield")
                    Label("Home network only", systemImage: "house")
                } header: {
                    Text("Privacy and security")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) { EditButton() }
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .sheet(item: $editingRoom) { RoomEditor(existing: $0) }
            .sheet(item: $editingMood) { MoodEditor(existing: $0) }
            .sheet(isPresented: $addingRoom) { RoomEditor(existing: nil) }
            .alert("Add a light", isPresented: $addingAddress) {
                TextField("For example 192.168.1.40", text: $address)
                    .keyboardType(.decimalPad)
                Button("Add") {
                    let value = address.trimmingCharacters(in: .whitespaces)
                    address = ""
                    if LocalNetwork.parse(value) != nil {
                        Task { await model.findLights(extraAddress: value) }
                    } else {
                        invalidAddress = true
                    }
                }
                Button("Cancel", role: .cancel) {}
            }
            .alert("That isn't a home network address", isPresented: $invalidAddress) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("For example 192.168.1.40")
            }
        }
    }
}

struct BulbDetailView: View {
    let bulbID: String
    @State private var model = LightsModel.shared
    @State private var name = ""
    @State private var confirmForget = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let bulb = model.bulb(bulbID) {
            Form {
                Section("Name") {
                    TextField("Name", text: $name)
                        .onSubmit { model.rename(bulb, to: name) }
                }
                Section("Room") {
                    Picker("Room", selection: Binding(get: { bulb.roomID }, set: { model.move(bulb.id, to: $0) })) {
                        Text("No room").tag(UUID?.none)
                        ForEach(model.rooms) { room in
                            Label(room.name, systemImage: room.symbol).tag(UUID?.some(room.id))
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
                Section {
                    Button { model.identify(bulb) } label: { Label("Flash to find it", systemImage: "light.max") }
                }
                AwayLinkSection(bulb: bulb)
                Section("Details") {
                    LabeledContent("Type", value: bulb.kind.label)
                    if bulb.kind.hasWhiteTuning {
                        LabeledContent("White range", value: "\(bulb.minKelvin)K to \(bulb.maxKelvin)K")
                    }
                    LabeledContent("Model", value: bulb.model.isEmpty ? "Unknown" : bulb.model)
                    LabeledContent("Address", value: bulb.address)
                    LabeledContent("Status", value: bulb.issue?.short ?? (bulb.reachable ? "Responding" : "Not responding"))
                    if let signal = bulb.signal {
                        LabeledContent("Wi-Fi signal", value: signal > -60 ? "Strong" : signal > -72 ? "Good" : "Weak")
                    }
                }
                Section {
                    Button("Forget this light", role: .destructive) { confirmForget = true }
                }
            }
            .navigationTitle(bulb.name)
            .navigationBarTitleDisplayMode(.inline)
            .onAppear { name = bulb.name }
            .onDisappear { if let current = model.bulb(bulbID), name != current.name { model.rename(current, to: name) } }
            .confirmationDialog("Forget \(bulb.name)?", isPresented: $confirmForget, titleVisibility: .visible) {
                Button("Forget", role: .destructive) {
                    model.forget(bulb)
                    dismiss()
                }
            }
        } else {
            ContentUnavailableView("Light removed", systemImage: "lightbulb.slash")
        }
    }
}


/// Turns the lights' built-in half-second fade on or off.
private struct SpeedSection: View {
    @State private var model = LightsModel.shared
    @AppStorage("instantFade") private var instant = false
    @State private var working = false
    @State private var result: String?

    var body: some View {
        Section {
            Toggle(isOn: Binding(get: { instant }, set: { apply($0) })) {
                HStack {
                    Text("Instant on and off")
                    if working { Spacer(); ProgressView() }
                }
            }
            .disabled(working || model.bulbs.isEmpty)
        } footer: {
            if let result { Text(result) }
        }
    }

    private func apply(_ on: Bool) {
        working = true
        Task {
            let (done, total) = await model.setFade(milliseconds: on ? 0 : 500)
            working = false
            if done > 0 { instant = on }
            result = done == total ? nil
                : done == 0 ? "Your lights only take this from the WiZ app: tap a light, tap the gear icon, and set Fade-in and Fade-out to the lowest."
                : "\(done) of \(total) lights changed."
        }
    }
}

/// Which Apple Home lights also show on Lumen's home screen.
private struct AppleHomeLightsSection: View {
    @State private var hub = HomeHub.shared

    /// WiZ lights are shown over Wi-Fi already, so they're not offered here.
    private var lights: [HomeHub.Light] { hub.lights.filter { !$0.isPlug && !$0.isWiZ } }

    var body: some View {
        if !lights.isEmpty {
            Section {
                let shown = Set(hub.homeOnlyLights.map(\.id))
                ForEach(lights) { light in
                    Toggle(isOn: Binding(get: { shown.contains(light.id) }, set: { hub.setShown(light.id, $0) })) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(light.name)
                            if !light.room.isEmpty { Text(light.room).font(.caption).foregroundStyle(.secondary) }
                        }
                    }
                }
            } header: {
                Text("Show from Apple Home")
            } footer: {
                Text("For lights Lumen can't reach over Wi-Fi.")
            }
        }
    }
}

/// Which Apple Home light this is, so it can be switched away from home.
private struct AwayLinkSection: View {
    let bulb: Bulb
    @State private var hub = HomeHub.shared

    var body: some View {
        if hub.status == .ready {
            Section {
                Picker("In Apple Home", selection: Binding(
                    get: { hub.twin(for: bulb)?.id ?? "" },
                    set: { hub.link(bulb.id, to: $0) }
                )) {
                    Text("Not in Apple Home").tag("")
                    ForEach(hub.lights.filter { !$0.isPlug }) { light in
                        Text(light.room.isEmpty ? light.name : "\(light.name) · \(light.room)").tag(light.id)
                    }
                }
            } header: {
                Text("Away from home")
            } footer: {
                Text(hub.twin(for: bulb) == nil ? "Only works on your home Wi-Fi." : "Works anywhere, through your home hub.")
            }
        }
    }
}

/// Which lights can be switched away from home.
private struct AwayFromHomeSection: View {
    @State private var model = LightsModel.shared
    @State private var hub = HomeHub.shared
    @State private var matching = false

    var body: some View {
        if hub.status == .ready && !model.bulbs.isEmpty {
            let missing = model.bulbs.filter { hub.twin(for: $0) == nil }
            Section {
                LabeledContent("Works away from home", value: "\(model.bulbs.count - missing.count) of \(model.bulbs.count)")
                if !missing.isEmpty {
                    Button {
                        Task { matching = true; await HomeMatcher.run(force: true); matching = false }
                    } label: {
                        HStack {
                            Label("Match with Apple Home", systemImage: "link")
                            if matching { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(matching)
                }
                ForEach(missing) { bulb in
                    NavigationLink { BulbDetailView(bulbID: bulb.id) } label: {
                        LabeledContent(bulb.name, value: "Home Wi-Fi only")
                    }
                }
            } header: {
                Text("Away from home")
            } footer: {
                if !missing.isEmpty { Text("Tap a light to pick it in Apple Home.") }
            }
        }
    }
}
