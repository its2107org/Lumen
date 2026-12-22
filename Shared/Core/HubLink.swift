import CryptoKit
import Foundation

/// The Mac mini as a light hub. Every change goes to the lights directly and, at the same moment,
/// to the hub, which sends it on and resends briefly to any light that missed it. Each light acts on
/// whichever copy arrives first; the other says the same thing, so it changes nothing. When the Mac is
/// off, nothing waits on it.
///
/// The hub listens on the WiZ port, so the phone's normal search for lights finds it too. The phone
/// and the Mac share a secret through iCloud Keychain (the Mac makes it; nothing to set up): the hub
/// proves who it is with it when found, and every message to the hub is signed with it. Without the
/// secret, the phone doesn't use a hub and the hub ignores what it's sent.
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
    /// How the hub resends to a light: about half a second, so it can never undo a newer change for long.
    static let relaySchedule: [TimeInterval] = [0.06, 0.1, 0.15, 0.25]
    /// A relayed change older than this is ignored (it's out of date). Phones and Macs set their clocks
    /// from the internet, so they agree to well under a second.
    static let freshFor: TimeInterval = 4

    // MARK: The shared secret

    /// Set by the self-test (the simulator has no keychain).
    nonisolated(unsafe) static var testKey: SymmetricKey?
    nonisolated(unsafe) private static var cachedKey: SymmetricKey?

    nonisolated(unsafe) private static var keyCheckedAt = Date.distantPast
    nonisolated(unsafe) private static var lastReloadAt = Date.distantPast

    static var key: SymmetricKey? {
        if let testKey { return testKey }
        lock.lock(); defer { lock.unlock() }
        if let cachedKey { return cachedKey }
        // Looked up at most every 30 seconds while missing (it may still be on its way through iCloud).
        guard Date().timeIntervalSince(keyCheckedAt) > 30 else { return nil }
        keyCheckedAt = Date()
        guard let data = SharedVault.readSynced(service: "lumen.hub", account: "secret"), data.count == 32 else { return nil }
        cachedKey = SymmetricKey(data: data)
        return cachedKey
    }

    /// Reads the secret afresh (after a proof or signature didn't check: it may have been replaced).
    static func reloadKey() {
        lock.lock()
        // At most every 30 seconds (a burst of bad messages can't make it read the keychain constantly).
        let due = Date().timeIntervalSince(lastReloadAt) > 30
        if due { lastReloadAt = Date(); cachedKey = nil; keyCheckedAt = .distantPast }
        lock.unlock()
    }

    /// Whether this device has the hub's secret (shown in the light check).
    static var hasKey: Bool { key != nil }

    /// On the Mac: makes the secret the first time (iCloud Keychain then brings it to the phone). Never
    /// replaces one that's already there: if one turns up meanwhile, that one is used.
    static func ensureKey() {
        guard key == nil else { return }
        let fresh = SymmetricKey(size: .bits256)
        switch SharedVault.addSynced(fresh.withUnsafeBytes { Data($0) }, service: "lumen.hub", account: "secret") {
        case .added: lock.lock(); cachedKey = fresh; lock.unlock()
        case .alreadyThere: lock.lock(); keyCheckedAt = .distantPast; lock.unlock(); _ = key
        case .failed: break
        }
    }

    static func sign(_ text: String, with key: SymmetricKey) -> String {
        HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: key).map { String(format: "%02x", $0) }.joined()
    }

    static func isSigned(_ text: String, _ signature: String, with key: SymmetricKey) -> Bool {
        // Exactly 64 lower-case hex characters, so one signature has only one spelling.
        guard signature.utf8.count == 64, signature.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return false }
        var bytes = [UInt8]()
        var index = signature.startIndex
        while index < signature.endIndex {
            let next = signature.index(index, offsetBy: 2)
            guard let byte = UInt8(signature[index..<next], radix: 16) else { return false }
            bytes.append(byte)
            index = next
        }
        return HMAC<SHA256>.isValidAuthenticationCode(bytes, authenticating: Data(text.utf8), using: key)
    }

    /// This device's own id, signed into every message, so the hub keeps each sender's changes in order
    /// whatever network address a message seems to come from.
    static let senderID: String = {
        if let stored = UserDefaults.standard.string(forKey: "lumen.hubSender") { return stored }
        let fresh = UUID().uuidString
        UserDefaults.standard.set(fresh, forKey: "lumen.hubSender")
        return fresh
    }()

    /// The hub's answer to a search proves it has the secret, for its own address.
    static func proof(for address: String, with key: SymmetricKey) -> String { sign("hub\n" + address, with: key) }

    /// Whether a search answer came from our hub (not just anything claiming to be one).
    static func isGenuine(_ result: [String: Any], from address: String) -> Bool {
        guard let key, let proof = result["proof"] as? String else { return false }
        if isSigned("hub\n" + address, proof, with: key) { return true }
        // The secret may have been replaced: read it again and check once more.
        reloadKey()
        guard let fresh = self.key else { return false }
        return isSigned("hub\n" + address, proof, with: fresh)
    }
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
        switch SharedVault.readChecked(service: "lumen.hub", account: "address") {
        case .found(let data):
            let stored = String(data: data, encoding: .utf8)
            cached = .some(stored)
            return stored
        case .missing:
            cached = .some(nil)
            return nil
        case .unavailable:
            // A passing keychain fault: asked again next time, never remembered as "no hub".
            return nil
        }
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
        // The hub will change these lights too: what was last recorded about them no longer holds.
        for item in items { WizLink.Recent.forget(item.address) }
        send(relayMethod, items)
    }

    /// Stops the hub's resends of older changes to these lights, without sending anything to them.
    static func supersede(_ items: [Item]) {
        send(supersedeMethod, items)
    }

    private static func transmit(_ payloads: [Data], to hub: String) {
        lock.lock(); defer { lock.unlock() }
        if socket == nil { socket = UDPSocket() }
        for payload in payloads where socket?.send(payload, to: hub, port: port) != true {
            socket = UDPSocket()
            socket?.send(payload, to: hub, port: port)
        }
        socket?.drain()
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
            guard let key, let hub = address, hub != LocalNetwork.ownAddress(),
                  hub.hasPrefix("127.") || LocalNetwork.isOnWiFiSubnet(hub), isFresh else { return }
            let payloads = stride(from: 0, to: items.count, by: lightsPerMessage).compactMap { start -> Data? in
                let lights = items[start..<min(start + lightsPerMessage, items.count)].map {
                    ["id": $0.id, "address": $0.address, "pilot": $0.params] as [String: Any]
                }
                // The signed part travels as text, so the hub checks exactly the bytes that were signed.
                guard let bodyData = try? JSONSerialization.data(withJSONObject: ["stamp": stamp, "first": start, "sender": senderID, "lights": lights], options: [.sortedKeys]),
                      let body = String(data: bodyData, encoding: .utf8) else { return nil }
                return try? JSONSerialization.data(withJSONObject: ["method": method, "body": body, "sig": sign(method + "\n" + body, with: key)])
            }
            transmit(payloads, to: hub)
            // The second copy a little later, so a moment's interference can't take both (nothing waits for it).
            queue.asyncAfter(deadline: .now() + 0.03) { transmit(payloads, to: hub) }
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
    /// When this Mac itself last changed each light (a phone's older change mustn't undo it).
    private var localAt: [String: Double] = [:]
    /// Signatures already acted on, until they'd be too old anyway: a copied message can't be played again.
    private var seen: [String: Double] = [:]
    private var listening: UInt16?
    private(set) var relayed = 0

    func update(lights: [(id: String, address: String)]) {
        lock.lock(); defer { lock.unlock() }
        // An address claimed by two lights is used for neither until it's clear which is there.
        var counts: [String: Int] = [:]
        for light in lights { counts[light.address, default: 0] += 1 }
        known = Dictionary(lights.filter { counts[$0.address] == 1 }.map { ($0.address, $0.id) }, uniquingKeysWith: { a, _ in a })
    }

    /// Lumen on this Mac changed these lights itself.
    func changedHere(_ ids: [String]) {
        let now = Date().timeIntervalSince1970
        lock.lock(); for id in ids { localAt[id] = now }; lock.unlock()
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
                guard let (data, from, fromPort) = socket.receiveWithPort(timeout: 1) else {
                    if socket.broken {
                        // Free the port so the next start() opens a fresh socket.
                        self.lock.lock(); self.listening = nil; self.lock.unlock()
                        return
                    }
                    continue
                }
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
            // Only a hub with the secret answers, with proof for its own address.
            guard let key = HubLink.key, let own = from.hasPrefix("127.") ? from : LocalNetwork.ownAddress(),
                  let reply = try? JSONSerialization.data(withJSONObject: ["method": method,
                                                                           "result": [HubLink.marker: 1, "proof": HubLink.proof(for: own, with: key)]])
            else { return }
            socket.send(reply, to: from, port: port)
        case HubLink.relayMethod, HubLink.supersedeMethod:
            // With a WiZ key set up on this Mac, it would sign whatever it passed on, so it doesn't pass anything on.
            guard !WizKey.isSet, let key = HubLink.key else { return }
            let supersedeOnly = method == HubLink.supersedeMethod
            // Signed with the shared secret, or ignored.
            guard let body = object["body"] as? String, let signature = object["sig"] as? String else { return }
            guard HubLink.isSigned(method + "\n" + body, signature, with: key) else { HubLink.reloadKey(); return }
            guard let params = WizLink.decode(Data(body.utf8)),
                  let stamp = params["stamp"] as? Double, let sender = params["sender"] as? String,
                  abs(Date().timeIntervalSince1970 - stamp) < HubLink.freshFor,
                  let lights = params["lights"] as? [[String: Any]] else { return }
            // The phone sends each message twice: the second copy is expected and simply ignored, and so is
            // anything played back later.
            let now = Date().timeIntervalSince1970
            lock.lock()
            // Old entries go, and the list never grows past a few thousand (a home sends a handful a second).
            if seen.count > 2000 { seen = seen.filter { now - $0.value < HubLink.freshFor * 2 } }
            if seen.count > 4000 { seen.removeAll() }
            let repeated = seen[signature].map { now - $0 < HubLink.freshFor * 2 } ?? false
            seen[signature] = now
            lock.unlock()
            if repeated { return }
            let first = (params["first"] as? Int) ?? 0
            for (index, light) in lights.enumerated() {
                let position = first + index
                guard let id = light["id"] as? String, let address = light["address"] as? String,
                      let given = light["pilot"] as? [String: Any] else { continue }
                // Only light settings, nothing else.
                let pilot = given.filter { HubLink.allowedKeys.contains($0.key) && ($0.value is Bool || $0.value is NSNumber) }
                guard supersedeOnly || !pilot.isEmpty else { continue }
                // Order is judged per phone (by its signed id and its own clock), so phones' clocks never need to
                // agree; between phones, the newest to arrive wins.
                let order = "\(sender)|\(id)"
                lock.lock()
                // Only lights this Mac knows, and never an older change after a newer one.
                let allowed = known[address] == id && stamp > (lastStamp[order] ?? 0) && stamp > (localAt[id] ?? 0)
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
