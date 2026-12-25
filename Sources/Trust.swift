import CryptoKit
import Foundation

/// A TV or other device that may watch. The Mac keeps only a fingerprint of its key; the key itself stays in that device's browser.
struct Device: Codable, Identifiable, Equatable {
    var id: String, name: String, print: String, added: Date, seen: Date, ip: String
}

/// A device that asks to watch.
struct Ask: Identifiable, Equatable {
    enum Answer { case wait, yes, no }
    let id: String, name: String, ip: String, at: Double
    /// Shown on the device and on the Mac, so that the person can see which device is asking. It opens nothing.
    let number: Int
    var answer = Answer.wait
}

/// The devices allowed for good.
final class Trust {
    static let shared = Trust(UserDefaults.standard)
    private let lock = NSLock(), store: UserDefaults?
    private var list: [Device] = []
    init(_ s: UserDefaults?) {
        store = s
        if let d = s?.data(forKey: "devices"), let l = try? JSONDecoder().decode([Device].self, from: d) { list = l }
    }

    static func newKey() -> String { SymmetricKey(size: .bits256).withUnsafeBytes { $0.map { String(format: "%02x", $0) }.joined() } }
    static func fingerprint(_ key: String) -> String { SHA256.hash(data: Data(key.utf8)).map { String(format: "%02x", $0) }.joined() }

    var devices: [Device] { lock.withLock { list } }
    func find(_ print: String) -> Device? { lock.withLock { list.first { $0.print == print } } }
    func add(_ d: Device) { change { $0.removeAll { $0.id == d.id }; $0.append(d); if $0.count > 50 { $0.removeFirst() } } }
    func remove(_ id: String) { change { $0.removeAll { $0.id == id } } }
    func saw(_ id: String, _ ip: String) { change { l in if let i = l.firstIndex(where: { $0.id == id }) { l[i].seen = Date(); l[i].ip = ip } } }
    private func change(_ f: (inout [Device]) -> Void) {
        lock.withLock { f(&list); if let store, let d = try? JSONEncoder().encode(list) { store.set(d, forKey: "devices") } }
    }

    /// A short name from what the browser says about itself. It can claim anything, so it is only a hint and is kept plain.
    static func name(_ agent: String) -> String {
        func plain(_ s: Substring) -> String { String(s.filter { $0.isASCII && ($0.isLetter || $0.isNumber || " -_.".contains($0)) }.prefix(28)).trimmingCharacters(in: .whitespaces) }
        if let r = agent.range(of: "BRAVIA") { let m = plain(agent[r.lowerBound...].prefix { $0 != ";" && $0 != ")" && $0 != "/" }.replacingOccurrences(of: " Build", with: "")[...]); return "Sony " + (m.isEmpty ? "TV" : m) }
        if agent.contains("Web0S") || agent.contains("webOS") { return "LG TV" }
        if agent.contains("Tizen") { return "Samsung TV" }
        if agent.contains("iPhone") { return "iPhone" }
        if agent.contains("iPad") { return "iPad" }
        if let r = agent.range(of: #"Android [0-9.]+; "#, options: .regularExpression) {
            let m = plain(agent[r.upperBound...].prefix { $0 != ";" && $0 != ")" }.replacingOccurrences(of: #" Build.*"#, with: "", options: .regularExpression)[...])
            return m.count > 1 ? "Android, " + m : "Android device"
        }
        for (k, n) in [("Macintosh", "Mac"), ("Windows", "Windows computer"), ("CrOS", "Chromebook"), ("Linux", "Linux device or TV")] where agent.contains(k) { return n }
        return "Unknown device"
    }

    /// Only this kind of address may connect: the home network, never the internet.
    static func near(_ ip: String) -> Bool {
        guard let a = IPv4(ip) else { return false }
        if a[0] == 10 || a[0] == 127 || a[0] == 192 && a[1] == 168 || a[0] == 172 && (16...31).contains(a[1]) || a[0] == 169 && a[1] == 254 || a[0] == 100 && (64...127).contains(a[1]) { return true }
        return Net.interfaceIPs().contains { IPv4($0).map { $0[0] == a[0] && $0[1] == a[1] && $0[2] == a[2] } ?? false }     // a few networks use public addresses inside
    }
    static func IPv4(_ s: String) -> [Int]? {
        let p = s.split(separator: ".", omittingEmptySubsequences: false).map { Int($0) }
        guard p.count == 4, p.allSatisfy({ $0 != nil && (0...255).contains($0!) }) else { return nil }
        return p.map { $0! }
    }
}
