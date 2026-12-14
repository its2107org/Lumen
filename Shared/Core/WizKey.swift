import CryptoKit
import Foundation

/// Newer WiZ lights only obey changes that are "signed" with a secret key belonging to your WiZ home.
/// The WiZ app can export that key (Home settings > Integrations > Local integrations). Lumen keeps it
/// in the iPhone's keychain, shared only with Lumen's own widgets and Control Centre buttons, and never
/// sends it anywhere: it's only used to sign messages on the phone.
enum WizKey {
    private static let service = "lumen.wiz"
    private static let keyAccount = "udpSigningKey"
    private static let inventoryAccount = "inventory"

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cached: (loaded: Bool, key: Data?) = (false, nil)
    /// Used by the self-test only.
    nonisolated(unsafe) static var testKey: Data?

    /// The decoded key, or nil if none is set up.
    static var current: Data? {
        if let testKey { return testKey }
        lock.lock(); defer { lock.unlock() }
        if !cached.loaded {
            switch SharedVault.readChecked(service: service, account: keyAccount) {
            case .found(let data):
                let text = String(data: data, encoding: .utf8)
                cached = (true, text.flatMap(decodeHex))
            case .missing:
                cached = (true, nil)
            case .unavailable:
                // Keychain couldn't be read just now (e.g. phone locked): try again next time instead of remembering nil.
                return nil
            }
        }
        return cached.key
    }

    static var isSet: Bool { current != nil }

    /// Saves a key typed or pasted in. Returns false if it isn't a 32-character key or couldn't be kept.
    @discardableResult
    static func save(_ text: String) -> Bool {
        guard let hex = clean(text), let key = decodeHex(hex) else { return false }
        // Not kept (a locked phone, say): say so, rather than seem saved and lose it on the next launch.
        guard SharedVault.write(Data(hex.utf8), service: service, account: keyAccount, thisDeviceOnly: true) else { return false }
        lock.lock(); cached = (true, key); lock.unlock()
        return true
    }

    static func remove() {
        SharedVault.delete(service: service, account: keyAccount)
        lock.lock(); cached = (true, nil); lock.unlock()
    }

    /// Forget the cached copy (e.g. the app changed it while a widget was running).
    static func reload() { lock.lock(); cached = (false, nil); lock.unlock() }

    /// Accepts the key with or without spaces or dashes; returns 32 lowercase hex characters.
    static func clean(_ text: String) -> String? {
        let hex = text.lowercased().filter { !$0.isWhitespace && $0 != "-" && $0 != ":" && $0 != "\"" }
        guard hex.count == 32, hex.allSatisfy(\.isHexDigit) else { return nil }
        return hex
    }

    static func decodeHex(_ hex: String) -> Data? {
        guard hex.count % 2 == 0, !hex.isEmpty else { return nil }
        var data = Data(capacity: hex.count / 2)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            data.append(byte)
            index = next
        }
        return data
    }

    // MARK: Signing

    /// Builds a signed message exactly as the WiZ app and Home Assistant do: the settings get a
    /// timestamp (`sigTs`), and `hmac` is HMAC-SHA256 over those exact settings bytes. The same bytes
    /// are put in the message, so what's signed is always exactly what's sent.
    static func signedMessage(method: String, params: [String: Any], key: Data, timestamp: Int = Int(Date().timeIntervalSince1970)) -> Data? {
        guard let paramsJSON = orderedJSON(params, appending: ("sigTs", timestamp)) else { return nil }
        let mac = HMAC<SHA256>.authenticationCode(for: Data(paramsJSON.utf8), using: SymmetricKey(data: key))
        let signature = Data(mac).base64EncodedString()
        return Data("{\"method\":\"\(method)\",\"env\":\"pro\",\"params\":\(paramsJSON),\"hmac\":\"\(signature)\"}".utf8)
    }

    /// Compact JSON with keys in a fixed (sorted) order, plus one extra key at the end.
    static func orderedJSON(_ params: [String: Any], appending extra: (String, Int)? = nil) -> String? {
        var parts: [String] = []
        for key in params.keys.sorted() where key != extra?.0 {
            guard let name = fragment(key), let value = fragment(params[key]!) else { return nil }
            parts.append("\(name):\(value)")
        }
        if let extra, let name = fragment(extra.0) { parts.append("\(name):\(extra.1)") }
        return "{" + parts.joined(separator: ",") + "}"
    }

    private static func fragment(_ value: Any) -> String? {
        guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.fragmentsAllowed, .sortedKeys, .withoutEscapingSlashes]) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: WiZ export

    /// A device listed in the WiZ app's export.
    struct KnownDevice: Codable, Hashable {
        var mac: String
        var name: String?
        var model: String?
    }

    struct ImportResult {
        var key: String?
        var devices: [KnownDevice]
    }

    /// Reads the WiZ app's "Local integrations" export file. The layout isn't published, so this looks
    /// through the whole file for the signing key and for anything that looks like a device.
    static func readExport(_ data: Data) -> ImportResult {
        var result = ImportResult(key: nil, devices: [])
        if let object = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) {
            walk(object, into: &result)
        } else if let text = String(data: data, encoding: .utf8) {
            result.key = clean(text)
        }
        var seen = Set<String>()
        result.devices = result.devices.filter { seen.insert($0.mac).inserted }
        return result
    }

    private static func walk(_ object: Any, into result: inout ImportResult) {
        if let dictionary = object as? [String: Any] {
            for (name, value) in dictionary {
                let lower = name.lowercased()
                if result.key == nil, lower.contains("signing") || lower.contains("udpkey") || lower == "key",
                   let text = value as? String, let hex = clean(text) {
                    result.key = hex
                }
            }
            if let mac = (dictionary["mac"] ?? dictionary["macAddress"] ?? dictionary["mac_address"]) as? String,
               WizLink.isHardwareAddress(mac) {
                let name = (dictionary["name"] ?? dictionary["deviceName"] ?? dictionary["label"]) as? String
                let model = (dictionary["moduleName"] ?? dictionary["model"] ?? dictionary["type"]) as? String
                result.devices.append(KnownDevice(mac: normalisedMac(mac), name: name, model: model))
            }
            for value in dictionary.values { walk(value, into: &result) }
        } else if let array = object as? [Any] {
            for value in array { walk(value, into: &result) }
        }
    }

    static func normalisedMac(_ mac: String) -> String {
        mac.lowercased().filter { $0 != ":" && $0 != "-" }
    }

    static var inventory: [KnownDevice] {
        guard let data = SharedVault.read(service: service, account: inventoryAccount) else { return [] }
        return (try? JSONDecoder().decode([KnownDevice].self, from: data)) ?? []
    }

    static func saveInventory(_ devices: [KnownDevice]) {
        guard !devices.isEmpty, let data = try? JSONEncoder().encode(devices) else { return }
        SharedVault.write(data, service: service, account: inventoryAccount)
    }
}
