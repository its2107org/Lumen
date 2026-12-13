import Foundation
import UIKit
import WidgetKit

/// "Check my lights": tests every light the way an engineer would, on its own, and says plainly what's
/// wrong with each. It reads each light, sends a change that leaves it exactly as it is (unsigned, then
/// signed if a WiZ key is set up), reads it back, and times everything. The result can be shared as text;
/// it never includes the WiZ key.
@MainActor
@Observable
final class LightCheck {
    static let shared = LightCheck()

    enum Verdict: Equatable {
        case works
        case slow
        case worksWithKey
        case needsPermission
        case keyRejected
        case refused(Int)
        case notReachable
        case wrongLight

        var title: String {
            switch self {
            case .works: "Works"
            case .slow: "Works, but slow to answer"
            case .worksWithKey: "Works (with WiZ key)"
            case .needsPermission: "Needs WiZ permission"
            case .keyRejected: "WiZ key not accepted"
            case .refused(let code): "Refuses changes (\(code))"
            case .notReachable: "Not reachable"
            case .wrongLight: "A different light has its address"
            }
        }

        var symbol: String {
            switch self {
            case .works, .worksWithKey: "checkmark.circle.fill"
            case .slow: "tortoise.fill"
            case .needsPermission, .keyRejected: "lock.fill"
            case .refused: "xmark.octagon.fill"
            case .notReachable, .wrongLight: "wifi.exclamationmark"
            }
        }

        var isGood: Bool { self == .works || self == .slow || self == .worksWithKey }
    }

    struct Step: Equatable {
        var label: String
        var outcome: String
        var milliseconds: Int?
    }

    struct LightResult: Identifiable, Equatable {
        let id: String
        var name: String
        var address: String
        var model = ""
        var firmware = ""
        var signsReplies = false
        var verdict: Verdict?
        var steps: [Step] = []
        var signal: Int?
    }

    private(set) var isRunning = false
    /// Lumen was left or the phone locked during the last check, so its timings include frozen time.
    private(set) var interrupted = false
    private(set) var results: [LightResult] = []
    private(set) var finishedAt: Date?
    private(set) var unknownFound: [WizLink.Found] = []
    private(set) var knownButMissing: [WizKey.KnownDevice] = []
    private(set) var searchSummary = ""
    /// Everything else in one place: what's on the main page and how it's controlled, Apple Home, the plug,
    /// the Govee light, automations and widgets.
    private(set) var snapshot: [String] = []
    /// Lights found at a new address during the check.
    private(set) var moved: [String] = []

    var needsPermission: Bool { results.contains { $0.verdict == .needsPermission } }
    var keyRejected: Bool { results.contains { $0.verdict == .keyRejected } }

    var summary: String {
        guard !results.isEmpty else { return "No lights to check yet." }
        var counts: [String: Int] = [:]
        for result in results { counts[result.verdict.map(Self.group) ?? "Checking", default: 0] += 1 }
        let order = ["Work", "Need WiZ permission", "WiZ key not accepted", "Refuse changes", "Not reachable", "Checking"]
        return order.compactMap { key in counts[key].map { "\($0) \(key.lowercased())" } }.joined(separator: " · ")
    }

    private static func group(_ verdict: Verdict) -> String {
        switch verdict {
        case .works, .slow, .worksWithKey: "Work"
        case .needsPermission: "Need WiZ permission"
        case .keyRejected: "WiZ key not accepted"
        case .refused: "Refuse changes"
        case .notReachable, .wrongLight: "Not reachable"
        }
    }

    func run() async {
        guard !isRunning else { return }
        isRunning = true
        // Keeps the screen on for the check, and notes if Lumen is left or the phone locks anyway
        // (time spent frozen would otherwise show up as a light being slow).
        interrupted = false
        UIApplication.shared.isIdleTimerDisabled = true
        let watcher = NotificationCenter.default.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { LightCheck.shared.interrupted = true }
        }
        LightsModel.shared.checkRunning = true
        defer {
            isRunning = false
            UIApplication.shared.isIdleTimerDisabled = false
            NotificationCenter.default.removeObserver(watcher)
            LightsModel.shared.checkRunning = false
        }
        let model = LightsModel.shared
        unknownFound = []
        knownButMissing = []
        await model.findGovee(force: true)
        results = model.bulbs.filter { !LightLink.isGovee($0.id) }.map { LightResult(id: $0.id, name: $0.name, address: $0.address, signal: $0.signal) }

        // First, a search, so lights that moved address are tested where they are now.
        var found: [WizLink.Found] = []
        for await light in WizLink.search(extraAddresses: model.bulbs.map(\.address), rounds: 3, minimumDuration: 24) {
            found.append(light)
        }
        searchSummary = WizLink.lastSearchReport
        for light in found {
            if let index = results.firstIndex(where: { $0.id == light.mac }) {
                results[index].address = light.address
                results[index].signsReplies = light.signsReplies
            }
        }
        let oldAddresses = Dictionary(model.bulbs.map { ($0.id, $0.address) }, uniquingKeysWith: { a, _ in a })
        model.takeAddresses(from: found)
        moved = model.bulbs.filter { oldAddresses[$0.id] != nil && oldAddresses[$0.id] != $0.address }
            .map { "\($0.name) \(oldAddresses[$0.id] ?? "") → \($0.address)" }
        unknownFound = found.filter { light in !model.bulbs.contains { $0.id == light.mac } }
        let inventory = WizKey.inventory
        knownButMissing = inventory.filter { device in
            !found.contains { $0.mac == device.mac } && !model.bulbs.contains { $0.id == device.mac }
        }

        // Then each light, a few at a time so the Wi-Fi isn't swamped.
        let jobs: [(LightResult, LightKind)] = model.bulbs.filter { !LightLink.isGovee($0.id) }.compactMap { bulb in
            results.first(where: { $0.id == bulb.id }).map { ($0, bulb.kind) }
        }
        await withTaskGroup(of: LightResult.self) { group in
            var next = 0
            while next < min(3, jobs.count) {
                let (start, kind) = jobs[next]
                group.addTask { await Self.check(start, kind: kind) }
                next += 1
            }
            for await result in group {
                if let index = results.firstIndex(where: { $0.id == result.id }) { results[index] = result }
                if next < jobs.count {
                    let (start, kind) = jobs[next]
                    group.addTask { await Self.check(start, kind: kind) }
                    next += 1
                }
            }
        }
        // The Govee lamp too: how quickly it answers over Wi-Fi, and whether it takes a change.
        for bulb in model.bulbs where LightLink.isGovee(bulb.id) {
            results.append(await Self.checkGovee(bulb))
        }
        model.takeCheckResults(results)
        // The light tests are done: status checks resume, so the snapshot reads the lights afresh.
        LightsModel.shared.checkRunning = false
        snapshot = await Self.takeSnapshot()
        finishedAt = Date()
        UINotificationFeedbackGenerator().notificationOccurred(results.allSatisfy { $0.verdict?.isGood == true } ? .success : .warning)
    }

    private nonisolated static func elapsed(since start: Date) -> Int { Int(Date().timeIntervalSince(start) * 1000) }

    private nonisolated static func describe(_ outcome: WizLink.Outcome) -> String {
        switch outcome {
        case .succeeded: "accepted"
        case .rejected(let code, let message): "refused \(code) \(message)"
        case .superseded: "replaced by a newer change"
        case .timedOut: "no answer"
        }
    }

    /// Tests one light. The test change is "stay as you are" (the light's own current on/off), so
    /// nothing visibly changes.
    /// A Govee lamp: reads it (it may need waking), then sends the state it's already in (nothing visible changes).
    nonisolated static func checkGovee(_ bulb: Bulb) async -> LightResult {
        var result = LightResult(id: bulb.id, name: bulb.name, address: bulb.address, signal: nil)
        result.model = bulb.model
        let userTicket = Sequencer.latest(for: bulb.id)
        var start = Date()
        let pilot = await GoveeLink.getPilot(bulb.address, schedule: WizLink.patientSchedule)
        result.steps.append(Step(label: "Read", outcome: pilot == nil ? "no answer" : "answered", milliseconds: pilot == nil ? nil : elapsed(since: start)))
        guard let pilot else {
            result.verdict = .notReachable
            return result
        }
        let isOn = pilot["state"] as? Bool ?? true
        // Changed from Lumen meanwhile: not sent "as it was" over that.
        guard Sequencer.latest(for: bulb.id) == userTicket else {
            result.steps.append(Step(label: "Change", outcome: "skipped: the light was changed during the check", milliseconds: nil))
            result.verdict = .works
            return result
        }
        start = Date()
        let bulbID = bulb.id
        let outcome = await GoveeLink.setPilot(["state": isOn], on: bulb.address, key: "check-" + bulb.id, schedule: WizLink.patientSchedule,
                                               stopIf: { Sequencer.latest(for: bulbID) != userTicket })
        if case .superseded = outcome { result.verdict = .works; return result }
        let changeTime = elapsed(since: start)
        result.steps.append(Step(label: "Change (stays \(isOn ? "on" : "off"))", outcome: describe(outcome), milliseconds: outcome.answered ? changeTime : nil))
        if case .succeeded = outcome { result.verdict = changeTime > 1500 ? .slow : .works } else { result.verdict = .notReachable }
        return result
    }

    nonisolated static func check(_ light: LightResult, kind: LightKind) async -> LightResult {
        var result = light
        let address = light.address
        let refusedBefore = LinkHealth.refusals(for: address)
        // The light's own changes (taps, widgets) win: once one is made during the check, the check stops
        // sending "on/off as it was", which would undo it.
        let userTicket = Sequencer.latest(for: light.id)
        let lightID = light.id
        let userChanged: @Sendable () -> Bool = { Sequencer.latest(for: lightID) != userTicket }

        // 1. Read it.
        var start = Date()
        let read = await WizLink.send("getPilot", to: address, schedule: WizLink.patientSchedule)
        result.steps.append(Step(label: "Read", outcome: describe(read), milliseconds: read.answered ? elapsed(since: start) : nil))
        guard let reply = read.reply, let pilot = reply["result"] as? [String: Any] else {
            result.verdict = .notReachable
            return result
        }
        let readTime = elapsed(since: start)
        if reply["hmac"] != nil { result.signsReplies = true }
        if let mac = pilot["mac"] as? String, WizKey.normalisedMac(mac) != light.id {
            result.verdict = .wrongLight
            return result
        }
        result.signal = pilot["rssi"] as? Int
        let isOn = pilot["state"] as? Bool ?? true
        result.steps.append(Step(label: "Reading", outcome: WizKey.orderedJSON(pilot.filter { $0.key != "mac" && $0.key != "sigTs" }) ?? "-", milliseconds: nil))

        // 2. What it is.
        if let system = await WizLink.request("getSystemConfig", to: address, schedule: WizLink.patientSchedule)?["result"] as? [String: Any] {
            result.model = system["moduleName"] as? String ?? ""
            result.firmware = system["fwVersion"] as? String ?? ""
        }
        if let user = await WizLink.request("getUserConfig", to: address, schedule: WizLink.patientSchedule)?["result"] as? [String: Any] {
            let fades = ["fadeIn", "fadeOut", "dftDim", "pwmFreq"].compactMap { key in user[key].map { "\(key) \($0)" } }
            if !fades.isEmpty { result.steps.append(Step(label: "Settings", outcome: fades.joined(separator: ", "), milliseconds: nil)) }
        }
        // Five quick reads in a row: the first can include waking the light; the rest show its usual speed.
        var pings: [String] = []
        for _ in 0..<5 {
            let pingStart = Date()
            let ping = await WizLink.send("getPilot", to: address, schedule: WizLink.patientSchedule)
            pings.append(ping.answered ? "\(elapsed(since: pingStart))" : "-")
            try? await Task.sleep(for: .milliseconds(150))
        }
        result.steps.append(Step(label: "Quick reads (ms)", outcome: pings.joined(separator: " ") + " · phone refused to send \(LinkHealth.refusals(for: address) - refusedBefore)×", milliseconds: nil))

        // 3. A change that changes nothing, unsigned.
        start = Date()
        guard !userChanged() else {
            result.steps.append(Step(label: "Changes", outcome: "skipped: the light was changed during the check", milliseconds: nil))
            result.verdict = .works
            return result
        }
        let unsigned = await WizLink.send("setPilot", params: ["state": isOn], to: address, schedule: WizLink.patientSchedule,
                                          key: "check-" + light.id, signed: false, stopIf: userChanged)
        let unsignedTime = elapsed(since: start)
        result.steps.append(Step(label: "Change, unsigned", outcome: describe(unsigned), milliseconds: unsigned.answered ? unsignedTime : nil))

        // 4. The same, signed, if there's a key.
        var signed: WizLink.Outcome?
        var signedTime = 0
        // With a key, the signed try decides whether a refusal means "needs permission"; skipped for a tap.
        let skippedForUser = WizKey.isSet && userChanged()
        if WizKey.isSet && !skippedForUser {
            start = Date()
            let outcome = await WizLink.send("setPilot", params: ["state": isOn], to: address, schedule: WizLink.patientSchedule,
                                             key: "check-" + light.id, signed: true, stopIf: userChanged)
            signedTime = elapsed(since: start)
            signed = outcome
            result.steps.append(Step(label: "Change, signed", outcome: describe(outcome), milliseconds: outcome.answered ? signedTime : nil))
        }

        // 5. How quickly a tap lands: a brightness change that keeps today's level, as the app sends it and
        // as a widget sends it (quicker resends, no double-check).
        if isOn, kind.hasBrightness, let dimming = pilot["dimming"] as? Int, !userChanged() {
            start = Date()
            let bright = await WizLink.send("setPilot", params: ["state": true, "dimming": dimming], to: address,
                                            schedule: WizLink.patientSchedule, key: "check-" + light.id, stopIf: userChanged)
            result.steps.append(Step(label: "Brightness tap (app)", outcome: describe(bright), milliseconds: bright.answered ? elapsed(since: start) : nil))
        }
        var widgetTimes: [String] = []
        for _ in 0..<3 where !userChanged() {
            start = Date()
            let tap = await WizLink.send("setPilot", params: ["state": isOn], to: address, schedule: WizLink.quickSchedule, key: "check-" + light.id, stopIf: userChanged)
            widgetTimes.append(tap.succeeded ? "\(elapsed(since: start))" : "missed")
            try? await Task.sleep(for: .milliseconds(200))
        }
        result.steps.append(Step(label: "On/off taps, widget style (ms)", outcome: widgetTimes.joined(separator: " "), milliseconds: nil))

        // 6. Read back.
        if let after = await WizLink.getPilot(address) {
            let same = (after["state"] as? Bool) == isOn
            result.steps.append(Step(label: "Read back", outcome: same ? "unchanged (as intended)" : "changed", milliseconds: nil))
        }

        // Verdict.
        let slowest = max(readTime, unsignedTime, signedTime)
        // Stopped because the light was changed from Lumen meanwhile: it answered the read, so it works.
        if case .superseded = unsigned { result.verdict = .works; return result }
        if case .superseded? = signed { result.verdict = .works; return result }
        // Signed step skipped because the light was changed meanwhile: an unsigned refusal alone proves nothing.
        if skippedForUser, case .rejected = unsigned { result.verdict = .works; return result }
        switch (unsigned, signed) {
        case (.succeeded, _):
            result.verdict = slowest > 1500 ? .slow : .works
        case (_, .succeeded?):
            result.verdict = .worksWithKey
        case (_, .rejected(let code, _)?) where code == -32605:
            result.verdict = .keyRejected
        case (.rejected(let code, _), nil) where code == -32602 || code == -32605:
            result.verdict = .needsPermission
        case (.rejected(let code, _), _):
            result.verdict = .refused(code)
        default:
            result.verdict = .notReachable
        }
        return result
    }

    /// Describes the whole app as Ian sees it, for the report.
    static func takeSnapshot() async -> [String] {
        let model = LightsModel.shared
        // The check talks to the lights directly, so bring the screen up to date first.
        await model.refreshNow()
        let hub = HomeHub.shared
        var lines: [String] = []
        lines.append("== Network")
        lines.append("Wi-Fi: \(LocalNetwork.ownAddress() ?? "none") · route: \(model.isAway ? "AWAY (through Apple Home)" : model.isHome ? "home (direct to lights)" : "not sure yet") · Apple Home \(hub.status == .ready ? "ready" : "\(hub.status)") · home hub \(hub.hasHub ? "connected" : "not connected")")

        lines.append("Mac hub: \(LightsModel.isHub ? "this Mac" : (HubLink.address ?? "not found")) · shared secret \(HubLink.hasKey ? "yes" : "no (iCloud Keychain)")")
        lines.append("")
        lines.append("== Main page, top to bottom")
        lines.append("Moods: " + (model.moods.isEmpty ? "none" : model.moods.map(\.name).joined(separator: ", ")))
        func describe(_ bulb: Bulb) -> String {
            let route = LightLink.isGovee(bulb.id) ? "Govee over Wi-Fi" : "WiZ over Wi-Fi"
            let twin = hub.twin(for: bulb)
            let linked = hub.links[bulb.id] != nil
            let partners = model.home.partners(of: bulb.id).map(\.name)
            return "  \(bulb.name)\(partners.isEmpty ? "" : " (+ \(partners.joined(separator: ", ")))") · \(bulb.kind.label) · …\(bulb.id.suffix(4)) at \(bulb.address) · \(route) · \(!bulb.reachable ? "NOT RESPONDING" : bulb.state.on ? bulb.state.summary + " \(bulb.state.brightness)%" : "Off")"
                + " · Apple Home: \(twin.map { "\($0.name)\(linked ? " (matched)" : " (same name)")" } ?? "no match")"
        }
        let roomNames = Set(model.rooms.filter { !model.bulbs(in: $0).isEmpty }.map { $0.name.lowercased() })
        for room in model.rooms {
            let bulbs = model.bulbs(in: room)
            guard !bulbs.isEmpty else { lines.append("Room \(room.name): empty (not shown)"); continue }
            lines.append("Room \(room.name):")
            for bulb in bulbs { lines.append(describe(bulb)) }
            for light in hub.homeOnlyLights where light.room.lowercased() == room.name.lowercased() {
                lines.append("  \(light.name) · from Apple Home · \(light.maker) · \(light.isOn ? "on \(light.brightness)%" : "off")")
            }
        }
        let others = model.home.unassigned
        if !others.isEmpty {
            lines.append("Other lights (no room):")
            for bulb in others { lines.append(describe(bulb)) }
        }
        let more = hub.homeOnlyLights.filter { !roomNames.contains($0.room.lowercased()) }
        if !more.isEmpty {
            lines.append("More lights (Apple Home only):")
            for light in more {
                lines.append("  \(light.name) · \(light.maker.isEmpty ? "maker unknown" : light.maker) · room \(light.room) · \(light.isOn ? "on \(light.brightness)%" : "off")")
            }
        }
        if !hub.plugs.isEmpty {
            lines.append("Plugs (Apple Home):")
            for plug in hub.plugs {
                let start = Date()
                let now = await hub.readNow(plug.id)
                lines.append("  \(plug.name) · \(plug.maker) · \(now?.isOn == true ? "on" : "off") · read in \(Int(Date().timeIntervalSince(start) * 1000)) ms")
            }
        }
        for bulb in model.bulbs where LightLink.isGovee(bulb.id) {
            let start = Date()
            let status = await GoveeLink.getPilot(bulb.address, schedule: WizLink.patientSchedule)
            lines.append("Govee \(bulb.name): \(status == nil ? "NO ANSWER" : "answered in \(Int(Date().timeIntervalSince(start) * 1000)) ms")")
        }
        if !model.bulbs.contains(where: { LightLink.isGovee($0.id) }) { lines.append("Govee: no Govee light found over Wi-Fi") }
        let repeated = MainPage.duplicates()
        lines.append("Tiles on main page: \(MainPage.tiles().count)")
        lines.append(repeated.isEmpty ? "Shown twice: none" : "SHOWN TWICE: " + repeated.joined(separator: "; "))

        lines.append("")
        lines.append("== Apple Home (\(hub.lights.count) lights and plugs)")
        let linkedTo = Dictionary(hub.links.map { ($0.value, $0.key) }, uniquingKeysWith: { a, _ in a })
        for light in hub.lights {
            let lumen = linkedTo[light.id].flatMap { model.bulb($0)?.name } ?? model.bulbs.first { hub.twin(named: $0.name)?.id == light.id }?.name
            let shown = hub.homeOnlyLights.contains { $0.id == light.id }
            lines.append("  \(light.name) · \(light.room.isEmpty ? "no room" : light.room) · \(light.maker.isEmpty ? "maker unknown" : light.maker) · \(light.isPlug ? "plug" : light.colour ? "colour" : "white") · \(lumen.map { "is Lumen's \($0)" } ?? (shown ? "shown as its own tile" : light.isPlug ? "plug tile" : "hidden"))")
        }
        let attempts = (UserDefaults.standard.dictionary(forKey: "lumen.matchTried") as? [String: Int]) ?? [:]
        if !attempts.isEmpty {
            lines.append("Matching tries that failed: " + attempts.map { id, count in "\(hub.light(id)?.name ?? "?") ×\(count)" }.joined(separator: ", "))
        }

        lines.append("")
        lines.append("== Automations (run by the home hub)")
        if hub.automations.isEmpty { lines.append("  none") }
        for automation in hub.automations {
            let onHub = hub.registered(automation)
            let problem = automation.enabled && onHub.enabled == 0 ? " · NOT ON THE HOME HUB" : ""
            lines.append("  \(automation.kind.title) · \(automation.time) \(automation.dayText) · \(automation.enabled ? "on" : "off") · \(hub.names(for: automation.lightIDs)) · hub has \(onHub.enabled)/\(onHub.total)\(problem)")
        }

        lines.append("")
        lines.append("== Health")
        lines.append("Local network permission: \(LinkHealth.looksBlocked ? "BLOCKED" : "ok") · Apple Home permission: \(hub.status == .notAllowed ? "NOT ALLOWED" : "ok")")
        let saved = HomeStore.load()
        let widgetsMatch = saved.bulbs.map(\.id) == model.bulbs.map(\.id) && saved.bulbs.map(\.name) == model.bulbs.map(\.name) && saved.rooms == model.rooms
        lines.append("Widgets' saved copy: \(widgetsMatch ? "in step with the app" : "OUT OF STEP (\(saved.bulbs.count) lights saved, \(model.bulbs.count) in app)")")
        let unreachable = model.bulbs.filter { !$0.reachable }
        lines.append("Not responding: \(unreachable.isEmpty ? "none" : unreachable.map(\.name).joined(separator: ", "))")
        let names = Dictionary(grouping: model.bulbs, by: { $0.name.lowercased() }).filter { $0.value.count > 1 }.keys
        if !names.isEmpty { lines.append("Same name used twice: " + names.sorted().joined(separator: ", ")) }
        let addresses = Dictionary(grouping: model.bulbs, by: \.address).filter { $0.value.count > 1 }.keys
        if !addresses.isEmpty { lines.append("TWO LIGHTS AT ONE ADDRESS: " + addresses.sorted().joined(separator: ", ")) }
        let known = Set(model.bulbs.map(\.id))
        let staleMoods = model.moods.filter { $0.settings.keys.contains { !known.contains($0) } }.map(\.name)
        if !staleMoods.isEmpty { lines.append("Moods with forgotten lights: " + staleMoods.joined(separator: ", ")) }
        let emptyRooms = model.rooms.filter { model.bulbs(in: $0).isEmpty }.map(\.name)
        if !emptyRooms.isEmpty { lines.append("Empty rooms (hidden): " + emptyRooms.joined(separator: ", ")) }
        let staleLinks = hub.links.filter { !$0.value.isEmpty && hub.light($0.value) == nil }.count
        if staleLinks > 0 { lines.append("Matches pointing at lights no longer in Apple Home: \(staleLinks)") }
        lines.append("Low Power Mode: \(ProcessInfo.processInfo.isLowPowerModeEnabled ? "ON" : "off") · Background refresh: \(UIApplication.shared.backgroundRefreshStatus == .available ? "allowed" : "OFF")")
        if let error = hub.lastError { lines.append("Last Apple Home error: \(error)") }

        lines.append("")
        lines.append("== Widgets on this phone")
        let widgets = (try? await WidgetCenter.shared.currentConfigurations()) ?? []
        lines.append(widgets.isEmpty ? "  none" : widgets.map { "  \($0.kind) \($0.family)" }.joined(separator: "\n"))
        return lines
    }

    /// Plain text to share. Never includes the WiZ key.
    var reportText: String {
        var lines: [String] = []
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        lines.append("Lumen light check \(finishedAt.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "")")
        // The WiZ key is only mentioned when one is set up (lights that work without it don't need it).
        lines.append("App \(version) (\(build))\(WizKey.isSet ? " · WiZ key set up" : "") · \(ProcessInfo.processInfo.isMacCatalystApp ? "macOS \(ProcessInfo.processInfo.operatingSystemVersionString)" : "iOS \(UIDevice.current.systemVersion)")")
        lines.append(summary)
        if interrupted { lines.append("NOTE: the phone locked or Lumen was left during this check, so some times include that pause. Run it again with Lumen open for true timings.") }
        lines.append("Search: \(searchSummary)")
        lines.append("")
        for result in results {
            var head = "\(result.name): \(result.verdict?.title ?? "not checked")"
            // A bulb combined with another has no tile of its own; say which it belongs to.
            if let lead = LightsModel.shared.home.bulbs.first(where: { $0.id == result.id })?.joinedTo,
               let leadName = LightsModel.shared.home.bulbs.first(where: { $0.id == lead })?.name {
                head += " · combined with \(leadName)"
            }
            head += " · \(result.address) · …\(result.id.suffix(4))"
            if !result.model.isEmpty { head += " · \(result.model)" }
            if !result.firmware.isEmpty { head += " fw \(result.firmware)" }
            if result.signsReplies { head += " · signs replies" }
            if let signal = result.signal { head += " · signal \(signal)" }
            lines.append(head)
            for step in result.steps {
                lines.append("   \(step.label): \(step.outcome)\(step.milliseconds.map { " in \($0) ms" } ?? "")")
            }
        }
        let govee = LightsModel.shared.bulbs.filter { LightLink.isGovee($0.id) }
        lines.append("")
        lines.append(govee.isEmpty ? "Govee lights over Wi-Fi: none found" : "Govee lights over Wi-Fi: " + govee.map { "\($0.name) \($0.model) at \($0.address) (\($0.reachable ? $0.state.summary : "not answering"))" }.joined(separator: ", "))
        let plugs = HomeHub.shared.plugs
        if !plugs.isEmpty {
            lines.append("")
            lines.append("Plugs through Apple Home: " + plugs.map { "\($0.name) (\($0.isOn ? "on" : "off"))" }.joined(separator: ", "))
        }
        let everyone = LightsModel.shared.bulbs
        let notAway = everyone.filter { HomeHub.shared.twin(for: $0) == nil }
        lines.append("Away from home: \(everyone.count - notAway.count) of \(everyone.count)" + (notAway.isEmpty ? "" : " · Wi-Fi only: " + notAway.map(\.name).joined(separator: ", ")))
        let homeLights = HomeHub.shared.lights.filter { !$0.isPlug }
        if !homeLights.isEmpty {
            let shown = Set(HomeHub.shared.homeOnlyLights.map(\.id))
            lines.append("Lights in Apple Home: " + homeLights.map { "\($0.name)\($0.room.isEmpty ? "" : " in \($0.room)")\($0.colour ? ", colour" : "")\(shown.contains($0.id) ? ", shown" : "")" }.joined(separator: ", "))
        }
        if !unknownFound.isEmpty {
            lines.append("")
            lines.append("Found but not added: " + unknownFound.map { "\($0.address) …\($0.mac.suffix(4))" }.joined(separator: ", "))
        }
        if !knownButMissing.isEmpty {
            lines.append("Known to WiZ, not reached: " + knownButMissing.map { "\($0.name ?? "Unnamed") …\($0.mac.suffix(4))" }.joined(separator: ", "))
        }
        if !moved.isEmpty { lines.append("Moved to a new address: " + moved.joined(separator: ", ")) }
        if !snapshot.isEmpty {
            lines.append("")
            lines += snapshot
        }
        return lines.joined(separator: "\n")
    }
}
