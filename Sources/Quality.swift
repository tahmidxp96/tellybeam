import CoreWLAN
import Foundation

struct Quality: Equatable {
    var width: Int, height: Int, bitrate: Int, keySeconds: Double, fps = 30

    /// Best first. Everything stays H.264, the one format every TV browser plays.
    static let ladder = [
        Quality(width: 1920, height: 1080, bitrate: 10_000_000, keySeconds: 8 / 30),
        Quality(width: 1920, height: 1080, bitrate: 6_000_000, keySeconds: 8 / 30),
        Quality(width: 1920, height: 1080, bitrate: 4_000_000, keySeconds: 12 / 30),
        Quality(width: 1280, height: 720, bitrate: 2_500_000, keySeconds: 12 / 30),
        Quality(width: 1280, height: 720, bitrate: 1_500_000, keySeconds: 16 / 30),
        Quality(width: 960, height: 540, bitrate: 900_000, keySeconds: 24 / 30),
    ]
    static let hd720 = 3

    /// With little to send, a mostly still screen keeps its sharp text and gives up smoothness; moving video does the opposite.
    static func at(_ level: Int, still: Bool) -> Quality {
        var q = ladder[level]
        guard still, level >= hd720 else { return q }
        if level < ladder.count - 1 { (q.width, q.height) = (1920, 1080) } else { (q.width, q.height) = (1280, 720) }
        q.fps = 15; q.keySeconds = 0.8
        return q
    }
    /// Quick mode: picture width and JPEG quality while things move, best first.
    static let pictures: [(width: Int, quality: Double)] = [(1600, 0.6), (1280, 0.6), (1280, 0.42), (960, 0.42), (640, 0.4)]
    /// Sent once the screen stops changing, for sharp text.
    static func sharp(_ level: Int) -> (width: Int, quality: Double) { level < 3 ? (1920, 0.85) : (1280, 0.7) }

    var text: String { "\(height)p, \(fps) pictures a second, at up to \(String(format: "%g", Double(bitrate) / 1e6)) Mbps" }
}

/// What one viewer's own reports say about its connection and its player, and the best picture that both can take.
/// Smooth video always aims for the top of the ladder: a step is only left out while there is a measured reason for it.
struct Health {
    enum Limit { case none, network, player, stalled, panel }      // panel: pictures get lost while something lies over the video, whatever its size
    private(set) var level = 1, picture = 1
    private(set) var kbps = 0.0, limit = Limit.none, quick = false
    private(set) var seen = Date.distantPast
    var load = 0.0          // share of the time the connection is busy with the video

    // Smooth video.
    private struct Block { var until: Date, wait: Double, kbps: Double, player: Bool }
    private var speeds: [Double] = [], blocks: [Int: Block] = [:]
    private var waits = 0, rough = 0, cleanSince: Date?, raised = Date.distantPast, lowered = Date.distantPast
    private var strikes: [Date] = []
    // Lowering has to help. If it does not, the step goes back up and that reason counts for nothing for a while.
    private struct Trial { var level: Int, dropped: Double, reports = 0 }
    private var trial: Trial?, freeDrop = 0.0, freeUntil = Date.distantPast
    private var slow = 0.0, slowUntil = Date.distantPast, before: (picture: Int, seconds: Double)?
    private(set) var said = ""      // the last thing learned, for the log
    mutating func takeSaid() -> String? { defer { said = "" }; return said.isEmpty ? nil : said }
    // Quick pictures climb on their own: trouble there says nothing about the video.
    private var goodSince: Date?, pictureRaised = Date.distantPast, holdoff = 60.0, shortAt = Date.distantPast

    private func need(_ l: Int) -> Double { Double(Quality.ladder[l].bitrate) / 1000 }
    /// The slower of the last two measurements, so that one lucky moment does not count.
    private var sure: Double { speeds.min() ?? 0 }
    /// Whether the connection could be the reason for trouble. An unmeasured one could.
    private var weak: Bool { load >= 0.5 || (kbps > 0 ? min(kbps, sure) < need(level) * 3 : load == 0) }

    /// A report from smooth video, every 10 s. `dropped` is the share of pictures lost since the last one.
    mutating func smooth(kbps k: Double, waits w: Int, dropped lost: Double, covered: Bool = false, now: Date = Date()) {
        seen = now; quick = false
        if limit == .stalled { limit = .none }      // it plays again
        let before = speeds.last
        if k > 0 { kbps = k; speeds = speeds.suffix(1) + [k] }
        let new = w >= waits ? w - waits : w
        waits = w
        rough = new > 0 ? rough + new : 0
        // Did the smaller picture help this TV? The first report is still half about the old size.
        if var t = trial {
            t.reports += 1; trial = t
            if t.reports >= 2 {
                trial = nil
                if lost > t.dropped * 0.6, lost > 0.1 {
                    freeDrop = lost; freeUntil = now.addingTimeInterval(1800)
                    for (l, b) in blocks where b.player && b.until != .distantFuture { blocks[l] = nil }
                    level = min(level, t.level); limit = covered ? .panel : .none; raised = now; cleanSince = nil
                    said = String(format: "loses %.0f%% of the pictures at any size, so the size goes back up", lost * 100)
                    return
                }
            }
        }
        if freeDrop > 0, lost < 0.05 || now > freeUntil { freeDrop = 0; if limit == .panel { limit = .none } }
        let dropped = freeDrop > 0 && lost < freeDrop + 0.15 || trial != nil ? 0 : lost
        // One slow piece can be chance; two reports in a row, or less than the video needs, are not.
        if k > 0, k < need(level) || (k < need(level) * 1.5 && (before ?? k) < need(level) * 1.5) { lower(.network, now) }
        else if dropped > 0.1 { let from = level; lower(.player, now); if level > from { trial = Trial(level: from, dropped: dropped) } }
        else if rough >= 2 { lower(kbps > need(level) * 4 ? .player : .network, now) }
        else if new > 0 { cleanSince = nil }
        else {
            if now.timeIntervalSince(raised) > 300 { blocks[level] = nil }      // it held: forget the old failures
            if cleanSince == nil { cleanSince = now }
            if now.timeIntervalSince(cleanSince!) >= 9, now.timeIntervalSince(max(raised, lowered)) >= 19 {
                // The connection just got much better: one more report allows one big step instead of two changes.
                if speeds.count == 2, sure < need(0) * 2, speeds[1] > speeds[0] * 3 { return }
                climb(now)
            }
        }
    }

    /// Smooth video is about to start: the one moment when a new size costs nothing.
    mutating func starting(now: Date = Date()) {
        waits = 0; rough = 0; cleanSince = nil
        if sure > 0, now.timeIntervalSince(lowered) >= 19 { climb(now) }
    }

    /// Goes straight to the best step the connection has room for, not one step at a time.
    private mutating func climb(_ now: Date) {
        guard level > 0 else { if limit != .panel { limit = .none }; return }
        guard load < 0.5 else { return }
        func open(_ l: Int) -> Bool {
            guard let b = blocks[l] else { return true }
            return now >= b.until || (!b.player && b.kbps > 0 && sure > b.kbps * 2)      // a connection that got much better need not wait
        }
        // Small pieces cannot be timed; then only a nearly idle connection allows the next step.
        let best = sure > 0 ? (0..<level).first { open($0) && need($0) * 2 <= sure } : load < 0.3 && open(level - 1) ? level - 1 : nil
        if let best { level = best; raised = now; cleanSince = nil; strikes = [] }
        if level == 0, limit != .panel { limit = .none }
    }

    mutating func fellBehind(now: Date = Date()) { seen = now; trouble(now, after: 15) }
    /// Whether the connection has room for the full sound.
    var roomy: Bool { quick ? picture <= 1 : level <= 1 && load < 0.5 }
    /// The pieces of video take nearly as long to arrive as they play.
    mutating func overloaded(kbps k: Double, now: Date = Date()) {
        seen = now; kbps = k; speeds = [k]
        if now.timeIntervalSince(lowered) > 8 { lower(.network, now) }
    }
    /// The sound ran out on the TV: make room for it.
    mutating func soundShort(now: Date = Date()) {
        guard now.timeIntervalSince(shortAt) > 10 else { return }
        shortAt = now
        if quick { if picture < Quality.pictures.count - 1 { picture += 1 }; penalise(now); if picture > 2, limit != .stalled { limit = .network } }
        else { trouble(now, after: 8) }
    }
    /// Sound gaps and falling behind also come from starting up or changing modes. They lower the picture only if the connection is tight;
    /// on a fast one it takes several in a minute, and even then the size stays.
    private mutating func trouble(_ now: Date, after pause: Double) {
        guard now.timeIntervalSince(lowered) > pause else { return }
        if weak { return lower(.network, now) }
        cleanSince = nil
        strikes = strikes.filter { now.timeIntervalSince($0) < 60 } + [now]
        if strikes.count >= 4 { strikes = []; if level < Quality.hd720 - 1 { lower(.network, now, to: level + 1) } }
    }
    mutating func gaveUpOnVideo(now: Date = Date()) { seen = now; quick = true; limit = .stalled }
/// A page smaller than 1200 pixels cannot show more than 720p.
    mutating func screen(width: Int, now: Date = Date()) {
        if width < 1200 {
            seen = now; level = max(level, Quality.hd720)
            for l in 0..<Quality.hd720 { blocks[l] = Block(until: .distantFuture, wait: 0, kbps: 0, player: true) }
        } else { for (l, b) in blocks where b.until == .distantFuture { blocks[l] = nil } }
    }

    /// Quick mode: average time for one picture to reach the viewer and be shown, over about 40 pictures.
    mutating func pictures(seconds t: Double, now: Date = Date()) {
        seen = now; quick = true
        if let b = before {
            before = nil
            if picture == b.picture + 1, t > b.seconds * 0.85 {       // smaller pictures are not faster: the time goes elsewhere
                picture = b.picture; slow = max(t, b.seconds); slowUntil = now.addingTimeInterval(600); goodSince = nil
                said = String(format: "smaller pictures are not faster (%.0f and %.0f ms), so they stay sharp", b.seconds * 1000, t * 1000)
                return
            }
        }
        if t > 0.11, now < slowUntil, t < slow * 1.4 { goodSince = nil; return }
        if t > 0.11 {
            if picture < Quality.pictures.count - 1 { before = (picture, t); picture += 1 }
            penalise(now)
            if limit != .stalled, picture > 2 { limit = .network }
            // Slow pictures can also mean a slow TV, so a connection that was measured fast keeps its video.
            if picture > 2, sure < need(level) * 2 { level = max(level, 2) }
        } else if t < 0.055 { if steady(now, picture > 0) { picture -= 1 } } else { goodSince = nil }
    }
    /// Whether smaller pictures get here sooner, as far as is known.
    func sizeMatters(now: Date = Date()) -> Bool { now >= slowUntil }
    mutating func stillWatching(now: Date = Date()) { seen = now; quick = true }

    private mutating func lower(_ why: Limit, _ now: Date, to fixed: Int? = nil) {
        var l = min(level + 1, Quality.ladder.count - 1)
        if let fixed { l = fixed }
        else if why == .player { l = max(l, Quality.hd720) }
        else if kbps > 0 { while l < Quality.ladder.count - 1, need(l) * 2 > kbps, kbps < need(level) * 1.5 { l += 1 } }
        trial = nil
        // A step that failed soon after it was tried waits longer each time, so the picture does not keep changing.
        let quickly = now.timeIntervalSince(raised) < 60, first = why == .player ? 120.0 : 30
        for x in 0..<l where x <= level || why == .player {
            if let b = blocks[x], b.until == .distantFuture { continue }
            let wait = quickly ? min((blocks[x]?.wait ?? first / 2) * 2, 960) : first
            blocks[x] = Block(until: now.addingTimeInterval(wait), wait: wait, kbps: kbps, player: why == .player)
        }
        level = l; limit = why; rough = 0; lowered = now; cleanSince = nil
    }

    private mutating func penalise(_ now: Date) {
        if now.timeIntervalSince(pictureRaised) < 60 { holdoff = min(holdoff * 2, 960) }
        goodSince = nil
    }

    private mutating func steady(_ now: Date, _ canRaise: Bool) -> Bool {
        guard let g = goodSince else { goodSince = now; return false }
        guard now.timeIntervalSince(g) >= holdoff else { return false }
        if canRaise { pictureRaised = now; goodSince = now; return true }
        if limit != .stalled, level <= 1, picture <= 1 { limit = .none }
        return false
    }
}

enum Advice {
    struct Radio { var signal: Int, slowBand: Bool }

    /// The Mac's own Wi-Fi, or nil when it is off.
    static func radio() -> Radio? {
        guard let i = CWWiFiClient.shared().interface(), i.powerOn(), i.rssiValue() != 0 else { return nil }
        return Radio(signal: i.rssiValue(), slowBand: i.wlanChannel()?.channelBand == .band2GHz)
    }

    /// One thing the person can do for a better picture, or nothing when all is well.
    static func tip(_ h: Health, _ r: Radio?) -> String {
        switch h.limit {
        case .none: return ""
        case .stalled:
            return "Smooth video could not start on this TV, so it shows Quick mode. Restarting the TV or TV box often helps. Then choose Auto or Smooth video again."
        case .panel:
            return "This TV loses pictures at any size, and Developer info is open. Turning it off in the TV's menu may help."
        case .player:
            return "This TV struggles with full quality, so the picture was lowered. Closing other apps on the TV, not on the Mac, can help."
        case .network:
            if let r, r.signal < -70 { return "The Mac's Wi-Fi signal is weak, so the picture was lowered. Move the Mac closer to the router." }
            if let r, r.slowBand { return "The Mac is on slower 2.4 GHz Wi-Fi, so the picture was lowered. Switch it to the router's 5 GHz network." }
            return "The connection to this TV is slow, so the picture was lowered. A network cable to the TV helps most. Moving it closer to the router helps too."
        }
    }
}
