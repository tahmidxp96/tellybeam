import CoreGraphics
import Foundation

/// Auto mode: is the person using the screen that is on the TV, or watching it?
/// Any use switches to quick at once. Smooth waits for a pause, and only comes when something is playing:
/// a still screen is already sharp in quick mode.
struct MouseWatch {
    struct Input { var place: CGPoint, inside: Bool, scrolls: UInt32, clicks: UInt32, keys: UInt32 }
    private(set) var quick = true
    private(set) var pause = 3.0        // seconds without use before going smooth; longer when that turned out too early
    private var last: Input?, anchorAt = 0.0, usedAt = 0.0, smoothAt = -100.0, keysAt = 0.0, keysFrom: UInt32 = 0

    /// Returns true when the mode changes.
    mutating func update(_ now: Double, _ i: Input, playing: Bool) -> Bool {
        guard var l = last else { last = i; anchorAt = now; usedAt = now; keysAt = now; keysFrom = i.keys; return false }
        var used = false
        if hypot(i.place.x - l.place.x, i.place.y - l.place.y) >= 4 {       // less can be a bump of the desk
            used = i.inside; l.place = i.place; anchorAt = now
        } else if now - anchorAt > 0.5 { l.place = i.place; anchorAt = now }
        if i.inside, i.scrolls != l.scrolls || i.clicks != l.clicks { used = true }
        // Typing counts, a single key does not: it may just pause a film.
        if now - keysAt > 2 { keysAt = now; keysFrom = i.keys }
        if i.inside, i.keys &- keysFrom >= 3 { used = true }
        (l.scrolls, l.clicks, l.keys, l.inside) = (i.scrolls, i.clicks, i.keys, i.inside)
        last = l
        if used {
            usedAt = now
            guard !quick else { return false }
            pause = now - smoothAt < 8 ? min(pause * 2, 10) : 3
            quick = true
            return true
        }
        guard quick, playing, now - usedAt >= pause else { return false }
        quick = false; smoothAt = now
        return true
    }

    /// Reads the real mouse and keyboard counters. It learns that keys were pressed, never which ones.
    static func read(_ display: CGDirectDisplayID) -> Input {
        func n(_ t: CGEventType) -> UInt32 { CGEventSource.counterForEventType(.hidSystemState, eventType: t) }
        let p = CGEvent(source: nil)?.location ?? .zero
        return Input(place: p, inside: CGDisplayBounds(display).contains(p), scrolls: n(.scrollWheel),
                     clicks: n(.leftMouseDown) &+ n(.rightMouseDown), keys: n(.keyDown))
    }

    /// For tests: 5 s of movement, then 19 s of rest.
    static func demo(_ now: Double) -> Input {
        let t = now.truncatingRemainder(dividingBy: 24)
        return Input(place: CGPoint(x: t < 5 ? 400 + 300 * sin(t * 3) : 400, y: 300), inside: true, scrolls: 0, clicks: 0, keys: 0)
    }
}
