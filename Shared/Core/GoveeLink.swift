import Darwin
import Foundation

/// Talks to Govee lights directly over the home Wi-Fi, once "LAN Control" is switched on for the light
/// in the Govee Home app. Govee lights listen on port 4003 for changes, answer status questions on the
/// phone's port 4002, and say who they are when asked on port 4001.
///
/// Govee lights don't answer changes, so Lumen asks for the light's status afterwards to know it worked.
enum GoveeLink {
    static let scanPort: UInt16 = 4001
    static let replyPort: UInt16 = 4002
    static let commandPort: UInt16 = 4003
    static let idPrefix = "govee-"

    /// One socket on the port Govee lights answer to. A reader thread files every answer as it arrives,
    /// so a slow status check never holds up a change.
    private static let condition = NSCondition()
    nonisolated(unsafe) private static var socket: UDPSocket?
    /// Latest status per light address, with when it arrived.
    nonisolated(unsafe) private static var statuses: [String: (Date, [String: Any])] = [:]
    nonisolated(unsafe) private static var scanned: [String: Found] = [:]
    private static let sendQueue = DispatchQueue(label: "lumen.govee.send", qos: .userInteractive)

    /// Opens the socket and starts the reader the first time. Must be called with `condition` locked.
    private static func openSocket() -> UDPSocket? {
        if let socket { return socket }
        guard let opened = UDPSocket(bindingTo: replyPort) else { return nil }
        socket = opened
        let reader = Thread {
            while true {
                guard let (data, from) = opened.receive(timeout: 5) else {
                    if opened.broken {
                        // Let the next send open a fresh socket and reader.
                        condition.lock()
                        if socket === opened { socket = nil }
                        condition.unlock()
                        return
                    }
                    continue
                }
                guard let reply = decode(data) else { continue }
                condition.lock()
                switch reply.cmd {
                case "devStatus": statuses[from] = (Date(), pilot(fromStatus: reply.data))
                case "scan":
                    if let device = reply.data["device"] as? String {
                        let address = (reply.data["ip"] as? String) ?? from
                        scanned[device] = Found(address: address, device: device, sku: reply.data["sku"] as? String ?? "")
                    }
                default: break
                }
                condition.broadcast()
                condition.unlock()
                LinkHealth.heard()
            }
        }
        reader.qualityOfService = .userInteractive
        reader.start()
        return opened
    }

    private static func send(_ data: Data, to address: String, port: UInt16) {
        condition.lock()
        let socket = openSocket()
        condition.unlock()
        socket?.send(data, to: address, port: port)
    }

    struct Found: Hashable {
        let address: String
        /// Govee's own device id, e.g. "1F:80:C5:32:32:36:72:4E".
        let device: String
        let sku: String
        var id: String { GoveeLink.idPrefix + device.replacingOccurrences(of: ":", with: "").lowercased() }
    }

    // MARK: Finding

    /// Asks every address on the home network whether it's a Govee light (a few at a time, like the WiZ search).
    /// Govee lights doze on Wi-Fi (as seen on Ian's lamp: no answer to two full sweeps, then an answer), so
    /// this keeps going round for `duration` seconds, asking each address both "who are you" (port 4001) and
    /// "how are you" (port 4003). An address that answers only the second is then asked who it is directly.
    static func scan(knownAddresses: [String] = [], duration: TimeInterval = 6) async -> [Found] {
        if WizLink.offline { return [] }
        var targets = knownAddresses.filter { LocalNetwork.parse($0) != nil }
        var seen = Set(targets)
        for address in LocalNetwork.neighbourAddresses() where seen.insert(address).inserted { targets.append(address) }
        guard !targets.isEmpty, let ask = message("scan", ["account_topic": "reserve"]),
              let status = message("devStatus", [:]) else { return [] }
        return await withCheckedContinuation { continuation in
            sendQueue.async {
                condition.lock(); scanned = [:]; condition.unlock()
                let started = Date()
                func foundAddresses() -> Set<String> {
                    condition.lock(); defer { condition.unlock() }
                    return Set(scanned.values.map(\.address))
                }
                func statusOnly() -> [String] {
                    condition.lock(); defer { condition.unlock() }
                    let named = Set(scanned.values.map(\.address))
                    return statuses.filter { $0.value.0 >= started && !named.contains($0.key) }.map(\.key)
                }
                repeat {
                    let found = foundAddresses()
                    for (index, target) in targets.enumerated() where !found.contains(target) {
                        if Date().timeIntervalSince(started) > duration { break }
                        send(ask, to: target, port: scanPort)
                        send(status, to: target, port: commandPort)
                        // A few at a time, so the phone can look each address up on the Wi-Fi.
                        if index % 4 == 3 { Thread.sleep(forTimeInterval: 0.02) }
                    }
                    Thread.sleep(forTimeInterval: 0.4)
                } while Date().timeIntervalSince(started) < duration && !targets.isEmpty
                // Awake but unnamed: ask it directly a few times.
                for address in statusOnly() {
                    for _ in 0..<8 where !foundAddresses().contains(address) {
                        send(ask, to: address, port: scanPort)
                        Thread.sleep(forTimeInterval: 0.3)
                    }
                }
                condition.lock(); let found = Array(scanned.values); condition.unlock()
                continuation.resume(returning: found)
            }
        }
    }

    // MARK: Status and changes

    /// The light's state, in the same shape a WiZ light reports, so the rest of Lumen reads it the same way.
    /// The lamp's Wi-Fi takes about two seconds to wake from a nap. The every-2-seconds status check keeps
    /// asking quickly (so it never holds up the other lights) and allows several misses before giving up.
    static func getPilot(_ address: String, schedule: [TimeInterval] = WizLink.readSchedule) async -> [String: Any]? {
        if WizLink.offline { return nil }
        return await withCheckedContinuation { continuation in
            Blocking.run(qos: .utility) { continuation.resume(returning: status(address, schedule: schedule)) }
        }
    }

    /// Makes a change described the WiZ way (state, dimming, temp, r/g/b), then checks the light took it.
    static func setPilot(_ params: [String: Any], on address: String, key: String,
                         schedule: [TimeInterval], ticket: Int? = nil, stopIf: (@Sendable () -> Bool)? = nil) async -> WizLink.Outcome {
        if WizLink.offline { return .timedOut }
        let ticket = ticket ?? Sequencer.next(for: key)
        let commands = self.commands(for: params)
        let wantOn = params["state"] as? Bool
        SentLog.note(address, params)
        return await withCheckedContinuation { continuation in
            Blocking.run(qos: .userInteractive) {
                for wait in schedule {
                    guard Sequencer.isCurrent(ticket, for: key), !(stopIf?() ?? false) else { continuation.resume(returning: .superseded); return }
                    for command in commands { send(command, to: address, port: commandPort) }
                    Thread.sleep(forTimeInterval: 0.06)
                    if let pilot = status(address, schedule: [max(0.15, wait)]) {
                        if (wantOn == nil || pilot["state"] as? Bool == wantOn) && took(params, pilot) {
                            continuation.resume(returning: .succeeded(["result": pilot]))
                            return
                        }
                    }
                }
                continuation.resume(returning: .timedOut)
            }
        }
    }

    /// Sends a change without waiting (while a slider is dragged).
    static func fire(_ params: [String: Any], to address: String, key: String) {
        if WizLink.offline { return }
        _ = Sequencer.next(for: key)
        let commands = self.commands(for: params)
        // Straight away, so a drag's messages can't overtake the final value.
        for command in commands { send(command, to: address, port: commandPort) }
    }

    /// WiZ-style settings to Govee messages.
    /// Whether the lamp's status shows everything asked (not just on or off).
    static func took(_ params: [String: Any], _ pilot: [String: Any]) -> Bool {
        if params["state"] as? Bool == false { return true }
        if let level = params["dimming"] as? Int {
            // A status without its brightness doesn't prove the level took.
            guard let now = pilot["dimming"] as? Int, abs(level - now) <= 2 else { return false }
        }
        if let kelvin = params["temp"] as? Int {
            guard let now = pilot["temp"] as? Int, abs(min(9000, max(2000, kelvin)) - now) <= 150 else { return false }
        } else if let red = params["r"] as? Int, let green = params["g"] as? Int, let blue = params["b"] as? Int {
            let top = Double(max(red, green, blue, 1))
            let want = [red, green, blue].map { Int((Double($0) * 255 / top).rounded()) }
            guard let r = pilot["r"] as? Int, let g = pilot["g"] as? Int, let b = pilot["b"] as? Int,
                  abs(r - want[0]) + abs(g - want[1]) + abs(b - want[2]) <= 30 else { return false }
        }
        return true
    }

    static func commands(for params: [String: Any]) -> [Data] {
        var list: [Data?] = []
        if params["state"] as? Bool == false { return [message("turn", ["value": 0])].compactMap { $0 } }
        if params["state"] as? Bool == true { list.append(message("turn", ["value": 1])) }
        if let level = params["dimming"] as? Int { list.append(message("brightness", ["value": min(100, max(1, level))])) }
        if let kelvin = params["temp"] as? Int {
            list.append(message("colorwc", ["color": ["r": 0, "g": 0, "b": 0], "colorTemInKelvin": min(9000, max(2000, kelvin))]))
        } else if let red = params["r"] as? Int, let green = params["g"] as? Int, let blue = params["b"] as? Int {
            let top = Double(max(red, green, blue, 1))
            let scale = { (value: Int) in Int((Double(value) * 255 / top).rounded()) }
            list.append(message("colorwc", ["color": ["r": scale(red), "g": scale(green), "b": scale(blue)], "colorTemInKelvin": 0]))
        }
        return list.compactMap { $0 }
    }

    /// Turns a Govee status into WiZ-style settings.
    static func pilot(fromStatus data: [String: Any]) -> [String: Any] {
        func int(_ value: Any?) -> Int? { (value as? Int) ?? (value as? Double).map { Int($0) } }
        // A status without its on/off says nothing about it (not "off").
        var pilot: [String: Any] = [:]
        if let onOff = int(data["onOff"]) { pilot["state"] = onOff == 1 }
        // A status without its brightness says nothing about it (not "full").
        if let level = int(data["brightness"]) { pilot["dimming"] = min(100, max(1, level)) }
        if let kelvin = int(data["colorTemInKelvin"]), kelvin > 0 {
            pilot["temp"] = kelvin
        } else if let color = data["color"] as? [String: Any] {
            let red = int(color["r"]) ?? 0, green = int(color["g"]) ?? 0, blue = int(color["b"]) ?? 0
            let top = Double(max(red, green, blue, 1))
            // Full-strength channels: Govee's brightness alone says how bright it is.
            pilot["r"] = Int((Double(red) * 255 / top).rounded())
            pilot["g"] = Int((Double(green) * 255 / top).rounded())
            pilot["b"] = Int((Double(blue) * 255 / top).rounded())
        }
        return pilot
    }

    /// Asks for the light's status, resending on the schedule, and waits for a fresh answer.
    private static func status(_ address: String, schedule: [TimeInterval]) -> [String: Any]? {
        guard let ask = message("devStatus", [:]) else { return nil }
        let asked = Date()
        for wait in schedule {
            send(ask, to: address, port: commandPort)
            let deadline = Date().addingTimeInterval(wait)
            condition.lock()
            while true {
                if let (time, pilot) = statuses[address], time >= asked { condition.unlock(); return pilot }
                if !condition.wait(until: deadline) { break }
            }
            condition.unlock()
        }
        return nil
    }

    static func message(_ cmd: String, _ data: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: ["msg": ["cmd": cmd, "data": data]])
    }

    static func decode(_ data: Data) -> (cmd: String, data: [String: Any])? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let msg = object["msg"] as? [String: Any], let cmd = msg["cmd"] as? String else { return nil }
        return (cmd, msg["data"] as? [String: Any] ?? [:])
    }
}

/// Routes each light to the right kind of link, WiZ or Govee.
enum LightLink {
    static func isGovee(_ id: String) -> Bool { id.hasPrefix(GoveeLink.idPrefix) }

    static func getPilot(id: String, address: String) async -> [String: Any]? {
        isGovee(id) ? await GoveeLink.getPilot(address) : await WizLink.getPilot(address)
    }

    static func setPilot(_ params: [String: Any], id: String, address: String, schedule: [TimeInterval],
                         ticket: Int? = nil, allowLonger: Bool = false, stopIf: (@Sendable () -> Bool)? = nil,
                         leavesOn: (dimming: Int, mac: String?)? = nil) async -> WizLink.Outcome {
        if isGovee(id) { return await GoveeLink.setPilot(params, on: address, key: id, schedule: schedule, ticket: ticket, stopIf: stopIf) }
        return await WizLink.send("setPilot", params: params, to: address, schedule: schedule, key: id, ticket: ticket,
                                  allowLonger: allowLonger, stopIf: stopIf, leavesOn: leavesOn)
    }

    static func fire(_ params: [String: Any], id: String, address: String) {
        if isGovee(id) { GoveeLink.fire(params, to: address, key: id) } else { WizLink.fire(params, to: address, key: id) }
    }
}
