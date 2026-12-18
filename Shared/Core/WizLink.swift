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

    /// Set in demo mode and screenshots: nothing is sent.
    nonisolated(unsafe) static var offline = false

    // MARK: Requests

    /// Changes from the app: patient, like Home Assistant. A light dozing on Wi-Fi can take a second
    /// or more to wake, so Lumen keeps resending, quickly at first and then further apart, for about
    /// eleven seconds before saying it didn't answer.
    static let patientSchedule: [TimeInterval] = [0.06, 0.08, 0.1, 0.12, 0.15, 0.2, 0.25, 0.3, 0.4, 0.5, 0.75, 1.0, 1.5, 2.0, 2.5]
    /// Changes made in the app: resent every 0.3 seconds once past the first quick tries, for about twelve
    /// seconds. A light losing most of what it's sent (seen on a real bulb: 12 to 23 sends before one landed)
    /// gets there in a couple of seconds this way, where the widening gaps above would take twice as long.
    static let steadySchedule: [TimeInterval] = [0.06, 0.08, 0.1, 0.12, 0.15, 0.2, 0.25] + Array(repeating: 0.3, count: 37)
    /// Changes from widgets, Control Centre and Siri: many quick resends for about three and a half seconds, then an honest answer.
    static let quickSchedule: [TimeInterval] = [0.06, 0.08, 0.1, 0.12, 0.15, 0.2, 0.25, 0.3, 0.4, 0.5, 0.6, 0.7]
    /// For a light already known not to be answering, so it can't hold the others up.
    static let briefSchedule: [TimeInterval] = [0.1, 0.2, 0.4, 0.8]
    static let readSchedule: [TimeInterval] = [0.25, 0.35, 0.5, 0.9]
    /// Kept for older callers.
    static var commandSchedule: [TimeInterval] { quickSchedule }

    /// What happened to a message. Only `succeeded` means the light did it.
    enum Outcome {
        /// The light answered and accepted it.
        case succeeded([String: Any])
        /// The light answered "no", with WiZ's error code (e.g. -32602 when a change isn't signed,
        /// -32605 when the signature or its time is wrong).
        case rejected(code: Int, message: String)
        /// A newer change for the same light was sent, so this one stopped.
        case superseded
        /// No answer at all.
        case timedOut

        var reply: [String: Any]? { if case .succeeded(let reply) = self { reply } else { nil } }
        var succeeded: Bool { if case .succeeded = self { true } else { false } }
        var answered: Bool {
            switch self {
            case .succeeded, .rejected: true
            case .superseded, .timedOut: false
            }
        }
    }

    /// Sends one message and waits for the light's answer, resending because Wi-Fi drops the odd message.
    /// - `key`: whose turn this is (the light's hardware address); a newer change to the same light makes
    ///   this one stop resending. Defaults to the network address.
    /// - `ticket`: the change's place in line, if the caller already took one.
    /// - `signed`: force signing on or off (the light check compares both); by default changes are
    ///   signed whenever a WiZ key is set up.
    static func send(_ method: String, params: [String: Any] = [:], to address: String,
                     schedule: [TimeInterval] = quickSchedule, key: String? = nil, ticket: Int? = nil,
                     signed: Bool? = nil, allowLonger: Bool = false, stopIf: (@Sendable () -> Bool)? = nil) async -> Outcome {
        if offline { return .timedOut }
        let isChange = method == "setPilot"
        let signingKey = (signed ?? isChange) ? WizKey.current : nil
        if signed == true && signingKey == nil { return .rejected(code: 0, message: "No WiZ key set up") }
        let payload = signingKey.flatMap { WizKey.signedMessage(method: method, params: params, key: $0) } ?? message(method, params)
        guard let payload else { return .timedOut }
        let lineKey = key ?? address
        let ticket = isChange ? (ticket ?? Sequencer.next(for: lineKey)) : nil
        if isChange { SentLog.note(address, params) }
        // Each send moves the light's counter: an answer to an older one mustn't overwrite what a newer one did.
        let before = isChange ? Recent.take(address) : nil
        var generation = Recent.generation(address)
        if isChange { Recent.begin(address) }
        let outcome: Outcome = await withCheckedContinuation { continuation in
            // Its own thread: each exchange waits on the network for up to seconds, and a shared pool of
            // threads can run out when many are waiting at once (a search, status checks, a light check),
            // leaving a tap queued behind them for tens of seconds.
            Blocking.run(qos: isChange ? .userInteractive : .utility) {
                continuation.resume(returning: exchange(payload, method: method, address: address, schedule: schedule, ticket: ticket.map { (lineKey, $0) }, allowLonger: allowLonger, stopIf: stopIf))
            }
        }
        if isChange { generation = Recent.end(address) }
        if case .succeeded(let reply) = outcome {
            if method == "getPilot", let result = reply["result"] as? [String: Any], let on = result["state"] as? Bool {
                Recent.note(address, on: on, dimming: result["dimming"] as? Int, mac: result["mac"] as? String, ifStill: generation, reading: true)
            } else if isChange {
                // What a change the light took leaves it as (only when that's certain).
                let level = params["dimming"] as? Int
                switch params["state"] as? Bool {
                case false?: Recent.note(address, on: false, dimming: nil, mac: before?.mac, ifStill: generation)
                case true? where level != nil: Recent.note(address, on: true, dimming: level, mac: before?.mac, ifStill: generation)
                case nil where level != nil && before?.on == true: Recent.note(address, on: true, dimming: level, mac: before?.mac, ifStill: generation)
                default: break
                }
            }
        }
        return outcome
    }

    /// The last thing each light was certainly at (from its own answer, or a change it took), for a couple of
    /// seconds: a quick second widget tap needn't ask it again. Any change not confirmed clears it.
    enum Recent {
        struct Reading: Sendable { let on: Bool; let dimming: Int?; let mac: String?; let at: Date }
        private static let lock = NSLock()
        nonisolated(unsafe) private static var readings: [String: Reading] = [:]
        nonisolated(unsafe) private static var counters: [String: Int] = [:]
        nonisolated(unsafe) private static var inFlight: [String: Int] = [:]
        /// Kept only if nothing was sent to the light since `generation` was taken (an older answer arriving
        /// late would otherwise say "certain" about a look a newer change has replaced). A `reading` (the
        /// light's own answer to "how are you?") also needs no change to have been on its way at any point
        /// while it was asked: it could describe the look from before a resend landed.
        static func note(_ address: String, on: Bool, dimming: Int?, mac: String?, ifStill generation: Int, reading: Bool = false) {
            lock.lock(); defer { lock.unlock() }
            guard counters[address, default: 0] == generation else { return }
            if inFlight[address, default: 0] > 0 { return }
            readings[address] = Reading(on: on, dimming: dimming, mac: mac, at: Date())
        }
        /// A change is being sent (and resent) to the light; the counter moves at both ends, so a reading that
        /// overlapped any part of it is dropped.
        static func begin(_ address: String) {
            lock.lock(); inFlight[address, default: 0] += 1; lock.unlock()
        }
        /// Returns the counter after this change, for recording what the change itself left the light as.
        static func end(_ address: String) -> Int {
            lock.lock(); defer { lock.unlock() }
            inFlight[address, default: 0] = max(0, inFlight[address, default: 0] - 1)
            counters[address, default: 0] += 1
            return counters[address, default: 0]
        }
        static func generation(_ address: String) -> Int {
            lock.lock(); defer { lock.unlock() }
            return counters[address, default: 0]
        }
        /// Removes and returns it, and moves the counter (a change is on its way, so it no longer holds).
        static func take(_ address: String) -> Reading? {
            lock.lock(); defer { lock.unlock() }
            counters[address, default: 0] += 1
            return readings.removeValue(forKey: address)
        }
        static func forget(_ address: String) { _ = take(address) }
        static func reading(_ address: String, within seconds: TimeInterval = 2) -> Reading? {
            lock.lock(); defer { lock.unlock() }
            guard let reading = readings[address], Date().timeIntervalSince(reading.at) <= seconds else { return nil }
            return reading
        }
    }

    static func request(_ method: String, params: [String: Any] = [:], to address: String,
                        schedule: [TimeInterval] = readSchedule) async -> [String: Any]? {
        await send(method, params: params, to: address, schedule: schedule).reply
    }

    /// Sends a change without waiting for an answer (used while a slider is being dragged). It takes
    /// a place in line, so any older change still resending to that light stops.
    static func fire(_ params: [String: Any], to address: String, key: String) {
        if offline { return }
        SentLog.note(address, params)
        Recent.forget(address)
        let payload = WizKey.current.flatMap { WizKey.signedMessage(method: "setPilot", params: params, key: $0) } ?? message("setPilot", params)
        guard let payload else { return }
        _ = Sequencer.next(for: key)
        // Sent straight away, on the caller's thread (it takes microseconds), so a slider's messages can
        // never overtake the final value sent when the finger lifts. Sending from a background queue let the
        // last drag message land after the final one, leaving the light where the drag passed, not where it stopped.
        Courier.shared.send(payload, to: address)
    }

    static func getPilot(_ address: String) async -> [String: Any]? {
        await request("getPilot", to: address)?["result"] as? [String: Any]
    }

    /// Changes a light. Returns whether the light accepted it.
    @discardableResult
    static func setPilot(_ params: [String: Any], on address: String, key: String? = nil,
                         schedule: [TimeInterval] = quickSchedule) async -> Bool {
        await send("setPilot", params: params, to: address, schedule: schedule, key: key).succeeded
    }

    // MARK: Finding lights

    struct Found: Hashable {
        let address: String
        let mac: String
        let pilot: [String: AnyHashable]
        /// Newer firmware signs its own answers; such a light will want signed changes too.
        var signsReplies = false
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
            // Addresses where lights were seen before go first, then everything else nearest first.
            var targets = extraAddresses.filter { LocalNetwork.parse($0) != nil }
            var seen = Set(targets)
            for address in LocalNetwork.neighbourAddresses() where seen.insert(address).inserted { targets.append(address) }
            guard !targets.isEmpty, let payload = message("getPilot", [:]) else {
                lastSearchReport = "This phone isn't on Wi-Fi."
                continuation.finish()
                return
            }
            let cancelled = Flag()
            continuation.onTermination = { _ in cancelled.set() }
            Blocking.run(qos: .utility) {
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

    static func message(_ method: String, _ params: [String: Any]) -> Data? {
        try? JSONSerialization.data(withJSONObject: ["method": method, "params": params], options: [.sortedKeys, .withoutEscapingSlashes])
    }

    private static func exchange(_ payload: Data, method: String, address: String,
                                 schedule given: [TimeInterval], ticket: (String, Int)?, allowLonger: Bool = false,
                                 stopIf: (@Sendable () -> Bool)? = nil) -> Outcome {
        guard let socket = UDPSocket() else { return .timedOut }
        // A light that has been losing most of what it's sent gets more tries, for longer, when the app changes it.
        let schedule = LossyLights.schedule(given, for: address, allowLonger: allowLonger)
        let began = Date()
        for (round, wait) in schedule.enumerated() {
            if let ticket, !Sequencer.isCurrent(ticket.1, for: ticket.0) { return .superseded }
            if let stopIf, stopIf() { return .superseded }
            // A change goes out twice at once the first time: some bulbs lose a third of what they're sent,
            // and a lost first message is what makes one light switch a beat after the others.
            // A lossy light gets two more at once (each one is a fresh chance to land).
            let extra = round == 0 && method == "setPilot" ? (allowLonger && LossyLights.isLossy(address) ? 3 : 1) : 0
            for _ in 0..<extra {
                guard socket.send(payload, to: address, port: port) else { break }
                Thread.sleep(forTimeInterval: 0.004)
                // A newer change may have been made in those 4 ms: don't send this older one again over it.
                if let ticket, !Sequencer.isCurrent(ticket.1, for: ticket.0) { return .superseded }
                if let stopIf, stopIf() { return .superseded }
            }
            // A send can fail for a moment (e.g. while Wi-Fi wakes up); wait briefly and try the next round.
            if !socket.send(payload, to: address, port: port) {
                LinkHealth.sendFailed(errno, to: address)
                Thread.sleep(forTimeInterval: min(wait, 0.03))
                continue
            }
            let deadline = Date().addingTimeInterval(wait)
            while Date() < deadline {
                guard let (data, from) = socket.receive(timeout: deadline.timeIntervalSinceNow) else {
                    if socket.broken { return .timedOut }
                    break
                }
                // Only trust an answer from the light we asked, to the question we asked.
                guard from == address, let object = decode(data) else { continue }
                if let replyMethod = object["method"] as? String, replyMethod != method { continue }
                if let error = object["error"] as? [String: Any] {
                    LinkHealth.heard()
                    LossyLights.answered(address, after: Date().timeIntervalSince(began))
                    let code = (error["code"] as? Int) ?? (error["code"] as? Double).map { Int($0) } ?? 0
                    return .rejected(code: code, message: error["message"] as? String ?? "")
                }
                if let result = object["result"] as? [String: Any] {
                    LinkHealth.heard()
                    LossyLights.answered(address, after: Date().timeIntervalSince(began))
                    if result["success"] as? Bool == false { return .rejected(code: 0, message: "Not done") }
                    return .succeeded(object)
                }
            }
        }
        if let ticket, !Sequencer.isCurrent(ticket.1, for: ticket.0) { return .superseded }
        LossyLights.missed(address)
        return .timedOut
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

    private static let reportLock = NSLock()
    nonisolated(unsafe) private static var storedSearchReport = ""

    /// What the last search did, in one line, shown when nothing turns up.
    static var lastSearchReport: String {
        get { reportLock.lock(); defer { reportLock.unlock() }; return storedSearchReport }
        set { reportLock.lock(); storedSearchReport = newValue; reportLock.unlock() }
    }

    private static func sweep(_ payload: Data, targets: [String], rounds: Int, minimumDuration: TimeInterval,
                              cancelled: Flag, found report: (Found) -> Void) {
        guard let socket = UDPSocket() else { lastSearchReport = "Couldn't open a network connection."; return }
        let started = Date()
        var found: [String: Found] = [:]
        /// Answered, but without saying which light it is: asked again afterwards.
        var unnamed: Set<String> = []
        var reached: Set<String> = []
        var hubs: Set<String> = []
        var ignored: Set<String> = []
        var sent = 0, failedSends = 0, answers = 0, lastError: Int32 = 0, roundsDone = 0

        func take(_ result: [String: Any], mac: String, from: String, signed: Bool) {
            var pilot: [String: AnyHashable] = [:]
            for (key, value) in result { if let value = value as? AnyHashable { pilot[key] = value } }
            let light = Found(address: from, mac: WizKey.normalisedMac(mac), pilot: pilot, signsReplies: signed)
            found[from] = light
            unnamed.remove(from)
            report(light)
        }

        func collect(until deadline: Date) {
            while Date() < deadline {
                guard let (data, from) = socket.receive(timeout: max(0.005, deadline.timeIntervalSinceNow)) else { return }
                answers += 1
                guard found[from] == nil, let object = decode(data) else { continue }
                // The Mac mini hub answers too: remembered, not a light.
                if let result = object["result"] as? [String: Any], result[HubLink.marker] != nil {
                    // Not a light either way; remembered only if it proves it's our hub.
                    if HubLink.isGenuine(result, from: from) { hubs.insert(from) } else { ignored.insert(from) }
                    continue
                }
                guard let result = object["result"] as? [String: Any],
                      let mac = result["mac"] as? String, isHardwareAddress(mac) else {
                    // Something on port 38899 answered (an error, or no hardware address): a WiZ device, so ask who it is.
                    unnamed.insert(from)
                    continue
                }
                take(result, mac: mac, from: from, signed: object["hmac"] != nil)
            }
        }

        // The phone has to look up each address on the Wi-Fi before it can send to it. Asking hundreds
        // at once overwhelms that and most sends are refused (as seen on a real phone: 936 of 992), so
        // it goes a few at a time, and keeps going round. An address that was refused is tried again
        // next round; after about 20 seconds the phone forgets the refusal, so a thorough search runs
        // past that to catch devices that were dozing the first time.
        var round = 0
        // (A broken socket ends the search rather than spinning until its time is up.)
        while !cancelled.isSet && !socket.broken {
            round += 1
            for (index, target) in targets.enumerated() where found[target] == nil && !unnamed.contains(target) && !hubs.contains(target) && !ignored.contains(target) {
                if cancelled.isSet { break }
                if socket.send(payload, to: target, port: port) {
                    sent += 1
                    reached.insert(target)
                } else {
                    failedSends += 1
                    lastError = errno
                    LinkHealth.sendFailed(errno)
                }
                if index % 4 == 3 { collect(until: Date().addingTimeInterval(0.025)) }
            }
            collect(until: Date().addingTimeInterval(round == 1 ? 0.8 : 0.5))
            roundsDone = round
            let longEnough = Date().timeIntervalSince(started) >= minimumDuration
            if round >= max(1, rounds) && longEnough { break }
            if found.count + unnamed.count >= targets.count { break }
        }
        if let hub = hubs.sorted().first(where: { $0 != LocalNetwork.ownAddress() }) { HubLink.remember(hub) }
        // Devices that answered without naming themselves: ask for their details.
        for address in unnamed where !cancelled.isSet {
            guard let ask = message("getSystemConfig", [:]) else { break }
            if case .succeeded(let object) = exchange(ask, method: "getSystemConfig", address: address, schedule: readSchedule, ticket: nil),
               let result = object["result"] as? [String: Any], let mac = result["mac"] as? String, isHardwareAddress(mac) {
                take(result, mac: mac, from: address, signed: object["hmac"] != nil)
            }
        }
        let wifi = LocalNetwork.wifiInterface()
        lastSearchReport = "Network \(wifi?.name ?? "none") \(wifi.map { LocalNetwork.format($0.address) } ?? "-")/\(wifi.map { LocalNetwork.format($0.mask) } ?? "-") · asked \(targets.count) × \(roundsDone) in \(Int(Date().timeIntervalSince(started)))s · sent \(sent) · refused \(failedSends)\(failedSends > 0 ? " (error \(lastError))" : "") · never reached \(targets.count - reached.count) · replies \(answers) · devices \(found.count)\(unnamed.isEmpty ? "" : " · unnamed \(unnamed.sorted().joined(separator: ","))")"
    }
}

/// Notes whether messages are getting out, to tell "Lumen isn't allowed on the local network" apart
/// from one light not answering.
enum LinkHealth {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var lastHeard = Date.distantPast
    nonisolated(unsafe) private static var lastBlocked = Date.distantPast

    static func heard() { lock.lock(); lastHeard = Date(); lock.unlock() }

    nonisolated(unsafe) private static var refused: [String: Int] = [:]

    static func sendFailed(_ code: Int32, to address: String? = nil) {
        lock.lock(); defer { lock.unlock() }
        if let address { refused[address, default: 0] += 1 }
        // iOS refuses local sends with "no route to host" when Local Network access is off.
        guard code == EHOSTUNREACH || code == ENETUNREACH || code == EPERM else { return }
        lastBlocked = Date()
    }

    /// How many times the phone refused to send to this address (it couldn't find it on the Wi-Fi right then).
    static func refusals(for address: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return refused[address, default: 0]
    }

    /// Sends were refused recently and nothing has answered since.
    static var looksBlocked: Bool {
        lock.lock(); defer { lock.unlock() }
        return Date().timeIntervalSince(lastBlocked) < 30 && lastBlocked > lastHeard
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

    /// The newest ticket handed out for this light (nil if none yet).
    static func latest(for address: String) -> Int? {
        lock.lock(); defer { lock.unlock() }
        return latest[address]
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
            LinkHealth.sendFailed(errno)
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
    /// Set when reading failed for a reason other than "nothing arrived in time" (iOS can take a
    /// listening socket away while the app is in the background). A broken socket is replaced, not reused.
    private(set) var broken = false

    init?() {
        descriptor = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard descriptor >= 0 else { return nil }
        var yes: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
    }

    /// A socket that listens on a fixed port (Govee lights always answer to port 4002).
    convenience init?(bindingTo port: UInt16) {
        self.init()
        var yes: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(descriptor, SOL_SOCKET, SO_REUSEPORT, &yes, socklen_t(MemoryLayout<Int32>.size))
        var local = sockaddr_in()
        local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        local.sin_family = sa_family_t(AF_INET)
        local.sin_port = port.bigEndian
        local.sin_addr.s_addr = INADDR_ANY
        let bound = withUnsafePointer(to: &local) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { return nil }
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
                    // Never waits: a send that can't go now fails at once (and is retried), so it can't hold a thread.
                    sendto(descriptor, buffer.baseAddress, buffer.count, MSG_DONTWAIT, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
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
        receiveWithPort(timeout: timeout).map { ($0.0, $0.1) }
    }

    /// The same, also saying which port it came from (so an answer can go back to it).
    func receiveWithPort(timeout: TimeInterval) -> (Data, String, UInt16)? {
        let micro = max(1000, Int(timeout * 1_000_000))
        var wait = timeval(tv_sec: micro / 1_000_000, tv_usec: Int32(micro % 1_000_000))
        // Without its time limit a read could wait for ever: treat that as a broken socket.
        if setsockopt(descriptor, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size)) != 0 {
            broken = true
            return nil
        }

        let capacity = 4096
        var buffer = [UInt8](repeating: 0, count: capacity)
        var source = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let count = withUnsafeMutablePointer(to: &source) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                recvfrom(descriptor, &buffer, capacity, 0, $0, &length)
            }
        }
        guard count > 0 else {
            if count < 0 {
                let error = errno
                if error != EAGAIN && error != EWOULDBLOCK && error != EINTR { broken = true }
            }
            return nil
        }
        var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &source.sin_addr, &text, socklen_t(INET_ADDRSTRLEN))
        return (Data(buffer[0..<count]), String(cString: text), UInt16(bigEndian: source.sin_port))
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
                  flags & IFF_UP != 0, flags & IFF_LOOPBACK == 0, flags & IFF_POINTOPOINT == 0 else { continue }
            let name = String(cString: current.pointee.ifa_name)
            // Never a VPN tunnel, a bridge or Apple's peer-to-peer links (a Mac may run NordVPN or Tailscale).
            if ["utun", "ipsec", "ppp", "bridge", "awdl", "llw", "gif", "stf"].contains(where: { name.hasPrefix($0) }) { continue }
            let address = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let mask = maskPointer.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            // Skip self-assigned addresses (169.254.x.x).
            if address >> 16 == 0xA9FE { continue }
            candidates.append(Interface(address: address, mask: mask, name: name))
        }
        // Wi-Fi is "en0" on the phone, whatever kind of addresses the router hands out (some building
        // networks don't use the usual 192.168 kind). Elsewhere (the simulator on a Mac) take the first
        // private network. Never mobile data.
        return candidates.first { $0.name == "en0" } ?? candidates.first { $0.name.hasPrefix("en") && isPrivate($0.address) }
            ?? candidates.first { isPrivate($0.address) } ?? candidates.first
    }

    private static func isPrivate(_ address: UInt32) -> Bool {
        address >> 24 == 10 || address >> 20 == 0xAC1 || address >> 16 == 0xC0A8
    }

    /// Every other address on this network, nearest first. Very large networks are trimmed to the
    /// 4,096 addresses around this phone, which covers any home or building network.
    static func neighbourAddresses() -> [String] {
        guard let interface = wifiInterface() else { return [] }
        var mask = interface.mask
        if mask == 0 || ~mask > 4095 { mask = 0xFFFF_F000 }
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

    /// Strictly on this machine's own Wi-Fi network (not just any private address, such as a VPN's).
    static func isOnWiFiSubnet(_ address: String) -> Bool {
        guard let value = parse(address), let wifi = cachedWiFi(), wifi.mask != 0 else { return false }
        return value & wifi.mask == wifi.address & wifi.mask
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

/// Runs network work that blocks (waiting for a light's answer) on a thread of its own, never on a
/// shared pool that can run out of threads.
enum Blocking {
    /// At most this many at once (far more than a home ever needs); beyond it, work waits its turn.
    private static let slots = DispatchSemaphore(value: 48)

    /// Hands out slots in order without blocking the caller.
    private static let gate = DispatchQueue(label: "lumen.blocking.gate", qos: .userInteractive)

    static func run(qos: QualityOfService, _ work: @escaping @Sendable () -> Void) {
        // The slot is taken before the thread is made, so threads never pile up waiting.
        gate.async {
            slots.wait()
            let thread = Thread {
                defer { slots.signal() }
                work()
            }
            thread.qualityOfService = qos
            thread.stackSize = 512 * 1024
            thread.start()
        }
    }
}


/// Learns, per light, how many sends it takes before one gets through (some bulbs lose most of what
/// they're sent: seen on the bench, a getPilot answered only on the ninth try). Only a light that DID
/// answer, but late, counts as lossy: a light that doesn't answer at all (switched off at the wall, or
/// we're away) isn't helped by more resends, so it gets the normal schedule, never a longer one.
enum LossyLights {
    private static let lock = NSLock()
    /// Recent answers per address (1 = in time, 4 = late, 0 = no answer), newest last.
    nonisolated(unsafe) private static var recent: [String: [Int]] = [:]

    /// Judged on how long the answer took, not how many copies went out meanwhile: a light that simply
    /// answers in a quarter of a second has been sent several copies by then, and isn't losing them.
    /// Over 0.9 s (well past the slowest bulbs' usual half second) means sends were lost (counted as needing 4+ tries).
    static func answered(_ address: String, after elapsed: TimeInterval) { note(address, elapsed > 0.9 ? 4 : 1) }
    static func missed(_ address: String) { note(address, 0) }

    private static func note(_ address: String, _ tries: Int) {
        lock.lock(); defer { lock.unlock() }
        var list = recent[address] ?? []
        list.append(tries)
        if list.count > 8 { list.removeFirst(list.count - 8) }
        recent[address] = list
    }

    /// Lossy: lately it has answered only after four or more tries at least twice, and it isn't
    /// currently silent (its last three exchanges all got no answer).
    static func isLossy(_ address: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let list = recent[address] ?? []
        if list.count >= 3 && list.suffix(3).allSatisfy({ $0 == 0 }) { return false }
        return list.filter { $0 >= 4 }.count >= 2
    }

    /// Has answered late at least twice lately, even if it's silent now (so a slow light gets one more
    /// missed check before it's shown as reconnecting).
    static func answersLate(_ address: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        return (recent[address] ?? []).filter { $0 >= 4 }.count >= 2
    }

    /// The schedule to use: as given, or, for a change from the app to a lossy light, at least eight seconds of
    /// steady resends. Reads, polls, widgets and Siri always keep the schedule they asked for.
    static func schedule(_ given: [TimeInterval], for address: String, allowLonger: Bool) -> [TimeInterval] {
        guard allowLonger, isLossy(address) else { return given }
        let total = given.reduce(0, +)
        guard total < 8 else { return given }
        var longer = given
        var sum = total
        while sum < 8 { longer.append(0.3); sum += 0.3 }
        return longer
    }
}


/// For the test bench: every change sent, per address, so a test can check nothing unexpected (a colour,
/// a scene) went to a light. Off unless a test switches it on.
enum SentLog {
    private static let lock = NSLock()
    nonisolated(unsafe) static var enabled = false
    nonisolated(unsafe) private static var entries: [(Date, String, [String: Any])] = []

    static func note(_ address: String, _ params: [String: Any]) {
        guard enabled else { return }
        lock.lock(); defer { lock.unlock() }
        entries.append((Date(), address, params))
        if entries.count > 5000 { entries.removeFirst(entries.count - 5000) }
    }

    static func since(_ date: Date, to address: String) -> [[String: Any]] {
        lock.lock(); defer { lock.unlock() }
        return entries.filter { $0.0 >= date && $0.1 == address }.map(\.2)
    }

    /// When the first change since `date` went to this address (for the bench's timing).
    static func firstSent(since date: Date, to address: String) -> Date? {
        lock.lock(); defer { lock.unlock() }
        return entries.first { $0.0 >= date && $0.1 == address }?.0
    }
}
