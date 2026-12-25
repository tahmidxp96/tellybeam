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

/// What one viewer's own reports say about its connection and its player.
struct Health {
    enum Limit { case none, network, player, stalled }
    private(set) var level = 1, picture = 1
    private(set) var kbps = 0.0, limit = Limit.none, quick = false
    private(set) var seen = Date.distantPast
    var load = 0.0          // share of the time the connection is busy with the video
    private var shortAt = Date.distantPast
    private var waits = 0, rough = 0, goodSince: Date?, raised = Date.distantPast, lowered = Date.distantPast, holdoff = 60.0

    /// A report from smooth video, every 10 s.
    mutating func smooth(kbps k: Double, waits w: Int, dropped: Double, now: Date = Date()) {
        seen = now; quick = false
        if limit == .stalled { limit = .none }      // it plays again
        if k > 0 { kbps = k }
        let new = w >= waits ? w - waits : w
        waits = w
        rough = new > 0 ? rough + new : 0
        let need = Double(Quality.ladder[level].bitrate) / 1000
        if kbps > 0, kbps < need * 1.5 { lower(.network, now) }
        else if dropped > 0.1 { lower(.player, now) }
        else if rough >= 2 { lower(kbps > need * 4 ? .player : .network, now) }
        else if new == 0 {
            let up = level > 0 && load < 0.5 && (kbps == 0 ? level > 1 : kbps >= Double(Quality.ladder[level - 1].bitrate) / 1000 * 2.5)
            if steady(now, up) { level -= 1 }
        }
    }

    mutating func fellBehind(now: Date = Date()) {
        seen = now
        // Right after a step down, the delay still comes from before it.
        if now.timeIntervalSince(lowered) > 15 { lower(.network, now) }
    }
    /// Whether the connection has room for the full sound.
    var roomy: Bool { quick ? picture <= 1 : level <= 1 && load < 0.5 }
    /// The pieces of video take nearly as long to arrive as they play.
    mutating func overloaded(kbps k: Double, now: Date = Date()) {
        seen = now; kbps = k
        if now.timeIntervalSince(lowered) > 8 { lower(.network, now) }
    }
    /// The sound ran out on the TV: make room for it.
    mutating func soundShort(now: Date = Date()) {
        guard now.timeIntervalSince(shortAt) > 10 else { return }
        shortAt = now
        if quick { if picture < Quality.pictures.count - 1 { picture += 1 }; penalise(now); if picture > 2, limit != .stalled { limit = .network } }
        else if now.timeIntervalSince(lowered) > 8 { lower(.network, now) }
    }
    mutating func gaveUpOnVideo(now: Date = Date()) { seen = now; quick = true; limit = .stalled }
    mutating func smallScreen(now: Date = Date()) { seen = now; level = max(level, Quality.hd720) }

    /// Quick mode: average time for one picture to reach the viewer and be shown, over about 40 pictures.
    mutating func pictures(seconds t: Double, now: Date = Date()) {
        seen = now; quick = true
        if t > 0.11 {
            if picture < Quality.pictures.count - 1 { picture += 1 }
            penalise(now)
            if limit != .stalled, picture > 2 { limit = .network }
            if picture > 2 { level = max(level, 2) }        // smooth video would start too heavy
        } else if t < 0.055 { if steady(now, picture > 0) { picture -= 1 } } else { goodSince = nil }
    }
    mutating func stillWatching(now: Date = Date()) { seen = now; quick = true }

    private mutating func lower(_ why: Limit, _ now: Date) {
        var l = min(level + 1, Quality.ladder.count - 1)
        if why == .player { l = max(l, Quality.hd720) }
        else if kbps > 0 { while l < Quality.ladder.count - 1, Double(Quality.ladder[l].bitrate) / 1000 * 2 > kbps, kbps < Double(Quality.ladder[level].bitrate) / 1000 * 1.5 { l += 1 } }
        level = l; limit = why; rough = 0; lowered = now
        penalise(now)
    }

    /// A step up that did not last makes the next try wait longer, so the picture does not keep changing.
    private mutating func penalise(_ now: Date) {
        if now.timeIntervalSince(raised) < 60 { holdoff = min(holdoff * 2, 960) }
        goodSince = nil
    }

    private mutating func steady(_ now: Date, _ canRaise: Bool) -> Bool {
        guard let g = goodSince else { goodSince = now; return false }
        guard now.timeIntervalSince(g) >= holdoff else { return false }
        if canRaise { raised = now; goodSince = now; return true }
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
        case .player:
            return "This TV struggles with full quality, so the picture was lowered. Closing other apps on the TV, not on the Mac, can help."
        case .network:
            if let r, r.signal < -70 { return "The Mac's Wi-Fi signal is weak, so the picture was lowered. Move the Mac closer to the router." }
            if let r, r.slowBand { return "The Mac is on slower 2.4 GHz Wi-Fi, so the picture was lowered. Switch it to the router's 5 GHz network." }
            return "The connection to this TV is slow, so the picture was lowered. A network cable to the TV helps most. Moving it closer to the router helps too."
        }
    }
}
