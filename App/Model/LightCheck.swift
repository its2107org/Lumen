import Foundation
import UIKit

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
    private(set) var results: [LightResult] = []
    private(set) var finishedAt: Date?
    private(set) var unknownFound: [WizLink.Found] = []
    private(set) var knownButMissing: [WizKey.KnownDevice] = []
    private(set) var searchSummary = ""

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
        defer { isRunning = false }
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
        model.takeAddresses(from: found)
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
        model.takeCheckResults(results)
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
    nonisolated static func check(_ light: LightResult, kind: LightKind) async -> LightResult {
        var result = light
        let address = light.address
        let refusedBefore = LinkHealth.refusals(for: address)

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
        let unsigned = await WizLink.send("setPilot", params: ["state": isOn], to: address, schedule: WizLink.patientSchedule,
                                          key: "check-" + light.id, signed: false)
        let unsignedTime = elapsed(since: start)
        result.steps.append(Step(label: "Change, unsigned", outcome: describe(unsigned), milliseconds: unsigned.answered ? unsignedTime : nil))

        // 4. The same, signed, if there's a key.
        var signed: WizLink.Outcome?
        var signedTime = 0
        if WizKey.isSet {
            start = Date()
            let outcome = await WizLink.send("setPilot", params: ["state": isOn], to: address, schedule: WizLink.patientSchedule,
                                             key: "check-" + light.id, signed: true)
            signedTime = elapsed(since: start)
            signed = outcome
            result.steps.append(Step(label: "Change, signed", outcome: describe(outcome), milliseconds: outcome.answered ? signedTime : nil))
        }

        // 5. Read back.
        if let after = await WizLink.getPilot(address) {
            let same = (after["state"] as? Bool) == isOn
            result.steps.append(Step(label: "Read back", outcome: same ? "unchanged (as intended)" : "changed", milliseconds: nil))
        }

        // Verdict.
        let slowest = max(readTime, unsignedTime, signedTime)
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

    /// Plain text to share. Never includes the WiZ key.
    var reportText: String {
        var lines: [String] = []
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        lines.append("Lumen light check \(finishedAt.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "")")
        lines.append("App \(version) (\(build)) · WiZ key \(WizKey.isSet ? "set up" : "not set up") · iOS \(UIDevice.current.systemVersion)")
        lines.append(summary)
        lines.append("Search: \(searchSummary)")
        lines.append("")
        for result in results {
            var head = "\(result.name): \(result.verdict?.title ?? "not checked")"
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
        return lines.joined(separator: "\n")
    }
}
