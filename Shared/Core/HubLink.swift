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
    /// Where the hub listens (changed only by the self-test).
    nonisolated(unsafe) static var port: UInt16 = WizLink.port
    /// How the hub resends to a light: short, so it can never undo a newer change for long.
    static let relaySchedule: [TimeInterval] = [0.06, 0.1, 0.15, 0.2, 0.3, 0.4]
    /// A relayed change older than this is ignored (it's out of date).
    static let freshFor: TimeInterval = 3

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

    static func remember(_ address: String?) {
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

    /// Hands a change to the hub. Sent twice, a few milliseconds apart, in case one is lost.
    static func relay(_ items: [Item]) {
        #if targetEnvironment(macCatalyst)
        return  // the Mac is the hub
        #else
        guard !WizLink.offline, !items.isEmpty, let hub = address, hub != LocalNetwork.ownAddress() else { return }
        let lights = items.map { ["id": $0.id, "address": $0.address, "pilot": $0.params] as [String: Any] }
        guard let payload = WizLink.message(relayMethod, ["stamp": Date().timeIntervalSince1970, "lights": lights]) else { return }
        lock.lock(); defer { lock.unlock() }
        if socket == nil { socket = UDPSocket() }
        if socket?.send(payload, to: hub, port: port) != true {
            socket = UDPSocket()
            socket?.send(payload, to: hub, port: port)
        }
        Thread.sleep(forTimeInterval: 0.003)
        socket?.send(payload, to: hub, port: port)
        socket?.drain()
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
        // Only from this home network.
        guard from.hasPrefix("127.") || LocalNetwork.isAllowedTarget(from),
              let object = WizLink.decode(data), let method = object["method"] as? String else { return }
        switch method {
        case "getPilot", HubLink.marker:
            if let reply = try? JSONSerialization.data(withJSONObject: ["method": method, "result": [HubLink.marker: 1]]) {
                socket.send(reply, to: from, port: port)
            }
        case HubLink.relayMethod:
            guard let params = object["params"] as? [String: Any],
                  let stamp = params["stamp"] as? Double,
                  abs(Date().timeIntervalSince1970 - stamp) < HubLink.freshFor,
                  let lights = params["lights"] as? [[String: Any]] else { return }
            for light in lights {
                guard let id = light["id"] as? String, let address = light["address"] as? String,
                      let pilot = light["pilot"] as? [String: Any] else { continue }
                lock.lock()
                // Only lights this Mac knows, and never an older change after a newer one.
                let allowed = known[address] == id && stamp > (lastStamp[id] ?? 0)
                if allowed { lastStamp[id] = stamp; relayed += 1 }
                lock.unlock()
                guard allowed else { continue }
                Task.detached(priority: .userInitiated) {
                    _ = await LightLink.setPilot(pilot, id: id, address: address, schedule: HubLink.relaySchedule)
                }
            }
        default:
            break
        }
    }
}
