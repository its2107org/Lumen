import SwiftUI

struct RootView: View {
    @State private var model = LightsModel.shared
    @State private var router = Router.shared
    @AppStorage("skippedWelcome") private var skippedWelcome = false

    var body: some View {
        Group {
            if ProcessInfo.processInfo.arguments.contains("-LumenDemoWidgets") {
                WidgetGallery()
            } else if model.bulbs.isEmpty && !skippedWelcome {
                WelcomeView(skip: { skippedWelcome = true })
            } else {
                HomeView()
            }
        }
        .sheet(item: $router.sheet) { sheet in
            switch sheet {
            case .lights(let ids, let title, let roomID, let tab):
                LightControlSheet(ids: ids, title: title, roomID: roomID, initialTab: tab)
            case .settings:
                SettingsView()
            case .newMood:
                MoodEditor(existing: nil)
            case .editMood(let id):
                MoodEditor(existing: model.moods.first { $0.id == id })
            case .newRoom:
                RoomEditor(existing: nil)
            case .setUpLights:
                SetUpLightsView()
            case .automations:
                AutomationsView()
            case .findLights:
                FindLightsView()
            case .checkLights:
                CheckLightsView()
            }
        }
        .tint(.accentColor)
    }
}

// MARK: - First run

struct WelcomeView: View {
    var skip: () -> Void = {}
    @State private var model = LightsModel.shared
    @State private var addingAddress = false
    @State private var address = ""

    /// What was tried, in one line, to help put things right.
    private var searchDetail: String {
        WizLink.lastSearchReport.isEmpty ? "This phone isn't on Wi-Fi." : WizLink.lastSearchReport
    }

    var body: some View {
        VStack(spacing: 28) {
            Spacer()
            GlowOrb(colors: [Color(red: 1, green: 0.62, blue: 0.2), Color(red: 1, green: 0.35, blue: 0.45), Color(red: 0.45, green: 0.4, blue: 1)],
                    animate: model.isSearching)
                .frame(width: 180, height: 180)
            VStack(spacing: 10) {
                Text("Lumen")
                    .font(.system(size: 40, weight: .bold, design: .rounded))
                Text(model.isSearching ? "Looking for your WiZ lights…" : "Control your WiZ lights directly over your home Wi-Fi.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .contentTransition(.opacity)
            }
            .padding(.horizontal, 32)

            if let message = model.lastSearchMessage, !model.isSearching, model.bulbs.isEmpty {
                VStack(alignment: .leading, spacing: 10) {
                    Label(message, systemImage: "wifi.exclamationmark")
                        .font(.headline)
                    Text("Check your phone is on the same Wi-Fi as the lights, and that the lights are switched on at the wall.")
                    Text("If you tapped Don't Allow when asked about devices on your network, turn on Local Network for Lumen in Settings.")
                    Text(searchDetail)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.tertiary)
                        .textSelection(.enabled)
                    HStack(spacing: 20) {
                        Button("Open Settings") {
                            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
                        }
                        Button("Add by address") { addingAddress = true }
                    }
                    .font(.subheadline.weight(.semibold))
                }
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .padding(18)
                .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .padding(.horizontal, 24)
            }

            Spacer()

            Button {
                Router.shared.sheet = .findLights
            } label: {
                HStack(spacing: 10) {
                    if model.isSearching { ProgressView().tint(.white) }
                    Text(model.isSearching ? "Searching" : "Find my lights")
                }
                .font(.headline)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .disabled(model.isSearching)
            .padding(.horizontal, 32)

            Button("Continue without lights", action: skip)
                .font(.subheadline.weight(.semibold))
                .padding(.bottom, 24)
        }
        .animation(.smooth, value: model.isSearching)
        .animation(.smooth, value: model.lastSearchMessage)
        .alert("Add a light", isPresented: $addingAddress) {
            TextField("For example 192.168.1.40", text: $address)
                .keyboardType(.decimalPad)
            Button("Add") {
                let value = address.trimmingCharacters(in: .whitespaces)
                address = ""
                Task { await model.findLights(extraAddress: value) }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The WiZ app shows each light's address in its settings.")
        }
    }
}

/// A soft glowing ball of light.
struct GlowOrb: View {
    var colors: [Color]
    var animate = false
    @State private var turning = false

    var body: some View {
        ZStack {
            Circle()
                .fill(AngularGradient(colors: colors + [colors.first ?? .orange], center: .center))
                .blur(radius: 40)
                .opacity(0.85)
                .rotationEffect(.degrees(turning ? 360 : 0))
            Circle()
                .fill(RadialGradient(colors: [.white, .white.opacity(0.0)], center: .center, startRadius: 2, endRadius: 70))
                .blendMode(.plusLighter)
                .padding(30)
            Circle()
                .strokeBorder(.white.opacity(0.35), lineWidth: 1)
                .padding(36)
        }
        .onAppear { if animate { start() } }
        .onChange(of: animate) { _, on in if on { start() } }
    }

    private func start() {
        withAnimation(.linear(duration: 6).repeatForever(autoreverses: false)) { turning = true }
    }
}
