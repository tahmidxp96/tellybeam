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
        for (name, see) in panels {
            func off(_ level: Double) -> Double {       // average error in lightness steps (L*), against the front, black glow aside
                func l(_ y: Double) -> Double { y > 0.008856 ? 116 * cbrt(y) - 16 : 903.3 * y }
                return (1..<51).map { let v = Double($0) / 51, y = (see(pow(v, exp2(level))) - see(0)) / (see(1) - see(0)); return abs(l(max(0, y)) - l(pow(v, 2.2))) }.reduce(0, +) / 50 }
            // Picks the better picture, and cannot tell them apart when they are close.
            var m = AngleMatch(), got: Double?, n = 0
            while got == nil && n < 20 { let p = m.pictures.map(off); got = m.pick(abs(p[0] - p[1]) < 0.4 ? 0 : p[0] < p[1] ? 1 : 2); n += 1 }
            let raw = off(0), new = off(got ?? 9)
            ok("\(name): level \(got ?? 9) after \(n) choices", n <= 6 && (name == "front" ? got == 0 : new < raw * 0.5), String(format: "error without %.1f, chosen %.1f", raw, new))
        }
        for always in 0...2 { var m = AngleMatch(), got: Double?, n = 0; while got == nil && n < 20 { got = m.pick(always); n += 1 }; ok("always \(always) ends", n <= 6 && ViewingAngle.range.contains(got ?? 9), "\(got ?? 9) after \(n)") }
        let kept = try! JSONDecoder().decode(ViewingAngle.self, from: Data(#"{"on":true,"seat":[38,60,95,150,205],"amount":1}"#.utf8))
        ok("a match from 2.13 is kept", kept.active && kept.tuned && abs(kept.level - 0.65) < 0.1, kept.level)
        let round = ViewingAngle(on: true, tuned: true, level: 0.4, side: -1, height: 1)
        ok("saved and read again", (try? JSONDecoder().decode(ViewingAngle.self, from: JSONEncoder().encode(round))) == round)
        let left = ViewingAngle(on: true, tuned: true, level: 0.6, side: -1), low = ViewingAngle(on: true, tuned: true, level: 0.6, height: -1)
        ok("the far edge gets more", left.level(1, 0.5) > left.level(0, 0.5) && low.level(0.5, 0) > low.level(0.5, 1))
        let tilted = f.apply(left, to: gray(110, 128, 128))!
        ok("also in the picture", at(tilted, 1900, 540).y < at(tilted, 960, 540).y - 3 && at(tilted, 20, 540).y > at(tilted, 960, 540).y + 3, [at(tilted, 20, 540).y, at(tilted, 960, 540).y, at(tilted, 1900, 540).y])
        let a = ViewingAngle(on: true, tuned: true, level: 0.6)
        func see(_ y: UInt8, _ cb: UInt8 = 128, _ cr: UInt8 = 128) -> CVPixelBuffer { f.apply(a, to: gray(y, cb, cr))! }
        let g = at(see(UInt8(16 + 186 * 219 / 255)), 960, 540)
        ok("a gray comes out as worked out", abs(Double(g.y) - (16 + 219 * pow(186.0 / 255, exp2(0.6)))) <= 1.5 && g.cb == 128 && g.cr == 128, g)
        ok("black and white stay", at(see(16), 960, 540).y == 16 && at(see(235), 960, 540).y == 235)
        func sat(_ p: (y: Int, cb: Int, cr: Int)) -> Double { Double(p.cr - 128) / Double(p.y - 16) }
        ok("washed-out colors get richer", sat(at(see(110, 118, 150), 960, 540)) > sat((110, 118, 150)) * 1.1, at(see(110, 118, 150), 960, 540))
        ok("the copy gives the same picture", { let x = at(see(90, 120, 140), 500, 500); f.forceCopy = true; let y = at(see(90, 120, 140), 500, 500); f.forceCopy = false; return x == y }())
        let mid = gray(110, 128, 128)
        let t = Date(); for _ in 0..<120 { _ = f.apply(a, to: mid) }
        let ms = -t.timeIntervalSinceNow / 120 * 1000
        ok("fast enough for 60 pictures a second", ms < 5, String(format: "%.2f ms each", ms))
        exit(bad == 0 ? 0 : 1)
    }
}
