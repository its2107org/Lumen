import Darwin
import Foundation

/// Talks to WiZ lights directly over the home Wi-Fi. WiZ lights listen for short messages on port 38899
/// and answer straight away, so nothing goes through the internet or WiZ's servers.
///
/// Lumen finds lights by asking every address on the home network in turn (rather than one broadcast
/// shout, which iOS only allows for apps with special approval).
enum WizLink {
    static let port: UInt16 = 38899
    /// Changes you make go on a fast lane; status checks and searches on a slower one, so a search
    /// can never hold up a tap.
    private static let commandQueue = DispatchQueue(label: "lumen.wiz.command", qos: .userInteractive, attributes: .concurrent)
    private static let backgroundQueue = DispatchQueue(label: "lumen.wiz.background", qos: .utility, attributes: .concurrent)

    /// Set in demo mode and screenshots: nothing is sent.
    nonisolated(unsafe) static var offline = false

    // MARK: Requests

    /// How long to wait after each send before sending again. WiZ lights normally answer in well under
    /// a tenth of a second, so a lost message is resent almost at once rather than after a long pause.
    /// Resends get further apart: most lights answer the first message, but a light dozing on Wi-Fi
    /// can take most of a second to wake, so Lumen keeps trying for about two and a half seconds.
    static let commandSchedule: [TimeInterval] = [0.08, 0.12, 0.2, 0.3, 0.4, 0.6, 0.8]
    static let readSchedule: [TimeInterval] = [0.25, 0.35, 0.5]

    /// What happened to a message.
    enum Outcome {
        /// The light answered (possibly with an error, e.g. a setting it doesn't support).
        case answered([String: Any])
        /// A newer change for the same light was sent first, so this one stopped trying.
        case superseded
        /// No answer at all: the light is off at the wall or has a new address.
        case silent

        var reply: [String: Any]? { if case .answered(let reply) = self { reply } else { nil } }
        var heard: Bool { if case .silent = self { false } else { true } }
    }

    /// Sends one message and waits for the light's answer, resending quickly because Wi-Fi drops the odd message.
    static func send(_ method: String, params: [String: Any] = [:], to address: String,
                     schedule: [TimeInterval] = commandSchedule) async -> Outcome {
        if offline { return .silent }
        guard let payload = message(method, params) else { return .silent }
        // Only changes take a ticket: a newer change to the same light makes older ones stop resending,
        // so a late retry can never undo what you just did.
        let ticket = method == "setPilot" ? Sequencer.next(for: address) : nil
        let lane = method == "setPilot" ? commandQueue : backgroundQueue
        return await withCheckedContinuation { continuation in
            lane.async {
                continuation.resume(returning: exchange(payload, method: method, address: address, schedule: schedule, ticket: ticket))
            }
        }
    }

    static func request(_ method: String, params: [String: Any] = [:], to address: String,
                        schedule: [TimeInterval] = readSchedule) async -> [String: Any]? {
        await send(method, params: params, to: address, schedule: schedule).reply
    }

    /// Sends a message without waiting for an answer (used while a slider is being dragged).
    static func fire(_ method: String, params: [String: Any], to address: String) {
        if offline { return }
        guard let payload = message(method, params) else { return }
        _ = Sequencer.next(for: address)
        commandQueue.async { Courier.shared.send(payload, to: address) }
    }

    static func getPilot(_ address: String) async -> [String: Any]? {
        await request("getPilot", to: address)?["result"] as? [String: Any]
    }

    /// Changes a light. Returns whether the light heard it (an answer of any kind counts).
    @discardableResult
    static func setPilot(_ params: [String: Any], on address: String) async -> Bool {
        await send("setPilot", params: params, to: address).heard
    }

    // MARK: Finding lights

    struct Found: Hashable {
        let address: String
        let mac: String
        let pilot: [String: AnyHashable]
    }

    /// Asks every address on the home network whether it's a WiZ light. Takes a second or two.
    static func discover(extraAddresses: [String] = [], rounds: Int = 2) async -> [Found] {
        var all: [Found] = []
        for await light in search(extraAddresses: extraAddresses, rounds: rounds, minimumDuration: 0) { all.append(light) }
        return all
    }

    /// Searches the home Wi-Fi and reports each light the moment it answers. WiZ lights save power by
    /// dozing on Wi-Fi, so some answer only to the second or third call: it keeps asking the addresses
    /// that haven't answered, round after round, for at least `minimumDuration` seconds.
    static func search(extraAddresses: [String] = [], rounds: Int = 6, minimumDuration: TimeInterval = 6) -> AsyncStream<Found> {
        AsyncStream { continuation in
            if offline { continuation.finish(); return }
            var targets = LocalNetwork.neighbourAddresses()
            for extra in extraAddresses where !targets.contains(extra) && LocalNetwork.parse(extra) != nil { targets.append(extra) }
            guard !targets.isEmpty, let payload = message("getPilot", [:]) else {
                lastSearchReport = "This phone isn't on Wi-Fi."
                continuation.finish()
                return
            }
            let cancelled = Flag()
            continuation.onTermination = { _ in cancelled.set() }
            backgroundQueue.async {
                sweep(payload, targets: targets, rounds: rounds, minimumDuration: minimumDuration, cancelled: cancelled) {
                    continuation.yield($0)
                }
                continuation.finish()
            }
        }
    }

    final class Flag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        func set() { lock.lock(); value = true; lock.unlock() }
        var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    }

    /// Details that don't change: the model name (which says whether it does colour) and its white range.
    struct Details {
        var model: String
        var minKelvin: Int
        var maxKelvin: Int
    }

    static func details(_ address: String) async -> Details? {
        guard let system = await request("getSystemConfig", to: address)?["result"] as? [String: Any] else { return nil }
        let model = system["moduleName"] as? String ?? ""
        var range: [Int] = []
        if let modelConfig = await request("getModelConfig", to: address)?["result"] as? [String: Any] {
            range = numbers(modelConfig["cctRange"])
        }
        if range.isEmpty, let user = await request("getUserConfig", to: address)?["result"] as? [String: Any] {
            range = numbers(user["extRange"])
            if range.isEmpty { range = numbers(user["whiteRange"]) }
        }
        let kind = LightKind(moduleName: model)
        let fallback = kind == .colour ? (2200, 6500) : (2700, 6500)
        let low = range.filter { $0 >= 1000 }.min() ?? fallback.0
        let high = range.filter { $0 <= 10000 }.max() ?? fallback.1
        return Details(model: model, minKelvin: low, maxKelvin: max(high, low + 100))
    }

    private static func numbers(_ value: Any?) -> [Int] {
        (value as? [Any])?.compactMap { ($0 as? Int) ?? ($0 as? Double).map { Int($0) } } ?? []
    }

    // MARK: Low level

    private static func message(_ method: String, _ params: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: ["method": method, "params": params], options: [.sortedKeys])
    }

    private static func exchange(_ payload: Data, method: String, address: String,
                                 schedule: [TimeInterval], ticket: Int?) -> Outcome {
        guard let socket = UDPSocket() else { return .silent }
        for wait in schedule {
            if let ticket, !Sequencer.isCurrent(ticket, for: address) { return .superseded }
            // A send can fail for a moment (e.g. while Wi-Fi wakes up); wait briefly and try the next round.
            if !socket.send(payload, to: address, port: port) { Thread.sleep(forTimeInterval: min(wait, 0.03)); continue }
            let deadline = Date().addingTimeInterval(wait)
            while Date() < deadline {
                guard let (data, from) = socket.receive(timeout: deadline.timeIntervalSinceNow) else { break }
                // Only trust an answer from the light we asked, to the question we asked.
                guard from == address, let object = decode(data) else { continue }
                if let replyMethod = object["method"] as? String, replyMethod != method { continue }
                if object["error"] != nil || object["result"] != nil { return .answered(object) }
            }
        }
        return .silent
    }

    /// Reads a light's answer, ignoring anything oversized or malformed.
    static func decode(_ data: Data) -> [String: Any]? {
        guard data.count <= 2048 else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    /// WiZ lights identify themselves with a hardware address (12 hex characters, sometimes with separators).
    static func isHardwareAddress(_ mac: String) -> Bool {
        let digits = mac.filter { $0 != ":" && $0 != "-" }
        return digits.count == 12 && digits.allSatisfy(\.isHexDigit)
    }

    /// What the last search did, in one line, shown when nothing turns up.
    nonisolated(unsafe) static var lastSearchReport = ""

    private static func sweep(_ payload: Data, targets: [String], rounds: Int, minimumDuration: TimeInterval,
                              cancelled: Flag, found report: (Found) -> Void) {
        guard let socket = UDPSocket() else { lastSearchReport = "Couldn't open a network connection."; return }
        let started = Date()
        var found: [String: Found] = [:]
        var sent = 0, failedSends = 0, answers = 0, lastError: Int32 = 0, roundsDone = 0

        func collect(until deadline: Date) {
            while Date() < deadline {
                guard let (data, from) = socket.receive(timeout: max(0.005, deadline.timeIntervalSinceNow)) else { return }
                answers += 1
                guard found[from] == nil, let object = decode(data),
                      let result = object["result"] as? [String: Any],
                      let mac = result["mac"] as? String, !mac.isEmpty else { continue }
                var pilot: [String: AnyHashable] = [:]
                for (key, value) in result { if let value = value as? AnyHashable { pilot[key] = value } }
                let light = Found(address: from, mac: mac.lowercased(), pilot: pilot)
                found[from] = light
                report(light)
            }
        }

        var round = 0
        while !cancelled.isSet {
            round += 1
            // Gently: a few messages, then a short listen, so the Wi-Fi never gets swamped.
            for (index, target) in targets.enumerated() where found[target] == nil {
                if cancelled.isSet { break }
                if socket.send(payload, to: target, port: port) { sent += 1 } else { failedSends += 1; lastError = errno }
                if index % 8 == 7 { collect(until: Date().addingTimeInterval(0.012)) }
            }
            collect(until: Date().addingTimeInterval(round == 1 ? 0.8 : 0.6))
            roundsDone = round
            let longEnough = Date().timeIntervalSince(started) >= minimumDuration
            if round >= max(1, rounds) && longEnough { break }
            if found.count == targets.count { break }
        }
        let wifi = LocalNetwork.wifiInterface()
        lastSearchReport = "Network \(wifi?.name ?? "none") \(wifi.map { LocalNetwork.format($0.address) } ?? "-")/\(wifi.map { LocalNetwork.format($0.mask) } ?? "-") · asked \(targets.count) × \(roundsDone) · sent \(sent) · failed \(failedSends)\(failedSends > 0 ? " (error \(lastError))" : "") · replies \(answers) · lights \(found.count)"
    }
}

/// Hands out numbered tickets per light so an older change stops resending once a newer one is sent.
enum Sequencer {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var latest: [String: Int] = [:]
    nonisolated(unsafe) private static var counter = 0

    static func next(for address: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        counter += 1
        latest[address] = counter
        return counter
    }

    static func isCurrent(_ ticket: Int, for address: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return latest[address] == ticket
    }
}

/// One socket kept open for quick one-way messages (slider drags), so nothing is set up per message.
final class Courier: @unchecked Sendable {
    static let shared = Courier()
    private let lock = NSLock()
    private var socket: UDPSocket?

    func send(_ payload: Data, to address: String) {
        lock.lock(); defer { lock.unlock() }
        if socket == nil { socket = UDPSocket() }
        if socket?.send(payload, to: address, port: WizLink.port) != true {
            // The network changed under us (e.g. Wi-Fi reconnected): start afresh once.
            socket = UDPSocket()
            socket?.send(payload, to: address, port: WizLink.port)
        }
        // Throw away any answers so they don't pile up.
        socket?.drain()
    }
}

/// A plain network socket for short messages.
final class UDPSocket {
    private let descriptor: Int32

    init?() {
        descriptor = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard descriptor >= 0 else { return nil }
        var yes: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
    }

    deinit { close(descriptor) }

    @discardableResult
    func send(_ data: Data, to address: String, port: UInt16) -> Bool {
        var target = sockaddr_in()
        target.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        target.sin_family = sa_family_t(AF_INET)
        target.sin_port = port.bigEndian
        guard inet_pton(AF_INET, address, &target.sin_addr) == 1 else { return false }
        let sent = data.withUnsafeBytes { buffer in
            withUnsafePointer(to: &target) { pointer in
                pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(descriptor, buffer.baseAddress, buffer.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        return sent == data.count
    }

    /// Discards any messages waiting to be read.
    func drain() {
        var buffer = [UInt8](repeating: 0, count: 2048)
        while recv(descriptor, &buffer, buffer.count, MSG_DONTWAIT) > 0 {}
    }

    /// Waits up to `timeout` seconds for one message. Returns the message and who sent it.
    func receive(timeout: TimeInterval) -> (Data, String)? {
        let micro = max(1000, Int(timeout * 1_000_000))
        var wait = timeval(tv_sec: micro / 1_000_000, tv_usec: Int32(micro % 1_000_000))
        setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))

        let capacity = 4096
        var buffer = [UInt8](repeating: 0, count: capacity)
        var source = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let count = withUnsafeMutablePointer(to: &source) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                recvfrom(descriptor, &buffer, capacity, 0, $0, &length)
            }
        }
        guard count > 0 else { return nil }
        var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &source.sin_addr, &text, socklen_t(INET_ADDRSTRLEN))
        return (Data(buffer[0..<count]), String(cString: text))
    }
}

/// Works out which addresses are on the same home network as this phone.
enum LocalNetwork {
    struct Interface {
        let address: UInt32
        let mask: UInt32
        let name: String
    }

    static func wifiInterface() -> Interface? {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return nil }
        defer { freeifaddrs(list) }
        var candidates: [Interface] = []
        var pointer: UnsafeMutablePointer<ifaddrs>? = first
        while let current = pointer {
            defer { pointer = current.pointee.ifa_next }
            let flags = Int32(bitPattern: current.pointee.ifa_flags)
            guard let addr = current.pointee.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET),
                  let maskPointer = current.pointee.ifa_netmask,
                  flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0 else { continue }
            let name = String(cString: current.pointee.ifa_name)
            let address = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let mask = maskPointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            // Skip self-assigned addresses (169.254.x.x).
            if address >> 16 == 0xA9FE { continue }
            candidates.append(Interface(address: address, mask: mask, name: name))
        }
        // Wi-Fi is "en0" on the phone, whatever kind of addresses the router hands out (some building
        // networks don't use the usual 192.168 kind). Elsewhere (the simulator on a Mac) take the first
        // private network. Never mobile data.
        return candidates.first { $0.name == "en0" } ?? candidates.first { isPrivate($0.address) } ?? candidates.first
    }

    private static func isPrivate(_ address: UInt32) -> Bool {
        address >> 24 == 10 || address >> 20 == 0xAC1 || address >> 16 == 0xC0A8
    }

    /// Every other address on this network, nearest first. Very large networks are trimmed to the
    /// 1,024 addresses around this phone, which covers any normal home.
    static func neighbourAddresses() -> [String] {
        guard let interface = wifiInterface() else { return [] }
        var mask = interface.mask
        if mask == 0 || ~mask > 1023 { mask = 0xFFFF_FC00 }
        let network = interface.address & mask
        let broadcast = network | ~mask
        guard broadcast > network + 1 else { return [] }
        let hosts = (network + 1)..<broadcast
        let sorted = hosts.sorted { abs(Int64($0) - Int64(interface.address)) < abs(Int64($1) - Int64(interface.address)) }
        return sorted.map(format)
    }

    static func ownAddress() -> String? { wifiInterface().map { format($0.address) } }

    /// Waits (up to a limit) for the phone to be on Wi-Fi, e.g. a shortcut that runs as you walk in
    /// the door, a few seconds before the phone has rejoined the home network.
    static func waitForWiFi(upTo seconds: Double) async {
        let deadline = Date().addingTimeInterval(seconds)
        while wifiInterface() == nil, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(500))
        }
    }

    /// Lumen only ever talks to devices on the same Wi-Fi network as the phone (or a private home
    /// address typed in by hand), never to the wider internet. The build checks also use this machine's own address.
    static func isAllowedTarget(_ address: String) -> Bool {
        guard let value = parse(address) else { return false }
        if value >> 24 == 127 || isPrivate(value) { return true }
        guard let wifi = cachedWiFi() else { return false }
        var mask = wifi.mask
        if mask == 0 || ~mask > 0xFFFF { mask = 0xFFFF_0000 }
        return value & mask == wifi.address & mask
    }

    private static let cacheLock = NSLock()
    nonisolated(unsafe) private static var cache: (Interface?, Date) = (nil, .distantPast)

    /// The Wi-Fi details, looked up at most once a second (it's checked before every message).
    static func cachedWiFi() -> Interface? {
        cacheLock.lock(); defer { cacheLock.unlock() }
        if Date().timeIntervalSince(cache.1) < 1 { return cache.0 }
        cache = (wifiInterface(), Date())
        return cache.0
    }

    /// Reads "192.168.1.40" into a number, or nil if it isn't a valid address.
    static func parse(_ address: String) -> UInt32? {
        let parts = address.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 4 else { return nil }
        var value: UInt32 = 0
        for part in parts {
            guard !part.isEmpty, part.count <= 3, part.allSatisfy(\.isNumber), let number = UInt32(part), number <= 255 else { return nil }
            value = value << 8 | number
        }
        return value
    }

    static func format(_ value: UInt32) -> String {
        "\(value >> 24 & 0xFF).\(value >> 16 & 0xFF).\(value >> 8 & 0xFF).\(value & 0xFF)"
    }
}
