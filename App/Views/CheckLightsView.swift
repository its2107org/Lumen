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
                    Text(check.finishedAt == nil
                         ? "Tests every light on its own, without changing how it looks. Takes about a minute."
                         : check.summary)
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
                    } footer: {
                        if !check.knownButMissing.isEmpty {
                            Text("These are in your WiZ home but didn't answer here. Check they're switched on at the wall and on the same Wi-Fi as this phone.")
                        }
                    }
                }

                if check.finishedAt != nil {
                    Section {
                        ShareLink(item: check.reportText) {
                            Label("Share the result", systemImage: "square.and.arrow.up")
                        }
                    } footer: {
                        Text("Plain text: each light's model, address and how it answered. Your WiZ key is never included.")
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
                Text("Your lights didn't accept the WiZ key in Lumen. It may be from a different WiZ home, or out of date. Export it again from the WiZ app (steps below) and choose the new file.")
            } else {
                Text("Newer WiZ lights only obey apps that have permission. Either of these fixes it:")
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Easiest: allow all controls").font(.subheadline.weight(.semibold))
                Text("In the WiZ app, open Settings, then Security, and choose **Allow all controls**. Then come back and tap Check again.")
                    .font(.subheadline)
            }
            .padding(.vertical, 2)
            VStack(alignment: .leading, spacing: 6) {
                Text("Most secure: give Lumen your WiZ key").font(.subheadline.weight(.semibold))
                Text("In the WiZ app, open your home's settings, then **Integrations**, then **Local integrations**, and export. Save the file, then tap **Choose WiZ file** below.")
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
            Text("Only needed if your lights need permission. The key stays in this iPhone's keychain, shared only with Lumen's widgets, and is never sent anywhere.")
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
                message = "Key added" + (read.devices.isEmpty ? "." : ", and \(read.devices.count) WiZ devices noted.") + " Tap Check again to test it."
            } else {
                message = "That file doesn't contain a WiZ key. Use the export from the WiZ app's Local integrations."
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
                    message = "Key added. Tap Check again to test it."
                } else {
                    message = "That isn't a WiZ key. It should be 32 letters (a to f) and numbers."
                }
                pasted = ""
            }
            Button("Cancel", role: .cancel) { pasted = "" }
        } message: {
            Text("It's the \"udp_signing_key\" in the WiZ export file.")
        }
    }
}
