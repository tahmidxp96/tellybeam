import CoreImage
import CryptoKit
import CoreVideo
import Foundation

/// The screen as 64 x 64 squares, to find and send only what changed.
enum Tiles {
    struct Rect: Equatable { var x: Int, y: Int, w: Int, h: Int; var area: Int { w * h } }     // in squares
    static let size = 64

    /// Marks the squares that differ between two pictures of the same size. False when they cannot be compared.
    static func diff(_ a: CVPixelBuffer, _ b: CVPixelBuffer, cols: Int, rows: Int, into marks: inout [Bool]) -> Bool {
        guard CVPixelBufferGetWidth(a) == CVPixelBufferGetWidth(b), CVPixelBufferGetHeight(a) == CVPixelBufferGetHeight(b),
              CVPixelBufferGetPlaneCount(a) == 2, CVPixelBufferGetPlaneCount(b) == 2,
              CVPixelBufferLockBaseAddress(a, .readOnly) == 0 else { return false }
        defer { CVPixelBufferUnlockBaseAddress(a, .readOnly) }
        guard CVPixelBufferLockBaseAddress(b, .readOnly) == 0 else { return false }
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        let width = CVPixelBufferGetWidth(a)
        for plane in 0..<2 {        // brightness, then color at half height; both are one byte per pixel across
            guard let pa = CVPixelBufferGetBaseAddressOfPlane(a, plane), let pb = CVPixelBufferGetBaseAddressOfPlane(b, plane) else { return false }
            let sa = CVPixelBufferGetBytesPerRowOfPlane(a, plane), sb = CVPixelBufferGetBytesPerRowOfPlane(b, plane)
            for y in 0..<CVPixelBufferGetHeightOfPlane(a, plane) {
                let la = pa + y * sa, lb = pb + y * sb
                if memcmp(la, lb, width) == 0 { continue }
                let row = min(y / (plane == 0 ? size : size / 2), rows - 1) * cols
                for c in 0..<cols where !marks[row + c] {
                    let x = c * size
                    if memcmp(la + x, lb + x, min(size, width - x)) != 0 { marks[row + c] = true }
                }
            }
        }
        return true
    }

    /// How much text or how many hard edges a square holds: the share of neighboring pixels, across, that differ strongly.
    static func edges(_ b: CVPixelBuffer, cols: Int, rows: Int, only marks: [Bool], into out: inout [Float]) {
        guard CVPixelBufferLockBaseAddress(b, .readOnly) == 0 else { return }
        defer { CVPixelBufferUnlockBaseAddress(b, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddressOfPlane(b, 0)?.assumingMemoryBound(to: UInt8.self) else { return }
        let step = CVPixelBufferGetBytesPerRowOfPlane(b, 0), w = CVPixelBufferGetWidth(b), h = CVPixelBufferGetHeight(b)
        for i in marks.indices where marks[i] {
            let x0 = i % cols * size, x1 = min(x0 + size, w) - 1, y0 = i / cols * size
            guard x0 < x1, y0 < h else { out[i] = 0; continue }     // a picture smaller than the grid
            var hard = 0, all = 0
            for y in stride(from: y0, to: min(y0 + size, h), by: 4) {
                let l = base + y * step
                for x in x0..<x1 where abs(Int(l[x]) - Int(l[x + 1])) > 40 { hard += 1 }
                all += x1 - x0
            }
            out[i] = Float(hard) / Float(max(1, all))
        }
    }

    /// Covers the marked squares with a few rectangles, wasting as little as possible.
    static func cover(_ marks: [Bool], cols: Int, rows: Int, most: Int = 6) -> [Rect] {
        var out: [Rect] = []
        for y in 0..<rows {
            var x = 0
            while x < cols {
                guard marks[y * cols + x] else { x += 1; continue }
                let from = x
                while x < cols, marks[y * cols + x] { x += 1 }
                if let i = out.firstIndex(where: { $0.x == from && $0.w == x - from && $0.y + $0.h == y }) { out[i].h += 1 }
                else { out.append(Rect(x: from, y: y, w: x - from, h: 1)) }
            }
        }
        func join(_ a: Rect, _ b: Rect) -> Rect {
            let x = min(a.x, b.x), y = min(a.y, b.y)
            return Rect(x: x, y: y, w: max(a.x + a.w, b.x + b.w) - x, h: max(a.y + a.h, b.y + b.h) - y)
        }
        if out.count > 60 { return [out.dropFirst().reduce(out[0], join)] }
        while out.count > 1 {
            var best = (waste: Int.max, i: 0, j: 0)
            for i in 0..<out.count { for j in i + 1..<out.count {
                let waste = join(out[i], out[j]).area - out[i].area - out[j].area
                if waste < best.waste { best = (waste, i, j) }
            } }
            guard out.count > most || best.waste <= 1 else { break }
            let b = out.remove(at: best.j)
            out[best.i] = join(out[best.i], b)
        }
        return out
    }
}

/// One viewer in quick mode, with what it still has to receive.
final class QuickLink {
    let id: ObjectIdentifier, ip: String, send: (Data) -> Void
    var dirty: [Bool], soft: [Bool]     // soft: last sent in light quality, to be sharpened later
    var flying: [(id: UInt32, bytes: Int, at: Double, whole: Bool)] = []
    var next: UInt32 = 1, busy = false, changeAt = 0.0, lastSend = 0.0, video = 0.0
    var movedAt: [Double], polishAt = 0.0        // when each square last changed
    var runs: [Int]             // how often in a row a square changed quickly: video and scrolling, not typing
    var trip = 0.0, large = (total: 0.0, count: 0), rate = 1_000_000.0       // seconds, and bytes per second
    var pointer = false, point: PointerFeed.Send = { _, _ in }      // the page draws the mouse pointer itself
    var auto = false, paused = false             // auto mode: paused while the TV shows smooth video
    var drop = 0, dropAt = 0.0, fast = 0         // extra steps down in picture size, decided after every large change
    init(_ id: ObjectIdentifier, _ ip: String, squares: Int, send: @escaping (Data) -> Void) {
        self.id = id; self.ip = ip; self.send = send
        dirty = Array(repeating: true, count: squares); soft = Array(repeating: false, count: squares)
        movedAt = Array(repeating: 0, count: squares); runs = Array(repeating: 0, count: squares)
    }
}

/// The little of WebSocket we need: big binary messages out, short texts in.
enum WebSocket {
    static func accept(_ key: String) -> String {
        Data(Insecure.SHA1.hash(data: Data((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").utf8))).base64EncodedString()
    }
    static func frame(_ d: Data, opcode: UInt8 = 2) -> Data {
        var h = Data([0x80 | opcode]); let n = d.count
        if n < 126 { h.append(UInt8(n)) }
        else if n < 65536 { h += [126, UInt8(n >> 8), UInt8(n & 255)] }
        else { h.append(127); h += (0..<8).map { UInt8(truncatingIfNeeded: n >> (56 - 8 * $0)) } }
        return h + d
    }
    /// Takes complete messages off the front of the buffer. Nil means the other side broke the rules.
    static func take(_ buf: inout Data) -> [(opcode: UInt8, body: Data)]? {
        var out: [(UInt8, Data)] = []
        while buf.count >= 6 {
            let b = [UInt8](buf.prefix(8)), n = Int(b[1] & 127)
            guard b[1] & 128 != 0, n < 127 else { return nil }      // viewers only send short, masked messages
            let head = n == 126 ? 4 : 2, size = n == 126 ? Int(b[2]) << 8 | Int(b[3]) : n
            guard size <= 4096 else { return nil }
            guard buf.count >= head + 4 + size else { break }
            let all = [UInt8](buf.prefix(head + 4 + size)), mask = all[head..<head + 4]
            out.append((b[0] & 15, Data((0..<size).map { all[head + 4 + $0] ^ mask[head + $0 % 4] })))
            buf = Data(buf.dropFirst(head + 4 + size))
        }
        return out
    }
}
