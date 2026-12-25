// swiftc Sources/MouseWatch.swift tests/check_mouse.swift -parse-as-library -o /tmp/check && /tmp/check
import CoreGraphics
import Foundation
@main struct Check {
    static func main() {
        var bad = 0
        func expect(_ ok: Bool, _ what: String) { print(ok ? "ok  " : "FAIL", what); if !ok { bad += 1 } }
        typealias I = MouseWatch.Input
        func at(_ x: Double, inside: Bool = true, scrolls: UInt32 = 0, clicks: UInt32 = 0, keys: UInt32 = 0) -> I { I(place: CGPoint(x: x, y: 0), inside: inside, scrolls: scrolls, clicks: clicks, keys: keys) }
        /// Runs 30 looks a second and returns when the mode last changed.
        func run(_ w: inout MouseWatch, _ from: Double, _ to: Double, playing: Bool, _ f: (Double) -> I) -> Double? {
            var changed: Double?, k = 0.0
            while from + k / 30 < to { let t = from + k / 30; if w.update(t, f(t), playing: playing) { changed = t }; k += 1 }
            return changed
        }
        func resting(_ keys: UInt32 = 0) -> MouseWatch { var w = MouseWatch(); _ = run(&w, 0, 5, playing: true) { _ in at(0, keys: keys) }; return w }

        var w = MouseWatch()
        expect(run(&w, 0, 20, playing: false) { _ in at(0) } == nil && w.quick, "a still screen stays quick")
        let c = run(&w, 20, 21, playing: true) { _ in at(0) }
        expect(c != nil && !w.quick, "smooth once something plays and the mouse rests")
        w = MouseWatch(); let s = run(&w, 0, 8, playing: true) { _ in at(0) }
        expect(abs((s ?? 0) - 3) < 0.1, "waits 3 s: \(s ?? -1)")
        w = resting(); let q = run(&w, 5, 6, playing: true) { at(($0 - 5) * 400) }
        expect(w.quick && (q ?? 9) - 5 < 0.05, "quick within 50 ms of moving: \(Int(((q ?? 9) - 5) * 1000)) ms")
        w = resting(); _ = run(&w, 5, 8, playing: true) { at(sin($0 * 40)) }
        expect(!w.quick, "a trembling desk does not count")
        w = resting(); _ = run(&w, 5, 8, playing: true) { at(($0 - 5) * 400, inside: false) }
        expect(!w.quick, "moving on another screen does not count")
        _ = run(&w, 8, 9, playing: true) { at(2000 + ($0 - 8) * 400) }
        expect(w.quick, "moving onto the cast screen counts")
        w = resting(); _ = run(&w, 5, 6, playing: true) { _ in at(0, scrolls: 4) }
        expect(w.quick, "scrolling counts")
        w = resting(); _ = run(&w, 5, 9, playing: true) { _ in at(0, keys: 1) }
        expect(!w.quick, "one key (pause) does not count")
        w = resting(); _ = run(&w, 5, 8, playing: true) { at(0, keys: UInt32(($0 - 5) * 5)) }
        expect(w.quick, "typing counts")
        w = resting(); _ = run(&w, 5, 6, playing: true) { at(($0 - 5) * 400) }; let again = run(&w, 6, 14, playing: true) { _ in at(400) }
        expect((again ?? 0) > 11, "waits longer after a switch that came too early: \((again ?? 0) - 6) s")
        exit(bad == 0 ? 0 : 1)
    }
}
