import Foundation

/// H.264 says in its header (SPS) whether pictures may arrive out of order. The Mac's encoder never mixes them up, but doesn't say so,
/// and some TVs then hold back up to four pictures at 1080p before they show the first. This adds the missing line.
enum SPS {
    private struct Bits {
        var b: [UInt8], at = 0, failed = false
        mutating func u(_ n: Int) -> Int {
            var v = 0
            for _ in 0..<n { guard at < b.count * 8 else { failed = true; return 0 }; v = v << 1 | Int(b[at >> 3] >> (7 - UInt8(at & 7)) & 1); at += 1 }
            return v
        }
        mutating func ue() -> Int {
            var z = 0
            while u(1) == 0 { z += 1; if failed || z > 31 { failed = true; return 0 } }
            return (1 << z) - 1 + u(z)
        }
    }
    private static var last: (from: [UInt8], to: [UInt8]) = ([], [])
    private static let lock = NSLock()
    private static let off = UserDefaults.standard.bool(forKey: "plainHeader")      // to compare on a real TV

    /// The same header with "show every picture at once", or the header as it was when it can't be read or already says something.
    static func inOrder(_ nal: [UInt8]) -> [UInt8] {
        if off { return nal }
        lock.lock(); defer { lock.unlock() }
        if last.from != nal { last = (nal, rewrite(nal) ?? nal) }
        return last.to
    }

    private static func rewrite(_ nal: [UInt8]) -> [UInt8]? {
        guard nal.count > 4, nal[0] & 0x1F == 7 else { return nil }
        var plain = [UInt8](), zeros = 0
        for x in nal { if zeros >= 2, x == 3 { zeros = 0; continue }; plain.append(x); zeros = x == 0 ? zeros + 1 : 0 }
        var r = Bits(b: plain, at: 8)
        let profile = r.u(8); _ = r.u(16); _ = r.ue()
        if profile == 100 {
            guard r.ue() == 1 else { return nil }
            _ = r.ue(); _ = r.ue(); _ = r.u(1)
            guard r.u(1) == 0 else { return nil }                       // scaling lists
        } else if profile != 66 && profile != 77 { return nil }
        _ = r.ue()
        let order = r.ue()
        if order == 0 { _ = r.ue() } else if order != 2 { return nil }
        let kept = r.ue(); _ = r.u(1); _ = r.ue(); _ = r.ue()
        if r.u(1) == 0 { _ = r.u(1) }
        _ = r.u(1)
        if r.u(1) == 1 { for _ in 0..<4 { _ = r.ue() } }
        let flag = r.at, extra = r.u(1) == 1
        if extra {
            if r.u(1) == 1, r.u(8) == 255 { _ = r.u(32) }
            if r.u(1) == 1 { _ = r.u(1) }
            if r.u(1) == 1 { _ = r.u(4); if r.u(1) == 1 { _ = r.u(24) } }
            if r.u(1) == 1 { _ = r.ue(); _ = r.ue() }
            if r.u(1) == 1 { _ = r.u(32); _ = r.u(32); _ = r.u(1) }
            guard r.u(1) == 0, r.u(1) == 0 else { return nil }          // buffer timing, never used here
            _ = r.u(1)
            let end = r.at
            guard r.u(1) == 0, !r.failed else { return nil }            // it already says something
            r.at = end
        }
        guard !r.failed else { return nil }
        var bits = (0..<(extra ? r.at : flag)).map { plain[$0 >> 3] >> (7 - UInt8($0 & 7)) & 1 }
        func ue(_ v: Int) { let n = v + 1, w = Int.bitWidth - n.leadingZeroBitCount; bits += [UInt8](repeating: 0, count: w - 1); for i in stride(from: w - 1, through: 0, by: -1) { bits.append(UInt8(n >> i & 1)) } }
        if !extra { bits.append(1); bits += [UInt8](repeating: 0, count: 8) }       // the extra part, with nothing else in it
        bits += [1, 1]; ue(0); ue(0); ue(15); ue(15); ue(0); ue(max(1, kept))       // no size limits, 0 pictures out of order, and what has to be kept
        bits.append(1); while bits.count % 8 != 0 { bits.append(0) }
        var out = [UInt8](); zeros = 0
        for i in stride(from: 0, to: bits.count, by: 8) {
            let x = bits[i..<i + 8].reduce(UInt8(0)) { $0 << 1 | $1 }
            if zeros >= 2, x <= 3 { out.append(3); zeros = 0 }
            out.append(x); zeros = x == 0 ? zeros + 1 : 0
        }
        return out
    }
}
