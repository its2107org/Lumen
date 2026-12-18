import SwiftUI

struct SettingsView: View {
    @State private var model = LightsModel.shared
    @State private var router = Router.shared
    @State private var editingRoom: Room?
    @State private var editingMood: Mood?
    @State private var addingRoom = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Lights") {
                    ForEach(model.home.shownBulbs) { bulb in
                        NavigationLink {
                            BulbDetailView(bulbID: bulb.id)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: bulb.symbol)
                                    .foregroundStyle(bulb.reachable ? (bulb.state.on ? Color.accentColor : .secondary) : .orange)
                                    .frame(width: 24)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(bulb.name)
                                    Text((model.home.room(bulb.roomID)?.name ?? "No room")
                                         + (model.home.partners(of: bulb.id).isEmpty ? "" : " · \(model.home.partners(of: bulb.id).count + 1) bulbs"))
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
                }

                HiddenHomeLightsSection()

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

                Section {
                    if let file = SharedSetup(home: model.home, from: UIDevice.current.name.replacingOccurrences(of: "’s iPhone", with: "").replacingOccurrences(of: "'s iPhone", with: "")).file() {
                        ShareLink(item: file) {
                            Label("Share my setup", systemImage: "square.and.arrow.up")
                        }
                    }
                } footer: {
                    Text("Sends your rooms, light names, combined lamps, icons and moods. Whoever opens it in Lumen gets the same setup.")
                }

                Section {
                    Button {
                        router.sheet = nil
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) { router.sheet = .checkLights }
                    } label: {
                        Label("Full check", systemImage: "stethoscope")
                    }
                } header: {
                    Text("Help")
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
                Section("Icon") {
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 10), count: 5), spacing: 10) {
                        ForEach(LightIcon.choices, id: \.self) { symbol in
                            let picked = bulb.symbol == symbol
                            Button {
                                UISelectionFeedbackGenerator().selectionChanged()
                                model.setIcon(bulb.id, symbol)
                            } label: {
                                Image(systemName: symbol)
                                    .font(.system(size: 20, weight: .medium))
                                    .frame(width: 48, height: 48)
                                    .foregroundStyle(picked ? Color.black : Color.primary)
                                    .background(Circle().fill(picked ? AnyShapeStyle(Color(red: 1, green: 0.78, blue: 0.23)) : AnyShapeStyle(Color.primary.opacity(0.08))))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(symbol.replacingOccurrences(of: ".fill", with: "").replacingOccurrences(of: ".", with: " "))
                            .accessibilityAddTraits(picked ? .isSelected : [])
                        }
                    }
                    .padding(.vertical, 6)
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
                    if bulb.canFlash {
                        Button { model.identify(bulb) } label: { Label("Flash to find it", systemImage: "light.max") }
                    }
                }
                combineSection(bulb)
                if !bulb.reachable {
                    Section { Label("Reconnecting… (taps still go to it)", systemImage: "arrow.triangle.2.circlepath").foregroundStyle(.secondary) }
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

    /// Two bulbs in one lamp: combined, they show as one light and always change together.
    @ViewBuilder
    private func combineSection(_ bulb: Bulb) -> some View {
        let partners = model.home.partners(of: bulb.id)
        // Bulbs only: a plug could be running anything, and is never switched along with a lamp.
        let others = model.home.shownBulbs.filter { $0.id != bulb.id && !LightLink.isGovee($0.id) && !$0.kind.switchOnly }
        if !LightLink.isGovee(bulb.id) && !bulb.kind.switchOnly && (!partners.isEmpty || !others.isEmpty) {
            Section {
                ForEach(partners) { partner in
                    HStack {
                        Label(partner.name, systemImage: partner.symbol)
                        Spacer()
                        Button("Separate") { model.separate(partner.id) }
                            .buttonStyle(.borderless)
                    }
                }
                if !others.isEmpty {
                    Menu {
                        ForEach(others) { other in
                            Button(other.name) { model.combine(other.id, into: bulb.id) }
                        }
                    } label: {
                        Label("Combine with another bulb", systemImage: "plus.circle")
                    }
                }
            } header: {
                Text(partners.isEmpty ? "Combine" : "Combined with")
            } footer: {
                Text("For two bulbs in one lamp: they show as one light and always change together.")
            }
        }
    }
}

/// Apple Home lights and plugs hidden from Lumen, with a way to show each one again.
private struct HiddenHomeLightsSection: View {
    @State private var hub = HomeHub.shared

    var body: some View {
        let hidden = hub.hiddenLights
        if !hidden.isEmpty {
            Section {
                ForEach(hidden) { light in
                    HStack(spacing: 12) {
                        Image(systemName: light.isPlug ? "powerplug.fill" : "lightbulb.fill")
                            .foregroundStyle(.secondary)
                            .frame(width: 24)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(light.name)
                            Text(subtitle(for: light))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                        Spacer()
                        Button("Show") {
                            withAnimation { hub.setShown(light.id, true) }
                        }
                        .buttonStyle(.borderless)
                        .fixedSize()
                        .accessibilityLabel("Show \(light.name) in Lumen")
                    }
                }
            } header: {
                Text("Hidden from Lumen")
            } footer: {
                Text("Apple Home lights and plugs you've hidden. Show one to put it back on the home screen.")
            }
        }
    }

    private func subtitle(for light: HomeHub.Light) -> String {
        if light.isPlug {
            return light.room.isEmpty ? "Plug" : "\(light.room) · Plug"
        }
        return light.room.isEmpty ? "No room" : light.room
    }
}





