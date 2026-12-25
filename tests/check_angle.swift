// swiftc Sources/Angle.swift tests/check_angle.swift -parse-as-library -o /tmp/check && /tmp/check
import CoreVideo
import Foundation

@main struct Check {
    static func gray(_ y: UInt8, _ cb: UInt8, _ cr: UInt8) -> CVPixelBuffer {
        var pb: CVPixelBuffer!
        CVPixelBufferCreate(nil, 1920, 1080, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, [kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &pb)
        CVPixelBufferLockBaseAddress(pb, [])
        memset(CVPixelBufferGetBaseAddressOfPlane(pb, 0)!, Int32(y), CVPixelBufferGetBytesPerRowOfPlane(pb, 0) * 1080)
        let c = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self)
        for i in 0..<CVPixelBufferGetBytesPerRowOfPlane(pb, 1) * 540 { c[i] = i % 2 == 0 ? cb : cr }
        CVPixelBufferUnlockBaseAddress(pb, [])
        return pb
    }
    static func at(_ pb: CVPixelBuffer, _ x: Int, _ y: Int) -> (y: Int, cb: Int, cr: Int) {
        CVPixelBufferLockBaseAddress(pb, .readOnly); defer { CVPixelBufferUnlockBaseAddress(pb, .readOnly) }
        let l = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!.assumingMemoryBound(to: UInt8.self), c = CVPixelBufferGetBaseAddressOfPlane(pb, 1)!.assumingMemoryBound(to: UInt8.self)
        let i = y / 2 * CVPixelBufferGetBytesPerRowOfPlane(pb, 1) + x / 2 * 2
        return (Int(l[y * CVPixelBufferGetBytesPerRowOfPlane(pb, 0) + x]), Int(c[i]), Int(c[i + 1]))
    }
    static func main() {
        var bad = 0
        func ok(_ n: String, _ c: Bool, _ x: Any = "") { print(c ? "ok  " : "FAIL", n, x); if !c { bad += 1 } }
        guard let f = AngleFilter() else { print("FAIL no graphics"); exit(1) }
        // Panels as seen from the side, light against sent value, 0 to 1. The middle grays come out too bright, black glows a little.
        let panels: [(String, (Double) -> Double)] = [
            ("mild", { 0.002 + 0.998 * pow($0, 1.9) }),
            ("VA at an angle", { let v = $0; return 0.01 + 0.99 * (0.55 * pow(v, 2.2) + 0.45 * pow(v, 0.95)) }),
            ("strong VA", { let v = $0; return 0.02 + 0.98 * (0.35 * pow(v, 2.2) + 0.65 * pow(v, 0.85)) }),
            ("front", { pow($0, 2.2) })]
        func step(_ x: Double) -> Double { let n = x * 255; return ((n / 2).rounded() * 2) / 255 }      // the remote moves in steps of 2
        for (name, see) in panels {
            func same(_ light: Double) -> Double { var a = 0.0, b = 1.0; for _ in 0..<40 { let m = (a + b) / 2; if see(m) < light { a = m } else { b = m } }; return step(a) }
            let half = same((see(0) + see(1)) / 2), quarter = same((see(0) + see(half)) / 2), eighth = same((see(0) + see(quarter)) / 2), least = same((see(0) + see(eighth)) / 2), most = same((see(half) + see(1)) / 2)
            let seat = [least, eighth, quarter, half, most].map { $0 * 255 }
            let c = ViewingAngle(on: true, seat: seat).curve
            func bend(_ v: Double) -> Double { let x = v * 32, i = min(31, Int(x)); return Double(c[i]) + Double(c[i + 1] - c[i]) * (x - Double(i)) }
            func old(_ v: Double) -> Double { v == 0 ? 0 : pow(v, 1.81) }       // 2.7: VA, 60 degrees, Strong
            func off(_ f: (Double) -> Double) -> Double {       // average error in lightness steps (L*), against the front, black glow aside
                func l(_ y: Double) -> Double { y > 0.008856 ? 116 * cbrt(y) - 16 : 903.3 * y }
                return (1..<51).map { let v = Double($0) / 51, y = (see(f(v)) - see(0)) / (see(1) - see(0)); return abs(l(max(0, y)) - l(pow(v, 2.2))) }.reduce(0, +) / 50 }
            let raw = off { $0 }, new = off(bend), was = off(old)
            ok("\(name): seat \(seat.map { Int($0.rounded()) })", ViewingAngle.valid(seat) && (name == "front" ? new < 1 : new < raw * 0.35), String(format: "error without %.1f, 2.7 %.1f, matched %.1f", raw, was, new))
            ok("  never turns back", zip(c, c.dropFirst()).allSatisfy { $0 < $1 } && c[0] == 0 && c[32] == 1)
        }
        ok("nonsense is refused", !ViewingAngle.valid([72, 99, 90, 186, 224]) && !ViewingAngle.valid([1, 2, 3, 4, 5]) && !ViewingAngle.valid([99, 136]))
        let a = ViewingAngle(on: true, seat: [38, 60, 95, 150, 205])
        func see(_ y: UInt8, _ cb: UInt8 = 128, _ cr: UInt8 = 128) -> CVPixelBuffer { f.apply(a, to: gray(y, cb, cr))! }
        let g = at(see(UInt8(16 + 186 * 219 / 255)), 960, 540)
        ok("a marked gray comes out as matched", abs(g.y - (16 + 150 * 219 / 255)) <= 1 && g.cb == 128 && g.cr == 128, g)
        ok("black and white stay", at(see(16), 960, 540).y == 16 && at(see(235), 960, 540).y == 235)
        func sat(_ p: (y: Int, cb: Int, cr: Int)) -> Double { Double(p.cr - 128) / Double(p.y - 16) }
        ok("washed-out colors get richer", sat(at(see(110, 118, 150), 960, 540)) > sat((110, 118, 150)) * 1.1, at(see(110, 118, 150), 960, 540))
        ok("the copy gives the same picture", { let x = at(see(90, 120, 140), 500, 500); f.forceCopy = true; let y = at(see(90, 120, 140), 500, 500); f.forceCopy = false; return x == y }())
        let half = ViewingAngle(on: true, seat: a.seat, amount: 0.5).curve, full = a.curve
        ok("half is in between", (1..<32).allSatisfy { half[$0] > full[$0] && half[$0] < Float($0) / 32 })
        let mid = gray(110, 128, 128)
        let t = Date(); for _ in 0..<120 { _ = f.apply(a, to: mid) }
        let ms = -t.timeIntervalSinceNow / 120 * 1000
        ok("fast enough for 60 pictures a second", ms < 5, String(format: "%.2f ms each", ms))
        exit(bad == 0 ? 0 : 1)
    }
}
