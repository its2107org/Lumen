import SwiftUI
import UniformTypeIdentifiers

/// "Check my lights": one tap tests every light and says what's wrong with each, with the fix.
struct CheckLightsView: View {
    @State private var check = LightCheck.shared
    @State private var model = LightsModel.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        Task { await check.run() }
                    } label: {
                        HStack {
                            Label(check.isRunning ? "Checking…" : (check.finishedAt == nil ? "Check my lights" : "Check again"),
                                  systemImage: "stethoscope")
                                .font(.headline)
                            Spacer()
                            if check.isRunning { ProgressView() }
                        }
                    }
                    .disabled(check.isRunning || model.bulbs.isEmpty)
                } footer: {
                    if check.finishedAt != nil { Text(check.summary) }
                }

                if check.needsPermission || check.keyRejected || !model.lightsNeedingPermission.isEmpty {
                    PermissionFixSection(keyRejected: check.keyRejected)
                }

                if !check.results.isEmpty {
                    Section("Lights") {
                        ForEach(check.results) { result in
                            ResultRow(result: result, running: check.isRunning)
                        }
                    }
                }

                let viaHome = HomeHub.shared.homeOnlyLights + HomeHub.shared.plugs
                if !viaHome.isEmpty {
                    Section("Through Apple Home") {
                        ForEach(viaHome) { item in
                            LabeledContent(item.name, value: item.isOn ? "On" : "Off")
                        }
                    }
                }

                if !check.unknownFound.isEmpty || !check.knownButMissing.isEmpty {
                    Section {
                        ForEach(check.unknownFound, id: \.mac) { light in
                            LabeledContent("Found, not added", value: light.address)
                        }
                        ForEach(check.knownButMissing, id: \.mac) { device in
                            LabeledContent(device.name ?? "WiZ device", value: "Known to WiZ, not reached")
                        }
                    } header: {
                        Text("Other devices")
                    }
                }

                if check.finishedAt != nil {
                    Section {
                        ShareLink(item: check.reportText) {
                            Label("Share the result", systemImage: "square.and.arrow.up")
                        }
                    }
                }

                WizKeySection()
            }
            .navigationTitle("Check my lights")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

private struct ResultRow: View {
    let result: LightCheck.LightResult
    let running: Bool

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if let verdict = result.verdict {
                    Image(systemName: verdict.symbol)
                        .foregroundStyle(verdict.isGood ? Color.green : (verdict == .slow ? .yellow : .orange))
                } else if running {
                    ProgressView()
                } else {
                    Image(systemName: "circle.dashed").foregroundStyle(.secondary)
                }
            }
            .frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(result.name)
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var detail: String {
        var parts: [String] = [result.verdict?.title ?? (running ? "Checking…" : "Not checked")]
        if let ms = result.steps.compactMap(\.milliseconds).max(), result.verdict?.isGood == true { parts.append("answers in \(ms) ms") }
        if !result.firmware.isEmpty { parts.append("firmware \(result.firmware)") }
        return parts.joined(separator: " · ")
    }
}

/// Shown when lights refuse unsigned changes: the two ways to fix it.
struct PermissionFixSection: View {
    var keyRejected = false

    var body: some View {
        Section {
            if keyRejected {
                Text("Key not accepted. Export it again from the WiZ app.")
            } else {
                Text("Do one of these in the WiZ app:")
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Allow all controls").font(.subheadline.weight(.semibold))
                Text("Settings › Security › Allow all controls")
                    .font(.subheadline)
            }
            .padding(.vertical, 2)
            VStack(alignment: .leading, spacing: 6) {
                Text("Or add your WiZ key").font(.subheadline.weight(.semibold))
                Text("Home settings › Integrations › Local integrations › Export, then Choose WiZ file below")
                    .font(.subheadline)
            }
            .padding(.vertical, 2)
        } header: {
            Text("How to fix")
        }
    }
}

/// Add, replace or remove the WiZ key.
struct WizKeySection: View {
    @State private var model = LightsModel.shared
    @State private var isSet = WizKey.isSet
    @State private var choosingFile = false
    @State private var pasting = false
    @State private var pasted = ""
    @State private var message: String?

    var body: some View {
        Section {
            if isSet {
                Label("WiZ key added", systemImage: "key.fill")
            }
            Button { choosingFile = true } label: {
                Label(isSet ? "Replace with a new WiZ file" : "Choose WiZ file", systemImage: "doc.badge.plus")
            }
            Button { pasting = true } label: {
                Label("Paste the key instead", systemImage: "doc.on.clipboard")
            }
            if isSet {
                Button(role: .destructive) {
                    WizKey.remove()
                    isSet = false
                    model.keyChanged()
                    message = "Key removed."
                } label: {
                    Label("Remove the key", systemImage: "trash")
                }
            }
            if let message {
                Text(message).font(.footnote).foregroundStyle(.secondary)
            }
        } header: {
            Text("WiZ key")
        } footer: {
            Text("Kept on this iPhone only.")
        }
        .fileImporter(isPresented: $choosingFile, allowedContentTypes: [.json, .plainText, .data]) { result in
            guard case .success(let url) = result else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            guard let data = try? Data(contentsOf: url), data.count < 5_000_000 else {
                message = "Couldn't open that file."
                return
            }
            let read = WizKey.readExport(data)
            WizKey.saveInventory(read.devices)
            if let key = read.key, WizKey.save(key) {
                isSet = true
                model.keyChanged()
                message = "Key added."
            } else {
                message = "No WiZ key in that file."
            }
        }
        .alert("Paste your WiZ key", isPresented: $pasting) {
            TextField("32 letters and numbers", text: $pasted)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Button("Add") {
                if WizKey.save(pasted) {
                    isSet = true
                    model.keyChanged()
                    message = "Key added."
                } else {
                    message = "Not a valid key."
                }
                pasted = ""
            }
            Button("Cancel", role: .cancel) { pasted = "" }
        } message: {
            Text("udp_signing_key from the WiZ export")
        }
    }
}
