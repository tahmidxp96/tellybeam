// swiftc -O -parse-as-library Sources/Pointer.swift tests/check_pointer.swift -o /tmp/check_pointer && /tmp/check_pointer
import AppKit
@main struct Check {
    static func main() {
        var bad = 0
        func ok(_ n: String, _ c: Bool) { print(c ? "ok  " : "BAD ", n); if !c { bad += 1 } }
        typealias V = PointerFeed.View
        let mac = CGRect(x: 0, y: 0, width: 1470, height: 956), second = CGRect(x: 1470, y: -124, width: 1920, height: 1080)
        let f = V.fit(mac, width: 1920, height: 1080), px = CGRect(x: 130, y: 0, width: 1661, height: 1080)
        ok("Mac screen sits in the middle", abs(f.minX - 129.7) < 0.2 && f.minY == 0 && abs(f.width - 1660.7) < 0.2)
        ok("area in pixels", V.area(px, 2, width: 1920, height: 1080) == px)
        ok("area in points", V.area(CGRect(x: 65, y: 0, width: 830.5, height: 540), 2, width: 1920, height: 1080) == px)
        ok("nonsense is refused", V.area(CGRect(x: 0, y: 0, width: 700, height: 300), 2, width: 1920, height: 1080) == nil)
        let v = V(screen: mac, picture: f), w = V(screen: second, picture: V.fit(second, width: 1920, height: 1080))
        let mid = PointerFeed.place(CGPoint(x: 735, y: 478), v)
        ok("middle stays the middle", mid.map { abs($0.x - 960 * 16) < 2 && abs($0.y - 540 * 16) < 2 } == true)
        ok("second screen, above the first", PointerFeed.place(CGPoint(x: 1480, y: -114), w).map { $0.x == 160 && $0.y == 160 } == true)
        ok("hidden on the other screen", PointerFeed.place(CGPoint(x: 100, y: 100), w) == nil && PointerFeed.place(CGPoint(x: 1480, y: 0), v) == nil)
        exit(bad == 0 ? 0 : 1)
    }
}
