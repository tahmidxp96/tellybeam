import Foundation

/// Sound at a quarter of the size, for slow connections: 4 bits a sample (IMA ADPCM), which any TV can unpack in a few lines of script.
/// Every piece stands on its own: for left and right the first sample (2 bytes), the step (1) and a spare 0, then one byte per moment.
enum LightSound {
    static let steps: [Int32] = [7, 8, 9, 10, 11, 12, 13, 14, 16, 17, 19, 21, 23, 25, 28, 31, 34, 37, 41, 45, 50, 55, 60, 66, 73, 80, 88, 97, 107, 118, 130, 143, 157, 173, 190,
        209, 230, 253, 279, 307, 337, 371, 408, 449, 494, 544, 598, 658, 724, 796, 876, 963, 1060, 1166, 1282, 1411, 1552, 1707, 1878, 2066, 2272, 2499, 2749, 3024, 3327, 3660,
        4026, 4428, 4871, 5358, 5894, 6484, 7132, 7845, 8630, 9493, 10442, 11487, 12635, 13899, 15289, 16818, 18500, 20350, 22385, 24623, 27086, 29794, 32767]
    static let moves: [Int] = [-1, -1, -1, -1, 2, 4, 6, 8]

    /// pcm: 16-bit stereo.
    static func pack(_ pcm: Data) -> Data {
        let n = pcm.count / 4
        guard n > 0 else { return Data() }
        var out = Data(count: 8 + n)
        pcm.withUnsafeBytes { raw in out.withUnsafeMutableBytes { o in
            let s = raw.bindMemory(to: Int16.self)
            for c in 0..<2 {
                var guess = Int32(s[c]), change: Int32 = 0
                let look = min(n, 33)
                for i in 1..<max(look, 1) where look > 1 { change += abs(Int32(s[2 * i + c]) - Int32(s[2 * i - 2 + c])) }
                let mean = change / Int32(max(1, look - 1))
                var at = steps.firstIndex { $0 >= mean } ?? 88
                o[4 * c] = UInt8(truncatingIfNeeded: guess); o[4 * c + 1] = UInt8(truncatingIfNeeded: guess >> 8); o[4 * c + 2] = UInt8(at)
                for i in 0..<n {
                    let step = steps[at]
                    var d = Int32(s[2 * i + c]) - guess, code: UInt8 = 0, move = step >> 3
                    if d < 0 { code = 8; d = -d }
                    if d >= step { code |= 4; d -= step; move += step }
                    if d >= step >> 1 { code |= 2; d -= step >> 1; move += step >> 1 }
                    if d >= step >> 2 { code |= 1; move += step >> 2 }
                    guess = max(-32768, min(32767, code & 8 != 0 ? guess - move : guess + move))
                    at = max(0, min(88, at + moves[Int(code & 7)]))
                    o[8 + i] |= c == 0 ? code : code << 4
                }
            }
        } }
        return out
    }
}
