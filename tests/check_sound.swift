import Foundation
// Checks the light sound: how close it stays to the original, and that the TV's own script unpacks it to the same samples as here.
@main struct Check { static func main() throws {
    func same(_ d: Data) -> [Int16] {
        let u = [UInt8](d), n = u.count - 8; var o = [Int16](repeating: 0, count: 2 * n)
        for c in 0..<2 { var g = Int32(Int16(bitPattern: UInt16(u[4 * c]) | UInt16(u[4 * c + 1]) << 8)), a = Int(u[4 * c + 2])
            for i in 0..<n { let k = Int(c == 0 ? u[8 + i] & 15 : u[8 + i] >> 4), s = LightSound.steps[a]; var m = s >> 3
                if k & 4 != 0 { m += s }; if k & 2 != 0 { m += s >> 1 }; if k & 1 != 0 { m += s >> 2 }
                g = max(-32768, min(32767, k & 8 != 0 ? g - m : g + m)); a = max(0, min(88, a + LightSound.moves[k & 7])); o[2 * i + c] = Int16(g) } }
        return o
    }
    let dir = CommandLine.arguments[1]; var bad = false, x: UInt32 = 7
    func noise() -> Double { x = x &* 1664525 &+ 1013904223; return Double(x) / 4294967296 * 2 - 1 }
    let kinds: [(String, Double, (Int) -> Double)] = [("chord", 25, { i in [220.0, 277, 330, 880, 1760].enumerated().reduce(0) { $0 + sin(Double(i) * 2 * .pi * $1.element / 48000) * 0.3 / Double($1.offset + 1) } }),
        ("quiet chord", 20, { i in sin(Double(i) * 2 * .pi * 330 / 48000) * 0.01 }), ("music with hiss", 18, { i in sin(Double(i) * 2 * .pi * 200 / 48000) * 0.4 + noise() * 0.03 }), ("silence", 0, { _ in 0 })]
    for (n, (name, least, f)) in kinds.enumerated() {
        var pcm = [Int16](); for i in 0..<48000 { let v = Int16(f(i) * 32000); pcm += [v, v / 2] }
        var out = [Int16](), all = Data()
        for k in stride(from: 0, to: 96000, by: 9600) { let p = LightSound.pack(pcm[k..<k + 9600].withUnsafeBytes { Data($0) }); out += same(p); all += p }
        var a = 0.0, b = 0.0; for i in pcm.indices { a += pow(Double(pcm[i]), 2); b += pow(Double(pcm[i]) - Double(out[i]), 2) }
        let snr = b == 0 ? 99 : 10 * log10(a / b), good = out.count == pcm.count && snr >= least; if !good { bad = true }
        print(good ? "ok  " : "BAD ", name, String(format: "%.0f dB above its own noise, %.0f%% of the size", snr, Double(all.count) / 1920.0))
        try all.write(to: URL(fileURLWithPath: "\(dir)/\(n).light")); try out.withUnsafeBytes { Data($0) }.write(to: URL(fileURLWithPath: "\(dir)/\(n).pcm"))
    }
    if LightSound.pack(Data()).count != 0 || LightSound.pack(Data([1, 0, 2, 0])).count != 9 { bad = true; print("BAD  tiny pieces") }
    exit(bad ? 1 : 0)
} }
