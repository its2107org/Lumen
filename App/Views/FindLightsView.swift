import SwiftUI

/// Searches the home Wi-Fi, lists every light that answers, and lets you add them one by one or all at once.
struct FindLightsView: View {
    @State private var model = LightsModel.shared
    @State private var router = Router.shared
    @State private var adding: Set<String> = []
    @State private var addingAll = false
    @State private var addingAddress = false
    @State private var address = ""
    @Environment(\.dismiss) private var dismiss

    private func isAdded(_ light: WizLink.Found) -> Bool { model.bulb(light.mac) != nil }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    HStack(spacing: 14) {
                        if model.isSearching {
                            ProgressView()
                        } else {
                            Image(systemName: model.found.isEmpty ? "wifi.exclamationmark" : "checkmark.circle.fill")
                                .font(.title3)
                                .foregroundStyle(model.found.isEmpty ? Color.orange : Color.green)
                        }
                        VStack(alignment: .leading, spacing: 2) {
                            Text(headline).font(.headline)
                            Text(subline).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                }

                if !model.found.isEmpty {
                    Section {
                        ForEach(model.found, id: \.mac) { light in
                            row(light)
                        }
                    } header: {
                        Text("Lights on your Wi-Fi")
                    } footer: {
                        Text("Tap Flash to see which light it is.")
                    }
                }

                if !model.isSearching && model.found.isEmpty {
                    Section {
                        Text("Check the lights are switched on at the wall and this phone is on the same Wi-Fi.")
                        Text(WizLink.lastSearchReport)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.tertiary)
                            .textSelection(.enabled)
                    }
                    .font(.subheadline)
                }

                Section {
                    Button { Task { await model.search() } } label: {
                        Label("Search again", systemImage: "arrow.clockwise")
                    }
                    .disabled(model.isSearching)
                    Button { addingAddress = true } label: {
                        Label("Add a light by its address", systemImage: "number")
                    }
                    Button {
                        Task {
                            await HomeHub.shared.addLight()
                            try? await Task.sleep(for: .seconds(3))
                            await model.search()
                        }
                    } label: {
                        Label("Set up a brand-new light", systemImage: "qrcode.viewfinder")
                    }
                }
            }
            .navigationTitle("Find lights")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { finish() }
                }
                if model.waiting.count > 1 {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(addingAll ? "Adding…" : "Add all") {
                            addingAll = true
                            Task { await model.addAll(); addingAll = false }
                        }
                        .disabled(addingAll)
                    }
                }
            }
            .alert("Add a light", isPresented: $addingAddress) {
                TextField("For example 192.168.1.40", text: $address)
                    .keyboardType(.decimalPad)
                Button("Search") {
                    let value = address.trimmingCharacters(in: .whitespaces)
                    address = ""
                    Task { await model.search(extraAddress: value) }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The WiZ app shows each light's address in its settings.")
            }
            .animation(.smooth, value: model.found.map(\.mac))
        }
        .task {
            model.markFindsSeen()
            if !model.isSearching && (model.found.isEmpty || model.waiting.isEmpty) { await model.search() }
        }
    }

    private var headline: String {
        if model.isSearching { return model.found.isEmpty ? "Searching your Wi-Fi…" : "Searching… \(model.found.count) found" }
        if model.found.isEmpty { return "No lights answered" }
        let waiting = model.waiting.count
        return waiting == 0 ? "All \(model.found.count) lights added" : "\(model.found.count) found · \(waiting) to add"
    }

    private var subline: String {
        model.isSearching ? "Lights that are dozing can take a few seconds to answer." : "Searched every address on your Wi-Fi."
    }

    private func row(_ light: WizLink.Found) -> some View {
        let state = LightState(pilot: light.pilot.mapValues { $0.base })
        let added = isAdded(light)
        return HStack(spacing: 12) {
            Circle()
                .fill(state.on ? AnyShapeStyle(state.displayColor.gradient) : AnyShapeStyle(Color.secondary.opacity(0.2)))
                .frame(width: 34, height: 34)
                .overlay(Image(systemName: "lightbulb.fill").font(.caption.weight(.bold)).foregroundStyle(state.on ? Color.black.opacity(0.7) : .secondary))
            VStack(alignment: .leading, spacing: 1) {
                Text(model.bulb(light.mac)?.name ?? "WiZ light")
                Text(light.address).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            Spacer()
            Button("Flash") { model.flash(light) }
                .buttonStyle(.bordered)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
            if added {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.green)
                    .frame(width: 60)
                    .accessibilityLabel("Added")
            } else if adding.contains(light.mac) {
                ProgressView().frame(width: 60)
            } else {
                Button("Add") {
                    adding.insert(light.mac)
                    Task { await model.add(light); adding.remove(light.mac) }
                }
                .buttonStyle(.borderedProminent)
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .frame(width: 60)
            }
        }
    }

    /// After adding new lights, go straight to naming them and choosing rooms.
    private func finish() {
        let named = model.newLightIDs.isEmpty
        dismiss()
        if !named {
            Task {
                try? await Task.sleep(for: .milliseconds(450))
                router.sheet = .setUpLights
            }
        }
    }
}
