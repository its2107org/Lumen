import Foundation

/// The Mac mini as a light hub. Every change goes to the lights directly and, at the same moment,
/// to the hub, which sends it on and keeps resending to any light that missed it. Each light acts on
/// whichever copy arrives first; the other says the same thing, so it changes nothing. When the Mac is
/// off, nothing waits on it.
///
/// The hub listens on the WiZ port, so the phone's normal search for lights finds it too.
enum HubLink {
    /// Marks the hub's answer to a search.
    static let marker = "lumenHub"
    /// Asks the hub to send changes on.
    static let relayMethod = "lumenRelay"
    /// Tells the hub to stop resending older changes to these lights (sent when a drag starts).
    static let supersedeMethod = "lumenSupersede"
    private static let queue = DispatchQueue(label: "lumen.hub.relay", qos: .userInteractive)
    /// Where the hub listens (changed only by the self-test).
    nonisolated(unsafe) static var port: UInt16 = WizLink.port
    /// How the hub resends to a light: short, so it can never undo a newer change for long.
    static let relaySchedule: [TimeInterval] = [0.06, 0.1, 0.15, 0.2, 0.3, 0.4]
    /// A relayed change older than this is ignored (it's out of date).
    /// (Phones and Macs keep their clocks to well under a second; this leaves room for a slow one.)
    static let freshFor: TimeInterval = 10
    /// The only settings the hub passes on to a light.
    static let allowedKeys: Set<String> = ["state", "dimming", "r", "g", "b", "c", "w", "temp", "sceneId", "speed"]
    /// Lights per message, so a message always fits in one network packet.
    static let lightsPerMessage = 6

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached: String??
    nonisolated(unsafe) private static var socket: UDPSocket?

    /// The hub's address on the home Wi-Fi, if one has been found.
    static var address: String? {
        lock.lock(); defer { lock.unlock() }
        if let cached { return cached }
        let stored = SharedVault.read(service: "lumen.hub", account: "address").flatMap { String(data: $0, encoding: .utf8) }
        cached = .some(stored)
        return stored
    }

    /// When the hub last answered a search. A hub not seen for two weeks is no longer used.
    static var isFresh: Bool {
        guard let seen = SharedVault.read(service: "lumen.hub", account: "seen").flatMap({ String(data: $0, encoding: .utf8) }).flatMap(Double.init)
        else { return true }  // (no record: found before this was kept, or the keychain isn't available)
        return Date().timeIntervalSince1970 - seen < 14 * 24 * 3600
    }

    static func remember(_ address: String?) {
        if address != nil {
            _ = SharedVault.write(Data(String(Date().timeIntervalSince1970).utf8), service: "lumen.hub", account: "seen")
        }
        guard address != self.address else { return }
        if let address {
            _ = SharedVault.write(Data(address.utf8), service: "lumen.hub", account: "address")
        } else {
            SharedVault.delete(service: "lumen.hub", account: "address")
        }
        lock.lock(); cached = .some(address); lock.unlock()
    }

    struct Item {
        let id: String
        let address: String
        let params: [String: Any]
    }

    /// Hands a change to the hub. Sent twice, a few milliseconds apart, in case one is lost. Never on the
    /// caller's thread (it may be the screen's).
    static func relay(_ items: [Item]) {
        send(relayMethod, items)
    }

    /// Stops the hub's resends of older changes to these lights, without sending anything to them.
    static func supersede(_ items: [Item]) {
        send(supersedeMethod, items)
    }

    /// Whether phones hand changes to the hub at all (the Mac keeps the lights awake either way).
    static let phonesUseHub = true

    private static func send(_ method: String, _ items: [Item]) {
        #if targetEnvironment(macCatalyst)
        return  // the Mac is the hub
        #else
        guard phonesUseHub, !WizLink.offline, !items.isEmpty else { return }
        let stamp = Date().timeIntervalSince1970
        queue.async {
            guard let hub = address, hub != LocalNetwork.ownAddress(),
                  hub.hasPrefix("127.") || LocalNetwork.isOnWiFiSubnet(hub), isFresh else { return }
            let payloads = stride(from: 0, to: items.count, by: lightsPerMessage).compactMap { start -> Data? in
                let lights = items[start..<min(start + lightsPerMessage, items.count)].map {
                    ["id": $0.id, "address": $0.address, "pilot": $0.params] as [String: Any]
                }
                return WizLink.message(method, ["stamp": stamp, "lights": lights])
            }
            lock.lock(); defer { lock.unlock() }
            if socket == nil { socket = UDPSocket() }
            for payload in payloads where socket?.send(payload, to: hub, port: port) != true {
                socket = UDPSocket()
                socket?.send(payload, to: hub, port: port)
            }
            Thread.sleep(forTimeInterval: 0.003)
            for payload in payloads { socket?.send(payload, to: hub, port: port) }
            socket?.drain()
        }
        #endif
    }
}

/// The hub itself, run by Lumen on the Mac. It sends on changes from phones on the home Wi-Fi, but
/// only to lights it knows, and answers searches so phones can find it.
final class HubService: @unchecked Sendable {
    static let shared = HubService()

    private let lock = NSLock()
    /// Address -> light id, for the lights this Mac knows.
    private var known: [String: String] = [:]
    private var lastStamp: [String: Double] = [:]
    private var listening: UInt16?
    private(set) var relayed = 0

    func update(lights: [(id: String, address: String)]) {
        lock.lock(); defer { lock.unlock() }
        known = Dictionary(lights.map { ($0.address, $0.id) }, uniquingKeysWith: { a, _ in a })
    }

    /// Starts listening (once). Returns false if the port can't be opened.
    @discardableResult
    func start(port: UInt16 = WizLink.port) -> Bool {
        lock.lock()
        if listening != nil { lock.unlock(); return true }
        guard let socket = UDPSocket(bindingTo: port) else { lock.unlock(); return false }
        listening = port
        lock.unlock()
        let thread = Thread { [weak self] in
            while let self {
                guard let (data, from, fromPort) = socket.receiveWithPort(timeout: 1) else { continue }
                self.handle(data, from: from, port: fromPort, socket: socket)
            }
        }
        thread.name = "Lumen hub"
        thread.qualityOfService = .userInteractive
        thread.start()
        return true
    }

    private func handle(_ data: Data, from: String, port: UInt16, socket: UDPSocket) {
        // Only from this Mac's own Wi-Fi network (not a VPN or any other private network).
        guard from.hasPrefix("127.") || LocalNetwork.isOnWiFiSubnet(from),
              let object = WizLink.decode(data), let method = object["method"] as? String else { return }
        switch method {
        case "getPilot", HubLink.marker:
            if let reply = try? JSONSerialization.data(withJSONObject: ["method": method, "result": [HubLink.marker: 1]]) {
                socket.send(reply, to: from, port: port)
            }
        case HubLink.relayMethod, HubLink.supersedeMethod:
            // With a WiZ key set up on this Mac, it would sign whatever it passed on, so it doesn't pass anything on.
            guard !WizKey.isSet else { return }
            let supersedeOnly = method == HubLink.supersedeMethod
            guard let params = object["params"] as? [String: Any],
                  let stamp = params["stamp"] as? Double,
                  abs(Date().timeIntervalSince1970 - stamp) < HubLink.freshFor,
                  let lights = params["lights"] as? [[String: Any]] else { return }
            for (position, light) in lights.enumerated() {
                guard let id = light["id"] as? String, let address = light["address"] as? String,
                      let given = light["pilot"] as? [String: Any] else { continue }
                // Only light settings, nothing else.
                let pilot = given.filter { HubLink.allowedKeys.contains($0.key) && ($0.value is Bool || $0.value is NSNumber) }
                guard supersedeOnly || !pilot.isEmpty else { continue }
                // Order is judged per phone (each phone's own clock), so phones' clocks never need to agree;
                // between phones, the newest to arrive wins.
                let order = "\(from)|\(id)"
                lock.lock()
                // Only lights this Mac knows, and never an older change after a newer one.
                let allowed = known[address] == id && stamp > (lastStamp[order] ?? 0)
                if allowed { lastStamp[order] = stamp; if !supersedeOnly { relayed += 1 } }
                // Its place in line is taken now, in order, so a newer change always stops an older one's resends.
                let ticket = allowed ? Sequencer.next(for: id) : 0
                lock.unlock()
                guard allowed, !supersedeOnly else { continue }
                Task.detached(priority: .userInitiated) {
                    if position > 0 { try? await Task.sleep(for: .milliseconds(2 * min(position, 12))) }
                    _ = await LightLink.setPilot(pilot, id: id, address: address, schedule: HubLink.relaySchedule, ticket: ticket)
                }
            }
        default:
            break
        }
    }
}
