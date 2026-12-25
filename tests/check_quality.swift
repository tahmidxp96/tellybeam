import Foundation
// swiftc -O -parse-as-library Sources/Quality.swift tests/check_quality.swift -o /tmp/q && /tmp/q     How the picture size is chosen, on a pretend clock.
@main struct Check { static func main() {
    var bad = 0
    func ok(_ n: String, _ x: Bool, _ y: Any = "") { print(x ? "ok  " : "BAD ", n, y); if !x { bad += 1 } }
    let t0 = Date(timeIntervalSince1970: 1_000_000)
    func t(_ s: Double) -> Date { t0.addingTimeInterval(s) }
    /// Reports every 10 s until `end`; returns when level `goal` was reached.
    func run(_ h: inout Health, _ from: Double, _ to: Double, kbps: Double, load: Double = 0.1, dropped: (Int) -> Double = { _ in 0 }, goal: Int = 0) -> Double? {
        var s = from, hit: Double?
        while s <= to { h.load = load; h.smooth(kbps: kbps, waits: 0, dropped: dropped(h.level), now: t(s)); if hit == nil, h.level <= goal { hit = s - from }; s += 10 }
        return hit
    }
    var h = Health(); ok("a fast line reaches the top", (run(&h, 0, 60, kbps: 40000) ?? 99) <= 30, h.level)
    h = Health(); h.load = 0.9; h.overloaded(kbps: 900, now: t(0)); let low = h.level
    ok("a slow line goes to the bottom at once", low == 5, low)
    ok("and straight back up when it recovers", (run(&h, 10, 120, kbps: 40000) ?? 999) <= 40)
    h = Health(); _ = run(&h, 0, 600, kbps: 8000); ok("8 Mbps settles at 1080p, 4 Mbps", h.level == 2, h.level)
    h = Health(); _ = run(&h, 0, 60, kbps: 40000); for s in 0..<3 { h.soundShort(now: t(70 + Double(s) * 11)) }
    ok("three sound gaps on a fast line change nothing", h.level == 0, h.level)
    for s in 0..<20 { h.soundShort(now: t(110 + Double(s) * 11)) }; ok("many never cost the size", h.level <= 2, h.level)
    h = Health(); h.load = 0.7; h.soundShort(now: t(0)); ok("a sound gap on a busy line lowers it", h.level == 2, h.level)
    h = Health(); _ = run(&h, 0, 60, kbps: 40000); for s in 0..<30 { h.pictures(seconds: 0.2, now: t(70 + Double(s))) }
    ok("slow quick pictures on a fast line keep the video", h.level == 0, h.level)
    // A player that drops pictures at 1080p.
    h = Health(); var tries = 0, was = 1, above = 0
    for i in 0..<360 { h.load = 0.1; h.smooth(kbps: 40000, waits: 0, dropped: h.level < 3 ? 0.3 : 0, now: t(Double(i) * 10)); if h.level < 3, was >= 3 { tries += 1 }; if h.level < 3 { above += 1 }; was = h.level }
    ok("a TV too slow for 1080p tries it a few times an hour", (2...8).contains(tries), "\(tries) tries, \(above * 10) s")
    h = Health(); h.screen(width: 800, now: t(0)); _ = run(&h, 0, 600, kbps: 40000); ok("a small screen stays at 720p", h.level == 3, h.level)
    h.screen(width: 1920, now: t(700)); ok("a large one may go on", run(&h, 700, 760, kbps: 40000) != nil)
    h = Health(); h.overloaded(kbps: 900, now: t(0)); for s in 1...3 { h.smooth(kbps: 40000, waits: 0, dropped: 0, now: t(Double(s))) }
    h.starting(now: t(40)); ok("a new start uses the best size at once", h.level == 0, h.level)
    var changes = 0; h = Health(); was = 1
    for i in 0..<360 { let k = i % 2 == 0 ? 16000.0 : 24000; h.load = 0.2; h.smooth(kbps: k, waits: 0, dropped: 0, now: t(Double(i) * 10)); if h.level != was { changes += 1 }; was = h.level }
    ok("an uneven line does not flip", changes <= 2, changes)
    // The user's TV box: 41% lost at every size. And quick pictures that take 170 ms, large or small.
    h = Health(); var at: [Int] = []; for i in 0..<180 { h.load = 0.1; h.smooth(kbps: 60000, waits: 0, dropped: 0.41, covered: true, now: t(Double(i) * 10)); at.append(h.level) }
    ok("pictures lost at any size do not cost the size", at.suffix(170).allSatisfy { $0 <= 1 } && at.last == 0, at.prefix(12)); ok("and the person hears about the panel", h.limit == .panel)
    h.smooth(kbps: 60000, waits: 0, dropped: 0.01, now: t(1800)); ok("which ends when it is closed", h.limit == .none)
    for i in 0..<4 { h.smooth(kbps: 60000, waits: 0, dropped: 0.3, now: t(1810 + Double(i) * 10)); if i == 0 { ok("later loss is tried again", h.level == 3, h.level) } }
    h = Health(); var p: [Int] = []; for i in 0..<20 { h.pictures(seconds: 0.17, now: t(Double(i) * 5)); p.append(h.picture) }
    ok("waiting does not cost sharp pictures", p.suffix(17).allSatisfy { $0 == 1 }, p)
    h = Health(); for i in 0..<6 { h.pictures(seconds: [0.3, 0.2, 0.13, 0.09, 0.06][min(h.picture, 4)], now: t(Double(i) * 5)) }; ok("a slow line still gets smaller ones", h.picture == 3, h.picture)
    if CommandLine.arguments.count > 1 { replay(CommandLine.arguments[1], CommandLine.arguments[2]) }
    print(bad == 0 ? "all quality checks ok" : "\(bad) BAD"); exit(bad == 0 ? 0 : 1)
}
    /// One viewer's lines from a real log: how long it would have spent on each step.
    static func replay(_ file: String, _ ip: String) {
        var h = Health(), clock = 0.0, spent = [Int](repeating: 0, count: 6), last = -1.0
        h.load = 0.1
        for l in (try! String(contentsOfFile: file, encoding: .utf8)).split(separator: "\n") where l.contains(ip) {
            let w = l.split(separator: " "), d = { (n: String) in w.firstIndex(of: Substring(n)).flatMap { Double(w[$0 + 1]) } }, now = Date(timeIntervalSince1970: 1e6 + clock)
            if l.contains(": way "), let at = d("at") {
                if last >= 0, at > last, at - last < 60 { clock += at - last } else { clock += 10 }
                last = at; h.load = 0.1; h.smooth(kbps: d("kbps") ?? 0, waits: Int(d("waits") ?? 0), dropped: 0, now: Date(timeIntervalSince1970: 1e6 + clock)); spent[h.level] += 1
            } else if l.contains("sound short") { h.soundShort(now: now) } else if l.contains("catching up") { h.fellBehind(now: now) }
        }
        print("replay, reports on each step (1080p 10, 6, 4 | 720p 2.5, 1.5 | 540p):", spent)
    }
}
