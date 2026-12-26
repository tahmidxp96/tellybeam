import CoreImage
import Foundation
import ImageIO
import Network
import UniformTypeIdentifiers

/// Shows the screen on a web page, for anything with a browser on the same network.
final class BrowserSession: CastSession {
    var onEnded: ((String) -> Void)?
    private(set) var url = ""
    private let settings: StreamSettings, pipeline: Pipeline
    private let q = DispatchQueue(label: "cast.web", qos: .userInteractive)
    private let jpegQ = DispatchQueue(label: "cast.jpeg", qos: .userInitiated)
    private let ci = CIContext()
    /// Typed on the page of a new TV, it does the same as Allow on the Mac.
    var shownCode: String { settings.pageCode ? code : "" }
    private let code = String(format: "%04d", Int.random(in: 0...9999))
    private var listener: NWListener?
    private var viewers: [ObjectIdentifier: Viewer] = [:]
    // The viewer asks for each piece, so a slow one skips ahead instead of falling further behind.
    /// The smooth video of one TV, with a picture size and speed of its own.
    private final class Film {
        let id: Int
        var ring: [(seq: Int, key: Bool, video: Bool, time: Double, data: [UInt8])] = []
        var nextSeq = 1, latest: Pipeline.VideoFrame?, quality: Quality
        var sizeSeq = 0, size = 0, sizeBefore = 0, sps: [UInt8] = []      // pieces before sizeSeq have another picture size
        var on = false, lastSegment = Date(), started: Set<String> = []     // the viewers that began with this film
        init(_ id: Int, _ q: Quality) { self.id = id; quality = q }
        func add(key: Bool, video: Bool, _ time: Double, _ d: [UInt8]) {
            ring.append((nextSeq, key, video, time, d))
            nextSeq += 1
            if ring.count > 600 { ring.removeFirst(100) }
        }
    }
    /// Each costs this Mac one video encoder. Any more TVs share one, and there the slowest decides.
    static let mostFilms = CommandLine.arguments.firstIndex(of: "--films").flatMap { Int(CommandLine.arguments.dropFirst($0 + 1).first ?? "") } ?? 4      // the option is for tests
    private var films: [Int: Film] = [:], filmOf: [String: Int] = [:], lastFilm = 0, lastSize = 0
    private var waitingSegments: [Wait] = [], waitingPictures: [(v: Viewer, delay: Double, id: String, since: Double)] = []
    private var badTries: [String: Set<String>] = [:]
    private var mp4 = FMP4()
    private var lastAudio = Date.distantPast
    /// Single pictures for one TV without WebSocket.
    private final class Stills { var busy = false, asked = 0.0, dirty = true, sharpened = false, jpegs: [(n: Int, time: Double, sharp: Bool, data: Data)] = [] }
    private var stills: [String: Stills] = [:]
    private var changeAt = 0.0, loudAt = 0.0
    private var trips: [String: (sentAt: Double, sharp: Bool, total: Double, count: Int)] = [:], behind: [String: Double] = [:]
    private var jpegCount = 0, served: [String: Int] = [:]
    private var lastViewer = Date.distantPast, status = ""
    var onStatus: ((String) -> Void)?
    private var health: [String: Health] = [:], pictureSaid: [String: Int] = [:]
    /// The step of quick pictures for one TV.
    private func pictureLevel(_ ip: String) -> Int { health[ip]?.picture ?? 1 }
    private var lastPicture = 0.0
    private var still = false, changedAt = 0.0, otherSince: Double?

    private struct Wait {
        let v: Viewer, ip: String, from: Int, base: Double, frames: Int
        let size: Int?      // the picture size the player has now, from players that take a new one without a restart
        let sound, whole, split: Bool, shift: Double     // shift: play the sound this much later. whole: pieces start at a keyframe; split: picture and sound apart
    }
    // Quick mode: only the squares that changed, pushed the moment they change.
    private var links: [ObjectIdentifier: QuickLink] = [:], screen: CVPixelBuffer?, screenAt = 0.0, cols = 30, rows = 17
    private lazy var edges = [Float](repeating: 0, count: cols * rows)       // how much text each square holds
    private let textFirst = !CommandLine.arguments.contains("--no-text-first")       // for comparing
    private var aac: [(n: Int, data: [UInt8], time: Double)] = [], aacNext = 1, waitingAAC: [(v: Viewer, from: Int, base: Int)] = []
    private var mouse = MouseWatch(), motion: [Double] = [], autoOn: Set<String> = []       // auto mode
    private var peak: Int32 = 0, levelBytes = 0
    private var pcm = Data(), pcmEnd = 0, pcmFilm = 0.0, waitingSound: [(v: Viewer, from: Int, ip: String, can: Bool, light: Bool)] = []     // positions in bytes
    private var soundSent: [String: Double] = [:], lightFor: Set<String> = []       // when sound went out that has not been answered yet; viewers on slow connections
    private var pieces: [String: (at: Double, seconds: Double, bytes: Int, load: Double, sum: (bytes: Double, time: Double), count: Int)] = [:]

    private final class Viewer {
        let c: NWConnection, ip: String
        var device: String?         // set once it has shown the key of an allowed device
        init(_ c: NWConnection) { self.c = c; ip = Net.ipv4(c.endpoint) ?? "?" }
    }

    // Who may watch. Nothing of the screen or the sound goes to a device that was not allowed on this Mac.
    struct Guest: Identifiable, Equatable { let id: String, name: String, ip: String, connected: Bool, cut: Bool, once: Bool }
    var onAsks: (([Ask]) -> Void)?, onGuests: (([Guest]) -> Void)?
    private let trust: Trust
    private var asks: [String: Ask] = [:]                    // by the fingerprint of the key they will get
    private var once: [String: Device] = [:]                 // allowed for this cast only
    private var cutOff: Set<String> = [], inUse: [String: (ip: String, at: Double)] = [:], refused: [String: Double] = [:], wrongCodes = 0
    private var guestsSaid: [Guest] = []

    private func known(_ print: String) -> Device? { trust.find(print) ?? once[print] }
    private func tellAsks() { onAsks?(asks.values.filter { $0.answer == .wait }.sorted { $0.at < $1.at }) }
    private func tellGuests() {
        let now = ProcessInfo.processInfo.systemUptime
        let g = (trust.devices.map { ($0, false) } + once.values.map { ($0, true) }).map { d, o in
            Guest(id: d.id, name: d.name, ip: inUse[d.id]?.ip ?? d.ip, connected: !cutOff.contains(d.id) && (inUse[d.id].map { now - $0.at < 13 } ?? false), cut: cutOff.contains(d.id), once: o) }
            .sorted { ($0.connected ? 0 : 1, $0.name, $0.id) < ($1.connected ? 0 : 1, $1.name, $1.id) }
        if g != guestsSaid { guestsSaid = g; onGuests?(g) }
    }

    func answer(_ id: String, allow: Bool, forGood: Bool) {
        q.async {
            guard let (print, a) = self.asks.first(where: { $0.value.id == id && $0.value.answer == .wait }) else { return }
            self.asks[print]!.answer = allow ? .yes : .no
            if !allow { self.refused[a.ip] = ProcessInfo.processInfo.systemUptime }
            else if let d = self.known(print) { self.cutOff.remove(d.id) }
            else {
                let d = Device(id: UUID().uuidString, name: a.name, print: print, added: Date(), seen: Date(), ip: a.ip)
                if forGood { self.trust.add(d) } else { self.once[print] = d }
            }
            logLine("Device \(a.name) at \(a.ip): " + (allow ? forGood ? "allowed" : "allowed once" : "refused"))
            self.tellAsks(); self.tellGuests()
        }
    }

    /// Ends what a device is watching now. It has to ask again to come back during this cast.
    func cut(_ id: String) { q.async { self.cutOff.insert(id); self.drop(id); self.tellGuests() } }
    func uncut(_ id: String) { q.async { self.cutOff.remove(id); self.tellGuests() } }
    /// The device is a stranger again.
    func forget(_ id: String) {
        q.async {
            self.trust.remove(id); self.once = self.once.filter { $0.value.id != id }; self.cutOff.remove(id)
            self.drop(id); self.tellGuests()
        }
    }
    private func drop(_ id: String) {
        let ip = inUse.removeValue(forKey: id)?.ip
        for (k, v) in viewers where v.device == id { links[k] = nil; v.c.forceCancel() }
        if let ip { seenAt[ip] = nil; health[ip] = nil; autoOn.remove(ip); angleCan[ip] = nil; lightFor.remove(ip); soundSent[ip] = nil; filmOf[ip] = nil; stills[ip] = nil }
        if inUse.isEmpty, !status.isEmpty { status = ""; onStatus?("") }
        logLine("Device cut off"); adapt(); sharePointer()
    }

    init(_ s: StreamSettings, trust: Trust = .shared) {
        self.trust = trust
        var s = s
        let first = Quality.ladder[1]     // starts good, and rises once the TV proves it can follow
        s.bitrate = first.bitrate
        s.padToBitrate = false
        s.captureFPS = 60
        s.delay = 0
        s.keyframeSeconds = first.keySeconds    // the TV only accepts pieces that start with a full picture, so keep them short
        settings = s
        pipeline = Pipeline(s)
        angle = s.angle
    }

    // Viewing angle: the TVs do the work when all of them can keep up, otherwise this Mac does. Each TV times its own drawing and reports it.
    var onAngleWork: ((String) -> Void)?
    private var angle = ViewingAngle(), angleCan: [String: Bool] = [:], seenAt: [String: Double] = [:]
    private var modeAsk = (n: 0, mode: "")
    private var byTV = false, wasTV = false, angleFrom = 0.0, angleTurn = 1, angleSaid = ""

    func setAngle(_ a: ViewingAngle) { q.async { self.angle = a; self.angleTurn += 1; self.shareAngle(changed: true) } }

    /// Shows two pictures side by side on the TV, to be chosen between on the Mac. nil takes them away.
    func compare(_ m: AngleMatch?, _ a: ViewingAngle) {
        q.async {
            self.compareTurn += 1; self.angleTurn += 1
            self.comparing = m.map { ["n": self.compareTurn, "two": $0.pictures, "tx": a.tilt.x, "ty": a.tilt.y, "last": $0.last] }
            for l in self.links.values { l.send(Data([0, 0, 0, 0, 0, 0, 2])) }
        }
    }
    private var comparing: [String: Any]?, compareTurn = 0
    /// Someone pressed Back on the TV while the pictures were up.
    var onCompareEnd: (() -> Void)?
    private var newVersion = ""
    /// A newer version of the app, for a notice on the TV.
    func setNew(_ v: String) { q.async { self.newVersion = v } }

    /// Changes the picture mode on every TV that is open: auto, quick or smooth. The TV remembers it, like a choice in its own menu.
    func askMode(_ m: String) { q.async { self.modeAsk = (self.modeAsk.n + 1, m); for l in self.links.values { l.send(Data([0, 0, 0, 0, 0, 0, 2])) } } }

    // The TVs draw the mouse pointer themselves when all of them can; otherwise it stays in the picture.
    private lazy var pointer = PointerFeed(place: { [demo = settings.mouseDemo] in
        demo ? MouseWatch.demo(ProcessInfo.processInfo.systemUptime).place : CGEvent(source: nil)?.location
    }, view: { [weak self] in self?.pipeline.view() ?? .init(screen: .zero, picture: .zero) })
    private var pointerApart = false, pointerBusy = false

    private func sharePointer() {
        guard !pointerBusy else { return }
        let now = ProcessInfo.processInfo.systemUptime, drawing = links.values.filter(\.pointer), ips = Set(drawing.map(\.ip))
        let apart = !drawing.isEmpty && drawing.count == links.count && seenAt.allSatisfy { now - $0.value > 13 || ips.contains($0.key) }
        func feed() { pointer.set(pointerApart ? Dictionary(uniqueKeysWithValues: links.values.filter(\.pointer).map { ($0.id, $0.point) }) : [:]) }
        guard apart != pointerApart else { return feed() }
        pointerBusy = true
        pipeline.setCursor(!apart) { ok in
            self.q.async {
                self.pointerBusy = false
                guard ok else { return }
                self.pointerApart = apart
                let v = self.pipeline.view()
                logLine("Pointer: " + (apart ? "drawn by the TV" : "part of the picture") + ", screen \(Int(v.screen.width)) x \(Int(v.screen.height)) at \(Int(v.picture.minX)),\(Int(v.picture.minY)) size \(Int(v.picture.width)) x \(Int(v.picture.height))")
                feed()
            }
        }
    }

    private func shareAngle(changed: Bool = false) {
        let now = ProcessInfo.processInfo.systemUptime, live = seenAt.filter { now - $0.value < 13 }.keys
        let tv = angle.active && !live.isEmpty && live.allSatisfy { angleCan[$0] == true }
        guard changed || tv != byTV else { return }
        if tv != byTV {
            // Say so first, and from which moment of the film, so that no picture is corrected twice or not at all.
            (wasTV, byTV) = (byTV, tv); angleTurn += 1; angleFrom = pipeline.film(now + 0.13)       // picture labels run 0.02 s early
            let a = angle.active && !tv
            q.asyncAfter(deadline: .now() + 0.15) { if self.byTV == tv { var x = self.angle; x.on = a && x.on; self.pipeline.setAngle(x) } }
        } else if !tv || !angle.active { pipeline.setAngle(angle) }
        for l in links.values { l.send(Data([0, 0, 0, 0, 0, 0, 2])) }       // ask for the news now
        let text = !angle.active ? "" : tv ? "The TV does this work." : "This Mac does this work."
        if text != angleSaid { angleSaid = text; logLine("Viewing angle: " + (text.isEmpty ? "off" : text)); onAngleWork?(text) }
    }

    private func angleNews(_ ip: String) -> [String: Any] {
        var o: [String: Any] = ["n": angleTurn, "text": angle.text, "modeN": modeAsk.n, "mode": modeAsk.mode]
        if let c = comparing { o["two"] = c }
        guard angle.active else { return o }
        o["level"] = angle.level; o["tx"] = angle.tilt.x; o["ty"] = angle.tilt.y
        o["raw"] = byTV; o["was"] = wasTV; o["from"] = angleFrom; o["can"] = angleCan[ip].map { $0 ? 1 : -1 } ?? 0
        return o
    }

    /// Tells this Mac apart from others on the network, also when its address changes.
    static let macID: String = {
        if let id = UserDefaults.standard.string(forKey: "macID") { return id }
        let id = UUID().uuidString; UserDefaults.standard.set(id, forKey: "macID"); return id
    }()
    static let macName = Host.current().localizedName ?? "Mac"

    /// The app icon as PNG, for TVs that can put this page on their home screen.
    private static var icons: [Int: Data] = [:]
    private static func icon(_ size: Int) -> Data? {
        if let d = icons[size] { return d }
        let out = NSMutableData()
        guard let u = Bundle.main.url(forResource: "BeltoileIcon", withExtension: "icns"), let src = CGImageSourceCreateWithURL(u as CFURL, nil) else { return nil }
        let best = (0..<CGImageSourceGetCount(src)).max { a, b in
            func w(_ i: Int) -> Int { ((CGImageSourceCopyPropertiesAtIndex(src, i, nil) as? [CFString: Any])?[kCGImagePropertyPixelWidth] as? Int) ?? 0 }; return w(a) < w(b) } ?? 0
        guard let img = CGImageSourceCreateThumbnailAtIndex(src, best, [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: size] as CFDictionary),
              let to = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(to, img, nil)
        guard CGImageDestinationFinalize(to) else { return nil }
        icons[size] = out as Data; return out as Data
    }

    func start() async throws {
        pipeline.onVideo = { [weak self] id, f in self?.q.async { self?.video(id, f) } }
        pipeline.onAudio = { [weak self] aac, t in self?.q.async { self?.audio(aac, t) } }
        pipeline.onPicture = { [weak self] pb, new in self?.q.async { self?.picture(pb, new) } }
        pipeline.onCapture = { [weak self] pb in self?.q.async { self?.captured(pb) } }
        if settings.audio { pipeline.onPCM = { [weak self] d, t in self?.q.async { self?.sound(d, t) } } }
        pipeline.onFailure = { [weak self] in self?.onEnded?($0) }
        var port: UInt16 = 0
        for p: UInt16 in settings.port != 0 ? [settings.port] : webPorts + [0] where port == 0 {
            // Just after a stop, macOS can hold the port a little longer; wait for it, so the address stays the same.
            for _ in 0..<(p == 0 || Self.inUse(p) ? 1 : 12) where port == 0 {
                do { port = try await listen(p) } catch {
                    logLine("Port \(p): \(error)")
                    if p != 0, !Self.inUse(p) { try await Task.sleep(nanoseconds: 500_000_000) }
                }
            }
        }
        guard port != 0 else { throw CastError("Could not open a port for the web page.") }
        guard let ip = Net.localIP(toward: "192.0.2.1") ?? Net.interfaceIPs().first else { throw CastError("Not connected to a network.") }
        url = "http://\(ip):\(port)"
        try await pipeline.start()
    }

    func stop() async {
        await pipeline.stop()
        q.sync {
            listener?.cancel(); listener = nil
            viewers.values.forEach { $0.c.forceCancel() }     // frees the port at once for the next start
            viewers = [:]
        }
    }

    private static func inUse(_ p: UInt16) -> Bool {
        let s = socket(AF_INET, SOCK_STREAM, 0)
        guard s >= 0 else { return false }
        defer { close(s) }
        var a = sockaddr_in()
        a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
        a.sin_port = p.bigEndian; a.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(s, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } == 0
    }

    private func listen(_ p: UInt16) async throws -> UInt16 {
        // Take the same address again right after a stop, so an open TV page can reconnect, but never share a port in use.
        if p != 0, Self.inUse(p) { throw CastError("Port \(p) is in use.") }
        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        (params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)?.noDelay = true
        let l = p == 0 ? try NWListener(using: params) : try NWListener(using: params, on: NWEndpoint.Port(rawValue: p)!)
        l.newConnectionHandler = { [weak self] in self?.accept($0) }
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            var done = false
            l.stateUpdateHandler = { st in
                guard !done else { return }
                switch st {
                case .ready: done = true; k.resume()
                case .failed(let e): done = true; k.resume(throwing: e)
                case .cancelled: done = true; k.resume(throwing: CancellationError())
                default: break
                }
            }
            l.start(queue: q)
        }
        listener = l
        return l.port?.rawValue ?? 0
    }

    // MARK: requests

    private func accept(_ c: NWConnection) {
        let v = Viewer(c), id = ObjectIdentifier(v)
        // Strangers get little: only from this network, a few connections at a time, and not for long.
        guard Trust.near(v.ip), viewers.count < 120, viewers.values.filter({ $0.ip == v.ip && $0.device == nil }).count < 16 else { return c.cancel() }
        viewers[id] = v
        q.asyncAfter(deadline: .now() + 15) { [weak v] in if let v, v.device == nil { v.c.cancel() } }
        c.stateUpdateHandler = { [weak self, weak v] st in
            switch st {
            case .failed, .cancelled:
                self?.viewers[id] = nil
                self?.waitingSegments.removeAll { $0.v === v }
                self?.waitingPictures.removeAll { $0.v === v }
                self?.waitingSound.removeAll { $0.v === v }
                self?.waitingAAC.removeAll { $0.v === v }
                if self?.links.removeValue(forKey: id) != nil { self?.sharePointer() }
            default: break
            }
        }
        c.start(queue: q)
        read(v, Data())
    }

    private func read(_ v: Viewer, _ acc: Data) {
        v.c.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] d, _, eof, err in
            let buf = acc + (d ?? Data())
            if let r = buf.range(of: Data("\r\n\r\n".utf8)) { self?.respond(v, String(decoding: buf[..<r.lowerBound], as: UTF8.self)) }
            else if eof || err != nil || buf.count > 16384 { v.c.cancel() }
            else { self?.read(v, buf) }
        }
    }

    private func reply(_ v: Viewer, _ status: String, _ type: String, _ body: String) { reply(v, status, type, Data(body.utf8)) }

    private func reply(_ v: Viewer, _ status: String, _ type: String, _ body: Data, _ extra: String = "", store: Bool = false) {
        let h = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\n\(extra)Cache-Control: \(store ? "max-age=31536000" : "no-store")\r\nX-Content-Type-Options: nosniff\r\nX-Frame-Options: DENY\r\nReferrer-Policy: no-referrer\r\nConnection: keep-alive\r\n\r\n"
        v.c.send(content: Data(h.utf8) + body, completion: .contentProcessed { _ in })
        read(v, Data())
    }

    private func respond(_ v: Viewer, _ request: String) {
        let first = (request.components(separatedBy: "\r\n").first ?? "").split(separator: " ")
        guard first.count > 1, first[0] == "GET" else { return reply(v, "405 Method Not Allowed", "text/plain", "") }
        let target = first[1].split(separator: "?", maxSplits: 1)
        var parts = (target.first ?? "").split(separator: "/").map(String.init)
        let ip = Net.ipv4(v.c.endpoint) ?? "?"
        // A page saved on a TV looks for Macs that cast. It learns a name, nothing else, and only pages from this kind of network may ask.
        if parts.first == "who" {
            let from = request.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("origin:") }?.dropFirst(7).trimmingCharacters(in: .whitespaces) ?? ""
            let host = from.hasPrefix("http://") ? String(from.dropFirst(7).split(separator: ":").first ?? "") : ""
            let b = IPv4Address(host).map { Array($0.rawValue) } ?? [0, 0]
            let near = b[0] == 10 || b[0] == 127 || b[0] == 192 && b[1] == 168 || b[0] == 172 && (16...31).contains(b[1]) || b[0] == 169 && b[1] == 254
            guard near || from.isEmpty else { return reply(v, "403 Forbidden", "text/plain", "") }
            return reply(v, "200 OK", "application/json", (try? JSONSerialization.data(withJSONObject: ["beltoile": 1, "tellybeam": 1, "castmirror": 1, "id": Self.macID, "name": Self.macName])) ?? Data(), from.isEmpty ? "" : "Access-Control-Allow-Origin: \(from)\r\n")
        }
        func header(_ k: String) -> String { request.components(separatedBy: "\r\n").dropFirst().first { $0.lowercased().hasPrefix(k + ":") }?.dropFirst(k.count + 1).trimmingCharacters(in: .whitespaces) ?? "" }
        // Refuse host names, so that a web site cannot point its own name here, and requests that come from another site's page.
        let host = header("host"), from = header("referer")
        guard host.isEmpty || Trust.IPv4(String(host.split(separator: ":").first ?? "")) != nil else { return reply(v, "403 Forbidden", "text/plain", "Use the address shown on the Mac.") }
        guard header("sec-fetch-site") != "cross-site" || header("sec-fetch-mode") == "navigate", from.isEmpty || from.hasPrefix("http://\(host)/") || header("sec-fetch-mode") == "navigate" || header("sec-fetch-mode").isEmpty && parts.isEmpty
        else { return reply(v, "403 Forbidden", "text/plain", "") }
        var typed: String?
        if let p = parts.first, p.count == 4, p.allSatisfy(\.isASCII), Int(p) != nil { typed = p; parts.removeFirst() }
        let key = header("cookie").components(separatedBy: ";").map { $0.trimmingCharacters(in: .whitespaces) }.first { $0.hasPrefix("tb=") }.map { String($0.dropFirst(3).prefix(80)) }
        let print = key.map(Trust.fingerprint), now = ProcessInfo.processInfo.systemUptime
        if parts.first == "pair" || typed != nil && parts.isEmpty { return pair(v, typed, Array(parts.dropFirst()), print, header("user-agent")) }
        // The page itself, its icon and its version are the same for everybody and hold nothing of this Mac. All the rest needs the key of an allowed device.
        if let what = parts.first, !["app.appcache", "app.webmanifest", "icon.png"].contains(what) {
            if what == "favicon.ico" { return reply(v, "404 Not Found", "text/plain", "") }
            // "Not found" makes pages of 2.11 and older load again, and so they get here. They would do nothing with "forbidden".
            guard let print, let d = known(print), !cutOff.contains(d.id) else { return reply(v, what == "hi" ? "404 Not Found" : "403 Forbidden", "text/plain", "") }
            // One key belongs to one device. A copy that shows up elsewhere while the real one is watching gets nothing.
            if let u = inUse[d.id], u.ip != ip, now - u.at < 13 { logLine("The key of \(d.name) was also used from \(ip): refused"); return reply(v, "403 Forbidden", "text/plain", "") }
            if inUse[d.id]?.ip != ip { trust.saw(d.id, ip); logLine("Device \(d.name) connected from \(ip)") }
            v.device = d.id; inUse[d.id] = (ip, now)
            if what != "note" { seenAt[ip] = now }
        }
        parts.insert(code, at: 0)
        switch parts.dropFirst().first {
        case "app.appcache":
            reply(v, "200 OK", "text/cache-manifest", Data("CACHE MANIFEST\n# \(pageVersion)\nNETWORK:\n*\n".utf8))
        case "app.webmanifest":
            let icons = [192, 512].map { ["src": "icon.png?\($0)", "sizes": "\($0)x\($0)", "type": "image/png"] }
            let about: [String: Any] = ["name": "Beltoile", "short_name": "Beltoile", "start_url": "./", "scope": "./", "display": "fullscreen", "orientation": "landscape",
                                        "background_color": "#000000", "theme_color": "#000000", "icons": icons]
            reply(v, "200 OK", "application/manifest+json", (try? JSONSerialization.data(withJSONObject: about)) ?? Data())
        case "icon.png":
            guard let d = Self.icon(target.count > 1 && target[1] == "512" ? 512 : 192) else { return reply(v, "404 Not Found", "text/plain", "") }
            reply(v, "200 OK", "image/png", d, store: true)
        case "seat":
            if comparing != nil { logLine("Comparison closed on the TV"); comparing = nil; onCompareEnd?() }
            reply(v, "204 No Content", "text/plain", "")
        case "hi":
            let h = health[ip], now = ProcessInfo.processInfo.systemUptime
            let level = pictureLevel(ip), p = Quality.pictures[level], quality = filmOf[ip].flatMap { films[$0]?.quality } ?? Quality.at(h?.level ?? 1, still: still)
            let info: [String: Any] = ["v": pageVersion, "sound": settings.audio, "live": now - lastPicture < 3,
                                       "tip": h.map { Advice.tip($0, Advice.radio()) } ?? "",
                                       "why": h.map { "\($0.limit)" } ?? "none",
                                       "new": newVersion, "mac": Self.macID, "macName": Self.macName,
                                       "ext": settings.extended, "angle": angleNews(ip),
                                       "late": behind[ip].map { ($0 + 0.02) } ?? 0,
                                       "q": h?.quick == true ? "\(p.width * 9 / 16)p while moving, \(Quality.sharp(level).width * 9 / 16)p when still" : quality.text,
                                       "net": Int((h?.kbps ?? 0) / 1000),
                                       "app": Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "",
                                       "cpu": cpu(), "enc": quality.text, "bal": balance(ip),
                                       "moving": "\(p.width * 9 / 16)p at \(Int(p.quality * 100))%",
                                       "link": (links.values.first { $0.ip == ip }?.rate ?? 0) * 8 / 1e6]
            reply(v, "200 OK", "application/json", (try? JSONSerialization.data(withJSONObject: info)) ?? Data())
        case nil:
            let agent = request.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("user-agent:") } ?? ""
            logLine("Page opened by \(ip) \(agent.prefix(200))")
            angleCan[ip] = nil
            // The TV keeps the page, so that it opens when the Mac is off or has moved. It asks for the current version by itself, see fresh().
            let page = viewerPage.replacingOccurrences(of: "@V@", with: pageVersion)
                .replacingOccurrences(of: "@M@", with: " manifest=\"/app.appcache\"")
                .replacingOccurrences(of: "@B@", with: "")
                .replacingOccurrences(of: "@P@", with: webPorts.map { String($0) }.joined(separator: ","))
            reply(v, "200 OK", "text/html; charset=utf-8", Data(page.utf8), store: true)
        case "seg":
            let f = film(ip)
            f.lastSegment = Date()
            if !f.on { health[ip]?.starting(); adapt(); f.on = true; f.ring = []; pipeline.setVideo(f.id, true) }
            let args = (target.count > 1 ? target[1] : "").split(separator: "&").map(String.init)
            if args.first == "0" { pieces[ip] = nil } else { pieceLanded(ip) }
            func arg(_ k: String) -> String? { args.first { $0.hasPrefix(k + "=") }.map { String($0.dropFirst(k.count + 1)) } }
            waitingSegments.append(Wait(v: v, ip: ip, from: args.first.flatMap { Int($0) } ?? 0, base: arg("b").flatMap(Double.init) ?? 0,
                                        frames: min(max(arg("n").flatMap { Int($0) } ?? 3, 1), 60), size: arg("z").flatMap { Int($0) }, sound: arg("a") != "0",
                                        whole: arg("k") == "1", split: arg("s") == "1", shift: min(max((arg("o").flatMap(Double.init) ?? 0) / 1000, -0.4), 0.4)))
            serveSegments(f)
        case "frame":
            // The viewer asks for pictures as old as its sound, so that the two match.
            let a = (target.count > 1 ? target[1] : "").split(separator: "&").map(String.init)
            func f(_ k: String) -> String? { a.first { $0.hasPrefix(k + "=") }.map { String($0.dropFirst(k.count + 1).prefix(12)) } }
            let now = ProcessInfo.processInfo.systemUptime, id = f("id") ?? ip
            let mine = stills[ip] ?? Stills(); stills[ip] = mine
            if now - mine.asked > 2, mine.dirty { mine.jpegs = [] }     // out of date
            mine.asked = now
            // The next request means the last picture is on the TV.
            if var t = trips[id], t.sentAt > 0 {
                if !t.sharp { t.total += min(now - t.sentAt, 1); t.count += 1 }
                t.sentAt = 0
                if t.count >= 40 {
                    behind[ip] = t.total / 40
                    health[ip, default: Health()].pictures(seconds: t.total / 40)
                    logLine(String(format: "Quick mode: a picture takes %.0f ms to show", t.total / 40 * 1000))
                    t.total = 0; t.count = 0
                    adapt()
                }
                trips[id] = t
            }
            waitingPictures.append((v, min(max((f("d").flatMap(Double.init) ?? 0) / 1000, 0), 1.2), id, now))
            servePictures()
        case "ws":
            func header(_ k: String) -> String { request.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix(k + ":") }?.dropFirst(k.count + 1).trimmingCharacters(in: .whitespaces) ?? "" }
            // Browsers let any web site open a socket here, so accept only our own page.
            guard !header("sec-websocket-key").isEmpty, header("origin") == "http://" + header("host") else { return reply(v, "403 Forbidden", "text/plain", "") }
            v.c.send(content: Data("HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: \(WebSocket.accept(header("sec-websocket-key")))\r\n\r\n".utf8), completion: .contentProcessed { _ in })
            let id = ObjectIdentifier(v)
            links[id] = QuickLink(id, ip, squares: cols * rows) { [weak v] d in v?.c.send(content: WebSocket.frame(d), completion: .contentProcessed { _ in }) }
            links[id]!.point = { [weak v] d, done in if let v { v.c.send(content: WebSocket.frame(d), completion: .contentProcessed { _ in done() }) } }
            listenTo(v, Data())
            pump()
        case "aac":     // sound for TVs whose Web Audio does not start
            guard settings.audio else { return reply(v, "404 Not Found", "text/plain", "") }
            let a = (target.count > 1 ? target[1] : "").split(separator: "&")
            waitingAAC.append((v, a.first.flatMap { Int($0) } ?? 0, a.count > 1 ? Int(a[1]) ?? 0 : 0))
            serveAAC()
        case "pcm":
            guard settings.audio else { return reply(v, "404 Not Found", "text/plain", "") }
            let a = (target.count > 1 ? target[1] : "").split(separator: "&"), light = a.contains("z=1")
            soundSent[ip] = nil         // asking for more means that the last piece has arrived
            if light { lightFor.insert(ip) } else { lightFor.remove(ip) }
            waitingSound.append((v, a.first.flatMap { Int($0) } ?? 0, ip, light || a.contains("z=0"), light))
            serveSound()
            pump()
        case "note":
            let note = (target.count > 1 ? String(target[1]) : "").removingPercentEncoding ?? ""
            logLine("Viewer \(ip): \(note.filter { $0.isASCII && !$0.isNewline }.prefix(400))")
            watch(note, ip)
            reply(v, "204 No Content", "text/plain", "")
        default: reply(v, "404 Not Found", "text/plain", "")
        }
    }

    /// A new device gets in one of two ways: a person at the Mac clicks Allow after comparing the number on the device, or somebody types the code that only the Mac shows.
    private func pair(_ v: Viewer, _ typed: String?, _ parts: [String], _ print: String?, _ agent: String) {
        let now = ProcessInfo.processInfo.systemUptime, html = "text/html; charset=utf-8", what = parts.first
        func say(_ title: String, _ text: String, _ more: String = "") { reply(v, "200 OK", html, pairPage(title, text, more)) }
        func state(_ s: String) { reply(v, "200 OK", "application/json", "{\"s\":\"\(s)\"}") }
        func cookie(_ key: String) -> String { "Set-Cookie: tb=\(key); Path=/; Max-Age=34560000; HttpOnly; SameSite=Lax\r\n" }
        asks = asks.filter { now - $0.value.at < 120 }
        let d = print.flatMap(known), cut = d.map { cutOff.contains($0.id) } ?? false, no = refused[v.ip].map { now - $0 < 300 } ?? false
        // Four digits are easy on a TV remote, so limit guessing instead of lengthening the code. When it is used up, Allow on the Mac still works.
        let open = settings.pageCode && !cut && !no && badTries[v.ip, default: []].count < 5 && wrongCodes < 20
        func right(_ c: String) -> Bool {
            if c == code { return true }
            if badTries[v.ip, default: []].insert(c).inserted { wrongCodes += 1 }
            return false
        }
        func trustNow(_ mark: String) {
            trust.add(Device(id: UUID().uuidString, name: Trust.name(agent), print: mark, added: Date(), seen: Date(), ip: v.ip))
            asks = asks.filter { $0.key != mark && $0.value.ip != v.ip }
            logLine("Device \(Trust.name(agent)) at \(v.ip): allowed with the code"); tellAsks(); tellGuests()
        }
        if what == "state" {
            if print == nil { return state("cookie") }
            let a = print.flatMap { asks[$0] }
            return state(d != nil && !cut ? "yes" : a == nil ? "gone" : a!.answer == .no ? "no" : "wait")
        }
        if what == "code" {
            guard let print else { return state("cookie") }
            if d != nil && !cut { return state("yes") }
            guard open, parts.count == 2, parts[1].count == 4 else { return state("closed") }
            guard right(parts[1]) else { return state("wrong") }
            trustNow(print)
            return state("yes")
        }
        let again = "<button autofocus onclick=\"location.replace('/pair/ask')\">Ask the Mac</button>"
        if let d, !cut {
            if let u = inUse[d.id], u.ip != v.ip, now - u.at < 13 { return say("Already in use", "This device's key is being used somewhere else. Remove the device on the Mac, then connect again.") }
            return reply(v, "302 Found", "text/plain", Data(), "Location: /\r\n")
        }
        if no { return say("Not allowed", "The Mac declined this device. You can ask again in a few minutes, or stop and start casting.") }
        // An address with the code behind it works too.
        if let typed, open, right(typed) {
            let key = Trust.newKey()
            trustNow(Trust.fingerprint(key))
            return reply(v, "302 Found", "text/plain", Data(), "Location: /\r\n" + cookie(key))
        }
        func page(_ number: Int, _ extra: String = "") {
            reply(v, "200 OK", html, pairPage("Connect this TV", "On the Mac, click Allow if it shows this number.", "<div id=\"n\">\(number)</div>" + (open ? pairCode : "") + pairWait), extra)
        }
        if let print, let a = asks[print], a.answer == .wait { return page(a.number) }
        if what == "late" { return say("Still there?", "Nobody answered on the Mac.", again) }
        if cut, what != "ask" { return say("Disconnected", "This device was disconnected on the Mac.", again) }
        asks = asks.filter { $0.value.ip != v.ip || $0.value.answer != .wait }
        guard asks.values.filter({ $0.answer == .wait }).count < 3 else { return say("One moment", "Other devices are asking too. Try again in a minute.", again) }
        let key = Trust.newKey(), mark = cut ? print! : Trust.fingerprint(key)
        let used = Set(asks.values.map(\.number)), number = (10...99).filter { !used.contains($0) }.randomElement()!     // never the same for two devices
        let a = Ask(id: UUID().uuidString, name: d?.name ?? Trust.name(agent), ip: v.ip, at: now, number: number)
        asks[mark] = a
        logLine("Device \(a.name) at \(a.ip) asks to watch")
        tellAsks()
        q.asyncAfter(deadline: .now() + 121) { self.asks = self.asks.filter { ProcessInfo.processInfo.systemUptime - $0.value.at < 120 }; self.tellAsks() }
        // The key works only once the device is allowed. Scripts cannot read it, and other sites cannot use it.
        page(number, cut ? "" : cookie(key))
    }

    private func learned(_ ip: String) { if let s = health[ip]?.takeSaid() { logLine("Balance: \(ip) \(s)") } }

    /// Turns the viewer's own reports into one line for the app window.
    private func watch(_ note: String, _ ip: String) {
        defer { adapt() }
        if note.hasPrefix("angle: ") { angleCan[ip] = note.hasPrefix("angle: tv ok"); shareAngle() }
        if note.hasPrefix("catching up") { health[ip, default: Health()].fellBehind() }
        if note.hasPrefix("sound short") { health[ip, default: Health()].soundShort() }
        if note.hasPrefix("simple mode: every way") { health[ip, default: Health()].gaveUpOnVideo() }
        if note.hasPrefix("screen "), let w = note.split(separator: " ").dropFirst().first.flatMap({ Int($0) }) { health[ip, default: Health()].screen(width: w) }
        let words = note.split(separator: " ")
        func after(_ w: String) -> Double? { words.firstIndex(of: Substring(w)).flatMap { $0 + 1 < words.count ? Double(words[$0 + 1]) : nil } }
        if note.hasPrefix("auto: ") {
            if note == "auto: off" { autoOn.remove(ip) } else { autoOn.insert(ip); show("TV connected. Auto. " + (note == "auto: quick" ? "Quick mode." : "Smooth video.")) }
        }
        let a = autoOn.contains(ip) ? "Auto. " : ""
        if note.hasPrefix("way "), let at = after("at"), let f = filmOf[ip].flatMap({ films[$0] })?.latest {
            let behind = max(0, f.time - at)
            let d = (words.firstIndex(of: "dropped").map { words[$0 + 1] } ?? "").split(separator: "/").compactMap { Double($0) }
            health[ip, default: Health()].smooth(kbps: after("kbps") ?? 0, waits: Int(after("waits") ?? 0), dropped: d.count == 2 && d[1] > 80 ? d[0] / d[1] : 0, covered: words.contains("panel"))
            learned(ip)
            logLine(String(format: "Total delay about %.2f s", behind))
            show(String(format: "TV connected. \(a)Smooth video: %.1f s behind, plus the TV's own delay.", behind))
        } else if note.hasPrefix("pictures "), let n = after("pictures") {
            health[ip, default: Health()].stillWatching()
            let b = behind[ip].map { String(format: ": about %.2f s behind", $0 + 0.02) } ?? ""
            show("TV connected. \(a)Quick mode\(b), \(Int(n.rounded())) updates a second.")
        } else if note.hasPrefix("problem") { show(a.isEmpty ? "TV connected. Smooth video: trying another way to play it..." : "TV connected. Auto. Quick mode, until smooth video is back.") }
    }

    /// The film of a TV; a new one gets its own while there is room.
    private func film(_ ip: String) -> Film {
        if let f = filmOf[ip].flatMap({ films[$0] }) { return f }
        let q = Quality.at(health[ip]?.level ?? 1, still: still)
        if films.count >= Self.mostFilms, let f = films.values.filter({ !$0.on }).min(by: { $0.lastSegment < $1.lastSegment }) { end(f) }
        if films.count >= Self.mostFilms, let f = films.values.min(by: { a, b in     // the one nearest in quality
            func far(_ f: Film) -> Int { abs(f.quality.bitrate - q.bitrate) }; return (far(a), a.id) < (far(b), b.id) }) { filmOf[ip] = f.id; return f }
        lastFilm += 1
        let f = Film(lastFilm, q)
        films[f.id] = f; filmOf[ip] = f.id
        pipeline.setQuality(f.id, q)
        logLine("Smooth video: stream \(f.id) is for \(ip), \(q.text)")
        return f
    }
    private func end(_ f: Film) { pipeline.dropVideo(f.id); films[f.id] = nil; filmOf = filmOf.filter { $0.value != f.id } }

    /// Each TV gets the best picture that its own connection and player can take.
    private func adapt() {
        let now = Date()
        for f in films.values {
            // A viewer in auto mode counts also while it shows quick pictures: else the size changes just after each switch, and that restarts the video.
            let watching = health.filter { filmOf[$0.key] == f.id && now.timeIntervalSince($0.value.seen) < 25 && (!$0.value.quick || autoOn.contains($0.key)) }
            guard let l = watching.values.map(\.level).max().map({ max($0, hot ? Quality.hd720 : 0) }), Quality.at(l, still: still) != f.quality else { continue }
            f.quality = Quality.at(l, still: still)
            logLine("Quality now \(f.quality.text), for \(watching.keys.sorted().joined(separator: " and "))")
            pipeline.setQuality(f.id, f.quality)
        }
        for (ip, h) in health where h.quick && now.timeIntervalSince(h.seen) < 25 && h.picture != pictureSaid[ip, default: 1] {
            pictureSaid[ip] = h.picture
            logLine("Pictures now \(Quality.pictures[h.picture].width) wide, for \(ip)")
        }
    }

    /// A hot Mac slows itself down, so it makes smaller video until it has cooled.
    private var hot = false
    private func feelHeat() {
        let t = ProcessInfo.processInfo.thermalState, now = t == .serious || t == .critical
        guard now != hot, now || t == .nominal else { return }
        hot = now; logLine(hot ? "Balance: this Mac is hot, so smooth video stays at 720p" : "Balance: this Mac has cooled down"); adapt()
    }

    /// What decides the picture of one TV right now, in a few words for Developer info.
    private func balance(_ ip: String) -> String {
        let h = health[ip]
        if h?.quick == true, let l = links.values.first(where: { $0.ip == ip }), l.trip > 0 {
            let line = max(0, l.trip - l.make - l.show - l.wait)
            return String(format: "%.0f ms: Mac %.0f, waiting %.0f, sending %.0f, TV %.0f%@", l.trip * 1000, l.make * 1000, l.wait * 1000, line * 1000, l.show * 1000, l.movedSquares > 0 ? ", moved by the TV \(l.movedSquares)" : "")
        }
        if hot { return "held back by a hot Mac" }
        switch h?.limit ?? .none {
        case .network: return "set by the connection"
        case .player: return "set by this TV"
        case .panel: return "full size, though this TV loses pictures"
        case .stalled: return "video did not start"
        case .none: return (h?.level ?? 1) == 0 ? "best quality" : "looking for better"
        }
    }

    private func show(_ s: String) {
        lastViewer = Date()
        if s != status { status = s; onStatus?(s) }
    }

    /// Runs with the frame clock: stop encoding for nobody, and notice when the TV leaves.
    private func housekeeping() {
        let now = ProcessInfo.processInfo.systemUptime
        shareAngle()
        sharePointer()
        tellGuests()
        feelHeat()
        if now - changedAt >= 5 {
            // Judge the screen over 5 s, and change our mind only after 15 s, as a new size briefly interrupts the TV.
            let calm = Double(pipeline.takeChanges()) / max(5, min(now - changedAt, 60)) < 6
            changedAt = now
            if calm == still { otherSince = nil } else if let o = otherSince { if now - o >= 10 { still = calm; otherSince = nil; adapt() } } else { otherSince = now }
        }
        for f in films.values {
            let idle = -f.lastSegment.timeIntervalSinceNow
            if f.on, idle > 5, !waitingSegments.contains(where: { filmOf[$0.ip] == f.id }) { f.on = false; pipeline.setVideo(f.id, false) }
            if !f.on, idle > 60 { end(f) }
        }
        stills = stills.filter { now - $0.value.asked < 60 }
        if !status.isEmpty, -lastViewer.timeIntervalSinceNow > 25 { status = ""; onStatus?("") }
    }

    // MARK: media

    private func video(_ id: Int, _ v: Pipeline.VideoFrame) {
        guard let f = films[id], f.on else { return }
        if v.sps != f.sps {
            // Viewers that can change size in the middle get the old pieces first, then new headers. Others start afresh.
            lastSize += 1; f.sizeBefore = f.size; f.size = lastSize
            if !f.sps.isEmpty { f.sizeSeq = f.nextSeq }
            f.sps = v.sps
        }
        f.latest = v
        f.add(key: v.key, video: true, v.time, v.avcc)
        serveSegments(f)
    }

    private func audio(_ aac: [UInt8], _ time: Double) {
        guard time >= 0 else { return }
        lastAudio = Date()
        self.aac.append((aacNext, aac, time)); aacNext += 1
        if self.aac.count > 200 { self.aac.removeFirst(50) }
        serveAAC()
        for f in films.values where f.on { f.add(key: true, video: false, time, aac) }
    }

    private func serveSegments(_ m: Film) {
        guard let f = m.latest, !waitingSegments.isEmpty else { return }
        let ring = m.ring, nextSeq = m.nextSeq, sizeSeq = m.sizeSeq, quality = m.quality
        let keys = ring.indices.filter { ring[$0].key && ring[$0].video }
        waitingSegments.removeAll { w in
            guard filmOf[w.ip] == m.id else { return false }
            if w.from != 0, !m.started.contains(w.ip) { reply(w.v, "409 Conflict", "text/plain", ""); return true }     // it was watching another film
            let least = max(1, w.frames * quality.fps / 30)
            if w.from != 0, soundIsLate(w.ip, 0.6) { return false }
            let edge = ring.firstIndex { $0.seq >= sizeSeq } ?? ring.count      // the first piece of this size
            let turn = w.from != 0 && w.size == m.sizeBefore && abs(w.from) >= (ring.first?.seq ?? 0)
            if w.from != 0, !turn, w.size == nil ? abs(w.from) < sizeSeq : w.size != m.size { reply(w.v, "409 Conflict", "text/plain", ""); return true }
            var start = ring.firstIndex { $0.seq >= abs(w.from) }
            var sound = w.from > 0, base = w.base      // a negative position marks a viewer that joined without sound
            // New, or about 4 s behind: restart from the newest keyframe.
            let fresh = w.from == 0 || w.from > nextSeq || abs(w.from) < (ring.first?.seq ?? 0) || !turn && nextSeq - abs(w.from) > 300
            if fresh {
                guard let keyAt = w.whole ? keys.last(where: { k in k >= edge && ring[k..<keys.last!].filter { $0.video }.count >= least }) : keys.last(where: { $0 >= edge }) else { return false }
                if !w.whole, ring.count - keyAt > 40 { pipeline.requestKeyframe(m.id); return false }
                start = keyAt
                if w.from == 0 {    // tracks and time base cannot change later
                    // Sound that is far behind the picture would never arrive in time: start without it rather than wait forever.
                    let heard = ring.last { !$0.video }?.time ?? -9
                    sound = w.sound && settings.audio && -lastAudio.timeIntervalSinceNow < 1 && heard + w.shift > ring[keyAt].time
                    base = ring[keyAt].time
                }
            }
            guard let start else { return false }
            var stop = ring.count
            let old = turn && ring[start..<max(start, edge)].contains { $0.video }     // what is left of the old size goes out by itself
            if old { stop = edge } else if w.whole {
                guard let k = keys.last, k > start else { return false }     // everything complete so far
                stop = k
            }
            let part = ring[start..<stop], pictures = part.filter { $0.video }, from = ring[start].time
            // Sound reaches us slightly ahead of its picture, so a fresh start also takes what came just before.
            let sounds = (fresh ? ring[..<stop] : part).filter { !$0.video && $0.time + w.shift >= (fresh ? from : base) }
            guard pictures.count >= (old ? 1 : least), !sound || !sounds.isEmpty || old else { return false }

            var frames: [FMP4.Sample] = []
            for (i, p) in pictures.enumerated() {
                let d = i + 1 < pictures.count ? pictures[i + 1].time - p.time : old && edge < ring.count ? min(1, max(0.01, ring[edge].time - p.time)) : 1 / Double(quality.fps)
                frames.append(.init(data: p.data, duration: Int((d * 90000).rounded()), key: p.key))
            }
            let vrun = FMP4.Run(track: 1, time: Int64(((pictures[0].time - base) * 90000).rounded()), samples: frames)
            let arun = sound && !sounds.isEmpty ? FMP4.Run(track: 2, time: Int64(((sounds[0].time + w.shift - base) * 48000).rounded()),
                                        samples: sounds.map { .init(data: $0.data, duration: 1024, key: true) }) : nil
            func header(_ v: Bool, _ a: Bool) -> [UInt8] {
                fresh || turn && !old && v ? FMP4.initSegment(sps: f.sps, pps: f.pps, width: quality.width, height: quality.height, video: v, audio: a) : []
            }
            let next = ring[stop - 1].seq + 1
            m.started.insert(w.ip)
            var body: [UInt8], first: Int
            if w.split {
                body = header(true, false) + mp4.fragment([vrun])
                first = body.count
                if let arun { body += header(false, true) + mp4.fragment([arun]) }
            } else {
                body = header(true, sound) + mp4.fragment([vrun] + (arun.map { [$0] } ?? []))
                first = body.count
            }
            let seconds = Double(pictures.count) / Double(quality.fps), was = pieces[w.ip]
            pieces[w.ip] = (ProcessInfo.processInfo.systemUptime, seconds, body.count, was?.load ?? 0.3, was?.sum ?? (0, 0), was?.count ?? 0)
            reply(w.v, "200 OK", "video/mp4", Data(body), "X-Angle: \(angleTurn)\r\nX-Size: \(old ? m.sizeBefore : m.size)\r\nX-Next: \(sound ? next : -next)\r\nX-Base: \(base)\r\nX-Split: \(first)\r\nX-Seconds: \(Double(pictures.count) / Double(quality.fps))\r\nX-Codecs: \(FMP4.codecs(sps: f.sps, audio: sound))\r\n")
            return true
        }
    }

    private func sound(_ d: Data, _ end: Double) {
        pcmFilm = end
        pcm.append(d)
        pcmEnd += d.count
        d.withUnsafeBytes { if $0.bindMemory(to: Int16.self).contains(where: { abs(Int32($0)) > 30 }) { loudAt = ProcessInfo.processInfo.systemUptime } }
        // Note how loud the Mac's sound is, to tell a silent capture from a silent TV.
        d.withUnsafeBytes { for x in $0.bindMemory(to: Int16.self) { peak = max(peak, abs(Int32(x))) } }
        levelBytes += d.count
        if levelBytes >= 1_920_000 {    // 10 s
            if !viewers.isEmpty { logLine("Mac sound, last 10 s: " + (peak < 10 ? "silent" : String(format: "peak %.0f dB", 20 * log10(Double(peak) / 32768)))) }
            peak = 0; levelBytes = 0
        }
        if pcm.count > 1_000_000 { pcm = Data(pcm.suffix(600_000)) }     // keep at least 3 s
        serveSound()
    }

    /// Sound apart from the video, about 100 ms at a time. After a pause in the network the viewer gets what it missed, in light pieces of
    /// up to half a second, so that it catches up quickly. It decides itself what is still worth playing.
    private func serveSound() {
        waitingSound.removeAll { w in
            let piece = 19_200, most = 480_000
            var from = w.from
            if from <= 0 || from > pcmEnd { from = max(pcmEnd - piece, pcmEnd - pcm.count) }
            else if pcmEnd - from > most { from = pcmEnd - most }
            guard pcmEnd - from >= piece else { return false }
            let stop = min(pcmEnd, from + 96_000), light = w.light || w.can && pcmEnd - from > 76_800
            let part = Data(pcm.suffix(pcmEnd - from).prefix(stop - from))
            reply(w.v, "200 OK", "application/octet-stream", light ? LightSound.pack(part) : part,
                  "X-Light: \(light ? 1 : 0)\r\nX-Room: \(health[w.ip]?.roomy ?? true ? 1 : 0)\r\nX-Next: \(stop)\r\nX-Film: \(pcmFilm - Double(pcmEnd - stop) / 192_000)\r\n")
            soundSent[w.ip] = ProcessInfo.processInfo.systemUptime
            return true
        }
    }

    /// Sound comes first: while a piece of it is held up in the network, pictures wait so that they do not slow it down more.
    private func soundIsLate(_ ip: String, _ most: Double) -> Bool {
        guard let at = soundSent[ip] else { return false }
        let t = ProcessInfo.processInfo.systemUptime - at
        return t > 0.25 && t < most
    }

    /// How much of the time the connection needs just to keep up with the video, from when each piece went out and the next was asked for.
    private func pieceLanded(_ ip: String) {
        guard var p = pieces[ip], p.at > 0 else { return }
        let t = max(0.001, ProcessInfo.processInfo.systemUptime - p.at)
        p.at = 0; p.count += 1
        p.load = p.load * 0.8 + min(3, t / max(0.03, p.seconds)) * 0.2
        p.sum = (p.sum.bytes * 0.8 + Double(p.bytes), p.sum.time * 0.8 + t)
        pieces[ip] = p
        health[ip, default: Health()].load = p.load
        if p.count >= 8, p.load > 0.85 {
            let kbps = p.sum.bytes * 8 / 1000 / p.sum.time
            pieces[ip] = nil
            logLine(String(format: "Smooth video: the connection barely keeps up, %.1f Mbps", kbps / 1000))
            health[ip, default: Health()].overloaded(kbps: kbps)
            adapt()
        }
    }

    // MARK: quick mode

    private func listenTo(_ v: Viewer, _ acc: Data) {
        v.c.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self, weak v] d, _, eof, err in
            guard let self, let v else { return }
            var buf = acc + (d ?? Data())
            guard let messages = WebSocket.take(&buf), !eof, err == nil else { return v.c.cancel() }
            for m in messages {
                switch m.opcode {
                case 1:
                    let id = ObjectIdentifier(v), text = String(decoding: m.body, as: UTF8.self)
                    if text == "pointer", let l = self.links[id] { l.pointer = true; self.sharePointer() }
                    else if text == "auto", let l = self.links[id] { l.auto = true; self.tell(l) }
                    else if text == "pause", let l = self.links[id] {       // smooth video has taken over
                        l.paused = true
                        if self.mouse.quick { self.tell(l) }                // the mouse moved in the meantime
                    } else if text == "resume", let l = self.links[id] {    // the video stopped: quick pictures again until it is back
                        l.paused = true; self.wake(l)
                    } else if text == "moves", let l = self.links[id] { l.moves = true }
                    else if text == "e", let l = self.links[id] {
                        guard l.asked > 0 else { break }
                        let t = min(1, ProcessInfo.processInfo.systemUptime - l.asked); l.asked = 0
                        l.wait = l.wait == 0 ? t : l.wait * 0.9 + t * 0.1
                    } else {        // "a", the number of the picture, and how long it took there
                        let w = text.dropFirst().split(separator: " ")
                        if let n = w.first.flatMap({ UInt32($0) }) { self.landed(id, n, w.count > 1 ? Double(w[1]).map { $0 / 1000 } : nil) }
                    }
                case 8: return v.c.cancel()
                case 9: v.c.send(content: WebSocket.frame(m.body, opcode: 10), completion: .contentProcessed { _ in })
                default: break
                }
            }
            self.listenTo(v, buf)
        }
    }

    /// The viewer has shown a message: learn from the time it took, and send what is next.
    private func landed(_ id: ObjectIdentifier, _ n: UInt32, _ there: Double? = nil) {
        guard let l = links[id], let i = l.flying.firstIndex(where: { $0.id == n }) else { return }
        let now = ProcessInfo.processInfo.systemUptime, m = l.flying[i], t = min(now - m.at, 2)
        l.flying.removeSubrange(0...i)
        l.trip = l.trip == 0 ? t : l.trip * 0.9 + t * 0.1
        behind[l.ip] = l.trip
        l.make = l.make * 0.9 + m.made * 0.1
        if let there { l.show = l.show * 0.9 + max(0, min(1, there)) * 0.1 }
        let small = health[l.ip]?.sizeMatters() ?? true     // else a smaller picture would only be uglier
        if !small { l.drop = 0 }
        if m.bytes > 30_000 { l.rate = l.rate * 0.8 + Double(m.bytes) / max(t, 0.005) * 0.2 }
        // One late picture is enough to go lighter right away; going back up takes several quick ones.
        if m.bytes > 20_000, m.at > l.dropAt {
            if t > 0.12 { if small { l.dropAt = now; l.fast = 0; if l.drop < 3 { l.drop += 1 } } }
            else if t < 0.06 { l.fast += 1; if l.fast >= 10 { l.fast = 0; l.drop = max(0, l.drop - 1) } }
        }
        if m.whole {
            l.large.total += t; l.large.count += 1
            if l.large.count >= 15 {
                let mean = l.large.total / Double(l.large.count)
                health[l.ip, default: Health()].pictures(seconds: mean)
                logLine(String(format: "Quick mode: big changes take %.0f ms, all changes %.0f ms, %.1f Mbps. ", mean * 1000, l.trip * 1000, l.rate * 8 / 1e6) + balance(l.ip))
                learned(l.ip); l.movedSquares = 0
                l.large = (0, 0)
                adapt()
            }
        }
        pump(l)
    }

    /// Auto mode: follow the mouse on the screen that is being cast.
    private func follow(_ now: Double) {
        guard links.values.contains(where: \.auto) else { return }
        motion.removeAll { now - $0 > 2 }
        let i = settings.mouseDemo ? MouseWatch.demo(now) : MouseWatch.read(settings.displayID)
        guard mouse.update(now, i, playing: motion.count >= 12) else { return }
        if !mouse.quick, still { still = false; otherSince = nil; adapt() }       // something plays: settle the size now, not in the middle of it
        logLine("Auto: " + (mouse.quick ? "mouse in use, going quick" : "watching, going smooth"))
        for l in links.values where l.auto { tell(l) }
    }

    /// Tells an auto viewer what to show. After a pause it gets the whole screen at once, without being asked.
    private func tell(_ l: QuickLink) {
        l.send(Data([0, 0, 0, 0, 0, 0, mouse.quick ? 1 : 0]))
        if mouse.quick { wake(l) }
    }

    private func wake(_ l: QuickLink) {
        guard l.paused else { return }
        l.paused = false; l.video = 0; l.flying = []; l.base = nil
        l.dirty = l.dirty.map { _ in true }
        pump(l)
    }

    private func captured(_ pb: CVPixelBuffer) {
        defer { screen = pb }
        guard !links.isEmpty else { return }
        let now = ProcessInfo.processInfo.systemUptime
        var marks = [Bool](repeating: false, count: cols * rows)
        if screen == nil || !Tiles.diff(screen!, pb, cols: cols, rows: rows, into: &marks) { marks = marks.map { _ in true } }
        let n = marks.reduce(0) { $0 + ($1 ? 1 : 0) }
        guard n > 0 else { return }
        if n * 25 > marks.count { motion.append(now) }      // enough for a small video, too much for a mouse or a cursor
        Tiles.edges(pb, cols: cols, rows: rows, only: marks, into: &edges)
        for l in links.values {
            for i in marks.indices where marks[i] { l.dirty[i] = true; l.runs[i] = now - l.movedAt[i] < 0.1 ? l.runs[i] + 1 : 0; l.movedAt[i] = now }
            l.changeAt = now
            // Large areas that keep changing are a video or an animation, whose sound should match.
            l.video = l.video * 0.95 + (n * 12 > marks.count ? 0.05 : 0)
        }
        screen = pb; screenAt = now
        pump()
    }

    /// This app's share of one processor core since the last question, in percent.
    private var cpuAt = 0.0, cpuUsed = 0.0, cpuShare = 0
    private func cpu() -> Int {
        var u = rusage(); getrusage(RUSAGE_SELF, &u)
        let used = Double(u.ru_utime.tv_sec + u.ru_stime.tv_sec) + Double(u.ru_utime.tv_usec + u.ru_stime.tv_usec) / 1e6
        let now = ProcessInfo.processInfo.systemUptime
        if now - cpuAt > 0.8 { if cpuAt > 0 { cpuShare = Int(((used - cpuUsed) / (now - cpuAt) * 100).rounded()) }; (cpuAt, cpuUsed) = (now, used) }
        return cpuShare
    }

    private func pump() { for l in links.values { ask(l); pump(l) } }

    /// A tiny question a few times a second while there is something to follow. Its answer tells how long the way takes without a picture.
    private func ask(_ l: QuickLink) {
        let now = ProcessInfo.processInfo.systemUptime
        guard l.moves, !l.paused, now - l.changeAt < 2, now - l.askedLast > 0.25, l.asked == 0 || now - l.asked > 1 else { return }
        l.asked = now; l.askedLast = now
        l.send(Data([0, 0, 0, 0, 0, 0, 5]))
    }

    private func pump(_ l: QuickLink) {
        let now = ProcessInfo.processInfo.systemUptime
        guard !l.paused else {
            if now - l.lastSend > 2 { l.lastSend = now; l.send(Data(count: 6)) }
            return
        }
        guard !l.busy, let pb = screen else { return }
        let onWay = l.flying.reduce(0) { $0 + $1.bytes }
        // Never queue much: whatever waits in the network is already old.
        if soundIsLate(l.ip, 1.5) { return }
        guard l.flying.count < 4, onWay < (lightFor.contains(l.ip) ? 10_000 : 24_000) || (l.flying.count < 2 && Double(onWay) < l.rate * 0.05) else { return }
        var marks = l.dirty, sharp = true, scale = 1.0, grade = 0.85, whole = false
        var count = marks.reduce(0) { $0 + ($1 ? 1 : 0) }
        var calm: [Bool] = [], text: [Bool] = []
        /// The given squares, those with the most text first, up to a number.
        func first(_ room: Int, _ ok: (Int) -> Bool) -> [Bool] {
            var out = [Bool](repeating: false, count: marks.count)
            for i in marks.indices.filter(ok).sorted(by: { textFirst && edges[$0] != edges[$1] ? edges[$0] > edges[$1] : $0 < $1 }).prefix(room) { out[i] = true }
            return out
        }
        if count > 0, now - l.polishAt > 0.25 {     // something keeps moving: still sharpen, bit by bit, what does not
            calm = first(16) { l.soft[$0] && !l.dirty[$0] && now - l.movedAt[$0] > 0.5 }
        }
        var copies: [(to: Tiles.Rect, dx: Int, dy: Int)] = []
        if !calm.contains(true), count > 0 {
            copies = move(l, pb, now, count)
            if !copies.isEmpty {
                marks = l.dirty; count = marks.reduce(0) { $0 + ($1 ? 1 : 0) }
                if count == 0 { marks[copies[0].to.y * cols + copies[0].to.x] = true; l.dirty = marks; count = 1 }      // every message holds a picture
            }
            l.base = pb
        }
        if calm.contains(true) {
            l.polishAt = now; marks = calm
        } else if count > 0 {
            if count * 10 > marks.count {       // much is moving: light now, sharp once it stops
                let p = Quality.pictures[min(pictureLevel(l.ip) + l.drop, Quality.pictures.count - 1)]
                (sharp, scale, grade, whole) = (false, Double(p.width) / 1920, p.quality, count * 3 > marks.count)
                // Text that just appeared or is being typed goes out sharp at once, as much as fits; what keeps moving stays light.
                if textFirst {
                    let room = l.drop > 1 ? 0 : l.drop > 0 ? 16 : Int(min(max(l.rate * 0.04 / 2000, 24), 160))
                    text = first(room) { l.dirty[$0] && l.runs[$0] < 3 && edges[$0] > 0.04 }
                }
            }
        } else if l.flying.isEmpty, now - l.changeAt > (textFirst ? 0.09 : 0.2), l.soft.contains(true) {
            // Sharpen in small portions, so that a new change never waits long.
            marks = first(Int(min(max(l.rate * 0.06 / 900, 20), 510))) { l.soft[$0] }
        } else {
            if now - l.lastSend > 2 { l.lastSend = now; l.send(Data(count: 6)) }        // "still here"
            return
        }
        // Light parts first and the sharp text on top of them, all in one message, so that nothing is ever shown half new.
        let some = text.contains(true)
        if some { for i in marks.indices where text[i] { marks[i] = false } }
        let rects = Tiles.cover(marks, cols: cols, rows: rows).map { ($0, sharp) } + (some ? Tiles.cover(text, cols: cols, rows: rows).map { ($0, true) } : [])
        for (r, good) in rects { for y in r.y..<r.y + r.h { for x in r.x..<r.x + r.w { l.dirty[y * cols + x] = false; l.soft[y * cols + x] = !good } } }
        l.busy = true
        let film = UInt32(max(0, pipeline.film(screenAt - 0.02) * 1000))      // labelled like the video, see tick()
        let match = !l.auto && l.video > 0.4 && now - loudAt < 1, w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        jpegQ.async {
            let key = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
            let image = CIImage(cvPixelBuffer: pb), space = CGColorSpace(name: CGColorSpace.sRGB)!
            var body = Data(), n: UInt8 = 0
            func put(_ v: Int, _ bytes: Int) { for i in 0..<bytes { body.append(UInt8(truncatingIfNeeded: v >> (8 * i))) } }
            for (r, good) in rects {
                let scale = good ? 1 : scale, grade = good ? 0.85 : grade
                let x = r.x * Tiles.size, y = r.y * Tiles.size, rw = min(r.w * Tiles.size, w - x), rh = min(r.h * Tiles.size, h - y)
                let out = CGRect(x: 0, y: 0, width: max(1, (Double(rw) * scale).rounded()), height: max(1, (Double(rh) * scale).rounded()))
                let part = image.cropped(to: CGRect(x: x, y: h - y - rh, width: rw, height: rh)).clampedToExtent()
                    .transformed(by: CGAffineTransform(translationX: CGFloat(-x), y: CGFloat(y + rh - h)))
                    .transformed(by: CGAffineTransform(scaleX: out.width / CGFloat(rw), y: out.height / CGFloat(rh))).cropped(to: out)
                guard let jpg = self.ci.jpegRepresentation(of: part, colorSpace: space, options: [key: grade]) else { continue }
                put(x, 2); put(y, 2); put(rw, 2); put(rh, 2); put(jpg.count, 4)
                body += jpg; n += 1
            }
            self.q.async {
                l.busy = false
                guard self.links[l.id] === l else { return }
                guard Int(n) == rects.count else { l.dirty = l.dirty.map { _ in true }; l.base = nil; return }
                var d = Data(); let id = l.next
                for i in 0..<4 { d.append(UInt8(truncatingIfNeeded: id >> (8 * UInt32(i)))) }
                d.append(match ? UInt8(min(255, 1 + l.trip * 200)) : 0)     // its likely age on arrival, in 5 ms steps
                ; d.append(n); d += body
                if !copies.isEmpty {        // done before the pictures are drawn
                    d.append(UInt8(copies.count))
                    for c in copies {
                        let x = c.to.x * Tiles.size, y = c.to.y * Tiles.size
                        for v in [x, y, min(c.to.w * Tiles.size, w - x), min(c.to.h * Tiles.size, h - y), x - c.dx, y - c.dy] { d.append(UInt8(truncatingIfNeeded: v)); d.append(UInt8(truncatingIfNeeded: v >> 8)) }
                    }
                }
                for i in 0..<4 { d.append(UInt8(truncatingIfNeeded: film >> (8 * UInt32(i)))) }     // the TV waits for the sound of this moment
                l.next += 1; l.lastSend = ProcessInfo.processInfo.systemUptime
                l.flying.append((id, d.count, now, whole, l.lastSend - now))
                l.send(d)
                self.pump(l)
            }
        }
    }

    /// Scrolled text or a dragged window is on the TV already, so the TV moves it itself and stays sharp. Takes those squares off the list.
    private func move(_ l: QuickLink, _ pb: CVPixelBuffer, _ now: Double, _ count: Int) -> [(to: Tiles.Rect, dx: Int, dy: Int)] {
        guard l.moves, count * 12 > l.dirty.count, now >= l.moveRest, let old = l.base, old !== pb else { return [] }
        /// Films never move as a whole; then look less often.
        func nothing() -> [(to: Tiles.Rect, dx: Int, dy: Int)] { l.moveFails = min(6, l.moveFails + 1); l.moveRest = now + 0.02 * pow(2, Double(l.moveFails)) - 0.03; return [] }
        guard let v = Tiles.shift(old, pb, cols: cols, rows: rows, only: l.dirty) else { return nothing() }
        let rects = Tiles.exact(Tiles.moved(old, pb, v.dx, v.dy, cols: cols, rows: rows, only: l.dirty), cols: cols, rows: rows, most: 6, dx: v.dx, dy: v.dy)
        let area = rects.reduce(0) { $0 + $1.area }
        guard area >= 12, area * 6 > count else { return nothing() }
        l.moveFails = 0; l.movedSquares += area
        let soft = l.soft
        for r in rects { for y in r.y..<r.y + r.h { for x in r.x..<r.x + r.w {
            // Only as sharp as what it was copied from.
            let px = x * Tiles.size - v.dx, py = y * Tiles.size - v.dy, h = CVPixelBufferGetHeight(pb)
            var was = false
            for a in [px, px + Tiles.size - 1] { for b in [py, min(py + Tiles.size, h) - 1] { was = was || soft[min(b / Tiles.size, rows - 1) * cols + min(a / Tiles.size, cols - 1)] } }
            l.soft[y * cols + x] = was; l.dirty[y * cols + x] = false
        } } }
        return rects.map { ($0, v.dx, v.dy) }
    }

    /// AAC in small MP4 pieces, about 0.1 s each.
    private func serveAAC() {
        waitingAAC.removeAll { w in
            guard let end = aac.last else { return false }
            let last = end.n
            let fresh = w.from <= 0 || w.from > last + 1 || w.from < aac[0].n, from = fresh ? max(aac[0].n, last - 9) : w.from
            guard last - from >= 4 else { return false }
            let base = w.from <= 0 ? from : w.base
            let run = FMP4.Run(track: 2, time: Int64(from - base) * 1024, samples: aac.filter { $0.n >= from }.map { .init(data: $0.data, duration: 1024, key: true) })
            let head = w.from <= 0 ? FMP4.initSegment(sps: [0, 66, 0, 30], pps: [0], width: 16, height: 16, video: false, audio: true) : []
            reply(w.v, "200 OK", "audio/mp4", Data(head + mp4.fragment([run])), "X-Next: \(last + 1)\r\nX-Base: \(base)\r\nX-Film: \(end.time - Double(last - base) * 1024 / 48000)\r\n")
            return true
        }
    }

    /// For browsers without WebSocket: single JPEGs on request. Lighter ones while the screen changes, then a sharp one when it stops.
    private func picture(_ pb: CVPixelBuffer, _ changed: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        lastPicture = now
        housekeeping()
        follow(now)
        if changed { for m in stills.values { m.dirty = true; m.sharpened = false }; changeAt = now }
        pump()
        servePictures()
        for (ip, m) in stills where now - m.asked < 6 && !m.busy {
            let sharp = !m.dirty && !m.sharpened && now - changeAt > 0.25
            guard m.dirty || sharp else { continue }
            m.dirty = false
            if sharp { m.sharpened = true }
            m.busy = true
            let level = pictureLevel(ip), p = sharp ? Quality.sharp(level) : Quality.pictures[level]
            jpegQ.async {
                let scale = CGFloat(p.width) / CGFloat(CVPixelBufferGetWidth(pb))
                let img = CIImage(cvPixelBuffer: pb).transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                let key = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
                let jpg = self.ci.jpegRepresentation(of: img, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, options: [key: p.quality])
                self.q.async {
                    m.busy = false
                    guard let jpg else { return }
                    self.jpegCount += 1
                    m.jpegs.append((self.jpegCount, now, sharp, jpg))
                    while m.jpegs.count > 1, now - m.jpegs[0].time > 1.5 { m.jpegs.removeFirst() }
                    self.servePictures()
                }
            }
        }
    }

    private func servePictures() {
        let now = ProcessInfo.processInfo.systemUptime
        waitingPictures.removeAll { w in
            let delay = now - loudAt < 3 ? w.delay : 0      // nothing to match while the Mac is silent
            guard let p = stills[w.v.ip]?.jpegs.last(where: { now - $0.time >= delay }) else { return false }
            guard p.n != served[w.id] , p.n > served[w.id, default: 0] || now - w.since > 2.5 else {
                // Nothing new: answer now and then anyway, so the viewer knows the Mac is there.
                guard now - w.since > 2.5 else { return false }
                reply(w.v, "200 OK", "image/jpeg", p.data)
                return true
            }
            if trips.count > 200 { trips = [:] }
            var t = trips[w.id] ?? (0, false, 0, 0)
            t.sentAt = now; t.sharp = p.sharp
            trips[w.id] = t
            if served.count > 200 { served = [:] }
            served[w.id] = p.n
            reply(w.v, "200 OK", "image/jpeg", p.data)
            return true
        }
    }
}

private func pairPage(_ title: String, _ text: String, _ more: String) -> Data {
    Data("""
    <!DOCTYPE html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><title>Beltoile</title>
    <style>html{font-size:5.2083vw;-webkit-text-size-adjust:100%}@media(min-aspect-ratio:16/9){html{font-size:9.259vh}}@media(max-aspect-ratio:1/1){html{font-size:12.5vw}}body{margin:0;background:#0b0d14;color:#d5d7de;font:.36rem/1.45 sans-serif;text-align:center;padding:14vh 8% 0}h1{font-size:.8rem;line-height:1.2;color:#fff;margin:0 0 .2rem}p{margin:0 0 .4rem}button,input{font:inherit;color:#111;background:#fff;border:0;border-radius:.16rem;padding:.16rem .5rem;outline:none}input{width:3rem;box-sizing:border-box;padding:.16rem;text-align:center;letter-spacing:.2em}button:focus,input:focus{box-shadow:0 0 0 .07rem #0a84ff}svg{width:1.3rem;height:1.3rem;margin:0 0 .25rem}#n{font-size:2.4rem;line-height:1.1;font-weight:bold;letter-spacing:.06em;color:#fff;margin:0 0 .4rem}#u{background:#2a2e3b;color:#fff}</style></head>
    <body><svg viewBox="0 0 100 100"><rect width="100" height="100" rx="23" fill="#296bdb"/><rect x="14" y="23" width="72" height="45" rx="6" fill="#fff"/><rect x="18" y="27" width="64" height="37" rx="3" fill="#1a295c"/><rect x="36" y="74" width="28" height="5" rx="2.5" fill="#fff"/></svg><h1>\(title)</h1><p id="p">\(text)</p>\(more)</body></html>
    """.utf8)
}
private let pairWait = """
<script>
var P=document.getElementById('p');
function get(u,cb){var x=new XMLHttpRequest();x.open('GET',u);x.timeout=5000;x.onerror=x.ontimeout=function(){cb('')};x.onload=function(){var s='';try{s=JSON.parse(x.responseText).s}catch(e){}cb(s)};x.send()}
function got(s){if(s==='yes')location.replace('/');else if(s==='no')location.replace('/pair');else if(s==='gone')location.replace('/pair/late');else if(s==='cookie')P.innerHTML='This browser blocks cookies. Allow them in its settings, then open this page again.';else return false;return true}
function ask(){get('/pair/state?'+Date.now(),function(s){if(!got(s))setTimeout(ask,1200)})}
function typed(){document.getElementById('u').style.display='none';document.getElementById('f').style.display='';document.getElementById('c').focus();P.innerHTML='Type the 4-digit code shown on the Mac, or click Allow there.'}
function send(){var c=document.getElementById('c'),t=c.value.replace(/[^0-9]/g,'');if(t.length!==4)return false;
 get('/pair/code/'+t+'?'+Date.now(),function(s){if(got(s))return;c.value='';if(s==='closed'){document.getElementById('f').style.display='none';P.innerHTML='Too many wrong codes. On the Mac, click Allow if it shows this number.'}else P.innerHTML=s==='wrong'?'That is not the code. Look at Beltoile on the Mac and try again.':'The Mac did not answer. Try again.'});return false}
setTimeout(ask,1200);
</script>
"""
private let pairCode = """
<button id="u" autofocus onclick="typed()">Use a code instead</button>
<form id="f" style="display:none" onsubmit="return send()"><input id="c" type="tel" maxlength="4" autocomplete="off" aria-label="Code" oninput="if(this.value.length===4)send()"> <button>OK</button></form>
"""

// Written in old-style JavaScript on purpose: TV browsers lag years behind.
/// Changes whenever the page does, so an open TV page can replace itself after an update.
private let pageVersion = String(viewerPage.utf8.reduce(UInt64(5381)) { $0 &* 33 &+ UInt64($1) }, radix: 36)
/// Where the page can be, best first. A TV looks for Macs on all of these.
private let webPorts: [UInt16] = [8080, 8090, 8888, 8000, 8181, 9090]
private let viewerPage = """
<!DOCTYPE html><html lang="en"@M@><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"><meta name="mobile-web-app-capable" content="yes"><meta name="apple-mobile-web-app-capable" content="yes"><meta name="theme-color" content="#000000"><link rel="manifest" href="@B@/app.webmanifest"><link rel="icon" type="image/png" href="@B@/icon.png?192"><link rel="apple-touch-icon" href="@B@/icon.png?192"><title>Beltoile</title>
<style>/* 1rem is 100 px on a 1920 x 1080 page. fit() keeps that share of the screen on every TV; these rules are the start value. */
html{font-size:5.2083vw;-webkit-text-size-adjust:100%}@media(min-aspect-ratio:16/9){html{font-size:9.259vh}}@media(max-aspect-ratio:1/1){html{font-size:12.5vw}}
html,body{margin:0;height:100%;background:#000;overflow:hidden}video,img,canvas{position:absolute;top:0;left:0;width:100%;height:100%;object-fit:contain}#ptr{width:0;height:0;object-fit:fill;will-change:transform;transition:none;animation:none;pointer-events:none}
/* Banners slide in at the top right, or at the bottom when the menu is at the top. */
#t{position:absolute;z-index:3;top:4%;right:3%;max-width:8.6rem;box-sizing:border-box;padding:.75em 1.3em .75em .85em;border-radius:1.5em;font:.25rem/1.35 sans-serif;color:#fff;text-align:left;opacity:0;transform:translateY(-.12rem)}
#t.in{opacity:1;transform:none}.an #t{transition:opacity .45s ease,transform .45s ease}.p1 #t{top:auto;bottom:4%;transform:translateY(.12rem)}.p1 #t.in{transform:none}
.s1 #t{font-size:.31rem}.s2 #t{font-size:.37rem}
/* Everyday news is a small quiet pill: an icon and two words. */
#t.mini{padding:.4em .95em .4em .5em;border-radius:1.3em;background:rgba(20,22,30,.5);box-shadow:none;border-color:transparent;font-size:.22rem}.s1 #t.mini{font-size:.27rem}.s2 #t.mini{font-size:.32rem}
#t.mini p{display:none}#t.mini b{font-weight:500}#t.mini #ti{width:1.7em;padding-right:.45em}#t.mini #ti svg{width:1.7em;height:1.7em;padding:.25em;background:none;color:#fff}#t.mini.in{opacity:.85}.up #t{left:3%;max-width:none}
#t div{display:table-cell;vertical-align:middle}#ti{width:2.7em;padding-right:.8em}#ti svg{display:block;box-sizing:border-box;width:2.7em;height:2.7em;padding:.55em;border-radius:50%;background:var(--a,#0a84ff);color:#fff}
#t.warn #ti svg{background:#ff9f0a;color:#111}#t.good #ti svg{background:#30d158;color:#111}#t b{display:block}#t p{margin:.1em 0 0;font-size:.9em;color:#dcdee5}#t p:empty{display:none}
#l{position:absolute;top:30%;left:0;right:0;text-align:center;font:.44rem sans-serif;color:#fff}#l p{margin:.22rem 0}
#o{position:absolute;top:0;left:0;right:0;bottom:0;background:#0b0d14;color:#d5d7de;font:.34rem/1.5 sans-serif;text-align:center;padding-top:16vh}
#o svg{width:4.4em;height:4.4em}#l svg{width:3.4em;height:3.4em}
#o h1{font-size:1.65em;color:#fff;margin:.24rem 0 .2rem}#o p{margin:.08rem 10%}
.s1 .row{padding:.5em .9em}.s2 .row{padding:.38em .9em}
.mac{box-sizing:border-box;width:15em;max-width:90%;margin:.35em auto;padding:.5em .9em;border-radius:.7em;background:rgba(255,255,255,.1);color:#fff;cursor:pointer;overflow:hidden;white-space:nowrap;text-overflow:ellipsis}.mac small{color:#c3c6d0;font-size:.75em;margin-left:.7em}
.mac.on{background:#fff;color:#111;box-shadow:0 0 0 .14em var(--a,#0a84ff)}.mac.on small{color:#444}
/* Two pictures to choose between, from the seat. The choice is made on the Mac. */
#k{position:absolute;z-index:5;top:0;left:0;right:0;bottom:0;background:#000;color:#fff;text-align:center;font:.36rem/1.3 sans-serif}#kc{position:absolute;top:0;left:0;width:100%;height:100%}
#k h2{position:absolute;left:0;right:0;top:4.500%;margin:0;font-size:.56rem}#kt{position:absolute;left:0;right:0;bottom:3%;margin:0;color:#d5d7de}
.kn{position:absolute;top:79%;width:45.500%}.kn b{display:inline-block;width:1.25em;height:1.25em;line-height:1.25;border-radius:50%;background:#fff;color:#111;font-size:.62rem;vertical-align:middle}.kn span{margin-left:.5em;vertical-align:middle}#k1{left:3.500%}#k2{right:3.500%}
/* Developer info sits in the corner, as far from the side as from the top. Its corners and those of the cards in it share one center. */
#d{position:absolute;z-index:2;top:.45rem;left:.45rem;width:25em;box-sizing:content-box;padding:.75em;border-radius:2em;font:.22rem/1.4 sans-serif;color:#fff;pointer-events:none}.p1 #d{top:auto;bottom:.45rem}
#dh{padding:.15em .6em .55em;overflow:hidden;white-space:nowrap}#dh b{font-weight:600}#dh span{float:right;color:#c3c6d0;font-size:.82em;line-height:1.7}#dg{position:static;display:block;width:25em;height:14.5em}#dt{margin:0;padding:.7em .8em .2em;font:.72em/1.5 monospace;color:#dcdee5;white-space:pre-wrap;word-wrap:break-word}
.dv.cu #m{text-align:right;right:3%}
/* The menu floats like glass. Old TV browsers cannot blur what is behind, so light edges and a soft tint stand in for it. */
.g{background:rgba(34,36,44,.93);background:linear-gradient(160deg,rgba(56,60,72,.93),rgba(32,34,42,.94) 45%,rgba(22,24,30,.95));box-shadow:inset 0 .02rem 0 rgba(255,255,255,.28),inset 0 0 0 .01rem rgba(255,255,255,.14),0 .24rem .7rem rgba(0,0,0,.55)}
.k1 .g{background:rgba(16,18,24,.8)}.k2 .g{background:#1c1c1e}
#m{position:absolute;left:0;right:0;bottom:6%;text-align:center;font:.3rem/1.3 sans-serif;color:#fff}
.p1 #m{bottom:auto;top:6%}.s1 #m{font-size:.36rem}.s2 #m{font-size:.42rem}
#mp{display:inline-block;max-width:94%;box-sizing:border-box;padding:1em 1.3em 1.1em;border-radius:1.5em;text-align:left}
#mh0{overflow:hidden;padding:0 .4em .7em}#mt{float:left;font-weight:bold}#mc{float:right;color:#e4e5ea;padding-left:2em}
#mh,#mw{padding:.75em .4em 0;color:#e4e5ea;min-height:1.3em}#mw,#mf{width:0;min-width:100%;box-sizing:border-box}#mf{overflow:hidden}#mv{float:right;padding:.95em .5em 0 1.5em;font-size:.8em;color:#d5d7de}#mh{overflow:hidden}#mw{color:#ffd27a}
#r0{white-space:nowrap}#r0 button{display:inline-block;vertical-align:top;width:7.4em;height:6.8em;margin:0 .22em;padding:.4em .2em;border:0;border-radius:1em;background:rgba(255,255,255,.13);color:#fff;font:inherit;outline:none;cursor:pointer}
#r0 svg{display:block;margin:0 auto .45em;width:1.9em;height:1.9em}#r0 span{display:block;font-size:.87em}
#r0 b{display:block;font-size:.87em;font-weight:normal;color:#e4e5ea;min-height:1.3em}#r0 [data-hot] b{font-weight:bold;color:#fff}#r0 button.on b{color:#111}
#r0 [data-hot] svg{color:var(--a,#0a84ff)}#r0 .w{display:none}#r0 [data-hot] .w{display:inline}#r0 [data-hot] .x{display:none}
#r0 button.on{background:#fff;color:#111;box-shadow:0 0 0 .14em var(--a,#0a84ff),0 .14rem .34rem rgba(0,0,0,.5);transform:scale(1.07)}
.row{overflow:hidden;box-sizing:border-box;width:23.6em;max-width:100%;margin:.22em 0;padding:.62em .9em;border-radius:.8em;background:rgba(255,255,255,.09);cursor:pointer}.row span{float:left}.row b{float:right;font-weight:normal;color:#e4e5ea}
.row i{display:inline-block;width:.8em;height:.8em;margin-right:.4em;border-radius:50%;background:var(--a,#0a84ff);vertical-align:-.06em;box-shadow:0 0 0 .02rem rgba(255,255,255,.6)}
.row.on{background:#fff;color:#111;box-shadow:0 0 0 .14em var(--a,#0a84ff)}.row.on b{color:#111;font-weight:bold}
.an #r0 button,.an .row{transition:transform .16s ease-out,background-color .12s}
.an #mp{animation:rise .2s ease-out}@keyframes rise{from{opacity:0;transform:translateY(.24rem)}to{opacity:1;transform:none}}
@media (prefers-reduced-motion:reduce){.an #t{transition:none}.an #mp{animation:none}.an #r0 button,.an .row{transition:none}}
/* Upright or narrow pages: buttons take several lines. */
.up #r0{white-space:normal;text-align:center}.up #r0 button{margin:.22em}.up #d{left:.3rem;top:.3rem}
/* The first thing to do on this TV: large, in the middle, and it stays. After a while it moves to the corner. */
#a{position:absolute;z-index:4;top:0;left:0;right:0;bottom:0;background:rgba(0,0,0,.45);text-align:center;color:#fff;font:.34rem/1.35 sans-serif;cursor:pointer}
#ac{position:absolute;top:50%;left:50%;-webkit-transform:translate(-50%,-50%);transform:translate(-50%,-50%);padding:.42rem .75rem .5rem;border-radius:.6rem;white-space:nowrap}
#ac svg{display:block;height:4.8rem;width:4.1rem;margin:0 auto .22rem}#ac b{display:block;font-size:.62rem;line-height:1.2}#ac span{color:#e4e5ea}
.s1 #a{font-size:.4rem}.s2 #a{font-size:.46rem}
#a.sm{background:none;pointer-events:none}#a.sm #ac{top:auto;left:auto;right:3%;bottom:5%;-webkit-transform:none;transform:none;padding:.16rem .4rem .16rem .2rem;border-radius:.4rem;text-align:left}
#a.sm #ac>*{display:inline-block;vertical-align:middle}#a.sm svg{height:1.4rem;width:1.2rem;margin:0 .1rem 0 0}#a.sm b{font-size:.3rem;margin-right:.16rem}#a.sm span{font-size:.25rem}
.up #ac{white-space:normal;width:80%;box-sizing:border-box}
#hand{transform:translate(0,0)}.an #hand{animation:hand 2s ease-in-out infinite}.an #okb{animation:okb 2s ease-in-out infinite}#okr{opacity:0}.an #okr{animation:okr 2s ease-out infinite}
@keyframes hand{0%,18%,82%,100%{transform:translate(15px,17px)}42%,56%{transform:translate(0,0)}}
@keyframes okb{0%,38%,62%,100%{fill:#fff}44%,56%{fill:var(--a,#0a84ff)}}
@keyframes okr{0%,44%{opacity:0;stroke-width:9}48%{opacity:.95;stroke-width:7}80%,100%{opacity:0;stroke-width:1}}
@media (prefers-reduced-motion:reduce){.an #hand,.an #okb,.an #okr{animation:none}}
</style></head>
<body><div id="l"><svg width="150" height="150" viewBox="0 0 100 100"><defs><linearGradient id="g" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#296bdb"/><stop offset="1" stop-color="#1a295c"/></linearGradient></defs><rect width="100" height="100" rx="23" fill="url(#g)"/><rect x="14" y="23" width="72" height="45" rx="6" fill="#fff"/><rect x="18" y="27" width="64" height="37" rx="3" fill="#121a38"/><rect x="36" y="73" width="29" height="5" rx="2.5" fill="#fff"/><path d="M41.500 32V57L47.500 52L51 60.500L56 58L52 50H60Z" fill="#fff"/></svg><p>Beltoile</p></div><video id="v" muted playsinline></video><canvas id="c" width="1920" height="1080" style="visibility:hidden"></canvas><img id="i" alt="" style="visibility:hidden"><img id="j" alt="" style="visibility:hidden"><canvas id="vg" width="16" height="9" style="visibility:hidden"></canvas><img id="ptr" alt="" style="visibility:hidden"><div id="t" class="g in" role="status" aria-live="polite"><div id="ti"></div><div><b id="s">Connecting to your Mac</b><p id="sp"></p></div></div>
<div id="o" style="display:none"><svg width="150" height="150" viewBox="0 0 100 100"><defs><linearGradient id="g2" x1="0" y1="0" x2="0" y2="1"><stop offset="0" stop-color="#296bdb"/><stop offset="1" stop-color="#1a295c"/></linearGradient></defs><rect width="100" height="100" rx="23" fill="url(#g2)"/><rect x="14" y="23" width="72" height="45" rx="6" fill="#fff"/><rect x="18" y="27" width="64" height="37" rx="3" fill="#121a38"/><rect x="36" y="73" width="29" height="5" rx="2.5" fill="#fff"/><path d="M41.500 32V57L47.500 52L51 60.500L56 58L52 50H60Z" fill="#fff"/></svg><h1 id="oh"></h1><p id="o1"></p><p id="o2"></p><p id="o3"></p><div id="ol"></div></div>
<div id="d" class="g" style="display:none"><div id="dh"><span></span><b></b></div><canvas id="dg"></canvas><pre id="dt"></pre></div><div id="m" style="display:none"><div id="mp" class="g"><div id="mh0"><span id="mt"></span><span id="mc"></span></div><div id="r0"><button id="b0"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M4 9V4h5M20 9V4h-5M4 15v5h5M20 15v5h-5"/></svg><span></span><b></b></button><button id="b1"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M4 9.500v5h3.500L12 18.500v-13L7.500 9.500z"/><path class="w" d="M15.500 9a4 4 0 0 1 0 6M18 6.500a8 8 0 0 1 0 11"/><path class="x" d="M16 9.500l5 5M21 9.500l-5 5"/></svg><span></span><b></b></button><button id="b2"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M13 3L5 14h6l-1 7 8-11h-6z"/></svg><span></span><b></b></button><button id="b3"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M4 7h9M17 7h3M4 17h3M11 17h9"/><circle cx="15" cy="7" r="2"/><circle cx="9" cy="17" r="2"/></svg><span></span><b></b></button><button id="b4"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round"><path d="M10 4H5v16h5M10 12h10M16.500 8.500L20 12l-3.500 3.500"/></svg><span></span><b></b></button></div><div id="r1" style="display:none"></div><div id="mf"><div id="mv"></div><div id="mh"></div></div><div id="mw"></div></div></div>
<div id="a" style="display:none"><div id="ac" class="g"><svg viewBox="30 0 140 164"><rect x="38" y="4" width="56" height="140" rx="17" fill="#2b2e38" stroke="#9aa0b0" stroke-width="2"/><circle cx="52" cy="18" r="4" fill="#ff5a4d"/><circle cx="66" cy="58" r="23" fill="#3c404d" stroke="#6d7385" stroke-width="1.500"/><path d="M66 38.500l3.500 4h-7zM66 77.500l3.500-4h-7zM46.500 58l4-3.500v7zM85.500 58l-4-3.500v7z" fill="#c9ccd4"/><circle id="okr" cx="66" cy="58" r="17" fill="none" stroke="#fff"/><circle id="okb" cx="66" cy="58" r="11.500" fill="#fff"/><text x="66" y="61.500" font-size="9.500" font-weight="bold" font-family="sans-serif" text-anchor="middle" fill="#14161c">OK</text><g fill="#5a6070"><circle cx="52" cy="96" r="4.500"/><circle cx="66" cy="96" r="4.500"/><circle cx="80" cy="96" r="4.500"/><circle cx="52" cy="112" r="4.500"/><circle cx="66" cy="112" r="4.500"/><circle cx="80" cy="112" r="4.500"/></g><g id="hand"><g transform="translate(71 63) rotate(-38)" stroke="#14161c" stroke-width="2" stroke-linejoin="round"><path d="M-8 9a8 8 0 0 1 16 0v31c0-9 14-8 14 1 1-8 13-7 13 2 1-7 12-5 12 3v26c0 16-9 25-24 25h-9c-9 0-14-4-19-12l-15-25c-5-9 6-15 12-7z" fill="#fff"/><path d="M8 40v14M22 41v13M35 43v11" fill="none" stroke-linecap="round"/><path d="M-4.500 9.500a4.500 4.500 0 0 1 9 0v3h-9z" fill="#d9dce6" stroke="none"/></g></g></svg><b id="ab"></b><span id="as"></span></div></div>
<div id="k" style="display:none"><canvas id="kc"></canvas><h2>Which looks more natural?</h2><div class="kn" id="k1"><b>1</b><span></span></div><div class="kn" id="k2"><b>2</b><span></span></div><p id="kt">Stay in your usual seat, and choose 1 or 2 on the Mac.</p></div>
<script>
var base=location.pathname.replace(/\\/+$/,''),v=document.getElementById('v'),im=document.getElementById('i'),t=document.getElementById('t'),s=document.getElementById('s');
var gen=0,simple=false,stop=null,hideTimer=0,soundOn=false,armed=false;
function note(m){try{var x=new XMLHttpRequest();x.open('GET',base+'/note?'+encodeURIComponent(m));x.send()}catch(e){}}
// Banners, one at a time. id: a newer one with the same id replaces the older. ms 0: stays until cleared.
// rank 0: nice to know, 1: important, 2: always shown. While the menu is open they wait, or are dropped when only nice to know.
var ICON={bolt:'<path d="M13 3L5 14h6l-1 7 8-11h-6z"/>',play:'<rect x="3" y="5" width="18" height="14" rx="2.500"/><path d="M10 9.500v5l4.500-2.500z"/>',tv:'<rect x="3" y="4.500" width="18" height="12" rx="2"/><path d="M8.500 20h7"/>',
 wifi:'<path d="M3 9.500a13 13 0 0 1 18 0M6.200 13a8.500 8.500 0 0 1 11.600 0M9.300 16.300a4 4 0 0 1 5.400 0M12 19.500v.01"/>',warn:'<path d="M12 4L2.800 20h18.400zM12 10v4.500M12 17.300v.01"/>',good:'<path d="M5 12.500l4.500 4.500L19 7.500"/>'};
var cur={id:'link',ms:0,rank:2},line=[],curTimer=0;
function icon(k){el('ti').innerHTML='<svg viewBox="0 0 24 24" fill="none" stroke="currentColor" stroke-width="2" stroke-linecap="round" stroke-linejoin="round">'+ICON[k]+'</svg>'}
function banner(id,kind,title,text,ms,rank){if(rank<(LOOK.tell||0)||!rank&&!armed)return;var b={id:id,kind:kind,title:title,text:text,ms:ms,rank:rank,at:Date.now()};
 line=line.filter(function(x){return x.id!==id});
 if(shown()||off){if(rank&&!off)line.push(b);return}
 if(!cur||cur.id===id||rank>cur.rank||id==='mode'&&!cur.rank){if(cur&&cur.id!==id&&cur.rank)line.unshift(cur);return put(b)}
 line.push(b);if(line.length>3)line.shift()}
function put(b){cur=b;clearTimeout(curTimer);icon(b.kind);s.textContent=b.title;el('sp').textContent=b.text||'';t.className='g'+(b.rank?'':' mini')+(b.kind==='warn'||b.kind==='good'?' '+b.kind:'');t.style.display='block';fitBanner();
 t.offsetWidth;t.className+=' in';if(b.ms)curTimer=setTimeout(done,b.ms)}
function done(){clearTimeout(curTimer);cur=null;t.className=t.className.replace(' in','');curTimer=setTimeout(function(){t.style.display='none';next()},LOOK.anim?480:0)}
function next(){if(cur||shown()||off)return;var b;while(b=line.shift())if(!b.ms||Date.now()-b.at<(b.rank?60000:6000))return put(b)}
function clear(id){line=line.filter(function(x){return x.id!==id});if(cur&&cur.id===id)done()}
function hush(all){clearTimeout(curTimer);if(cur&&cur.rank&&!all)line.unshift(cur);cur=null;if(all)line=[];t.style.display='none'}
function fitBanner(){if(t.style.display!=='none')squeeze(t,t,PW*(PH>PW?0.94:0.6),PH*0.4)}
// The connection as the person sees it. new: not yet connected, ok, lost: the network failed, player: only the video stopped.
var state0='new',lateN=0,lateAt=0,waitAt=0,waitN=0,modeAt=0,sizeAt=0,tall0=0;
function live(){el('l').style.visibility='hidden';if(state0==='ok')return;var was=state0;state0='ok';
 if(!armed){clear('link');press()}
 else if(was==='new')banner('link','tv','Connected to your Mac',ext?'This TV is the second screen.':'This TV shows a copy of its screen.',4000,0);
 else banner('link','good',was==='player'?'Video is playing again':'Connected again','',2500,1);
 if(cur&&cur.id==='link'&&!cur.ms)done();
 var a=last&&last.app;try{var o=localStorage.getItem('app');if(a){if(o&&o!==a)banner('app','good','Beltoile was updated','Now version '+a+'.',4000,0);localStorage.setItem('app',a)}}catch(e){}}
// Browsers allow sound and full screen only after a press, so the page has to ask for one.
var askedAt=0;
function press(){var a=el('a'),on=!armed&&state0==='ok'&&!off&&!bye&&!shown()&&!SEAT&&!choosing;if(!on){a.style.display='none';return}
 if(!askedAt)askedAt=Date.now();var snd=!last||last.sound!==false;el('ab').textContent=TV?'Press OK':/Android|iPhone|iPad/.test(navigator.userAgent)?'Tap the screen':'Click anywhere';
 el('as').textContent=(TV?'on the remote ':'')+(snd?'for full screen and sound':'for full screen');a.className=Date.now()-askedAt>30000?'sm':'';a.style.display='block'}
function trouble(player){if(state0==='new')return;state0=player?'player':'lost';
 banner('link','warn',player?'Restarting the video':'Connection interrupted',player?'It stopped on this TV. Just a moment.':'Trying to reach the Mac again.',0,1)}
function modeNow(q){var d=Date.now();if(state0!=='ok')return;modeAt=d;
 if(q)banner('mode','bolt','Quick mode','You are using the mouse. Fast response.',2200,0);else banner('mode','play','Smooth video','Best picture, with matched sound.',2000,0)}
// Every 10 s: is the Mac there, is this page current, and is there advice to show?
var errs=0;window.onerror=function(m,u,l){if(errs++<5)note('page error: '+m+' at line '+l)};
var VER='@V@',off=false,misses=0,last=null,tipText='',tipAt=0,el=function(i){return document.getElementById(i)};
function hi(cb){var x=new XMLHttpRequest(),done=false;function fin(o){if(!done){done=true;cb(o,x.status)}}
 x.open('GET',base+'/hi?'+Date.now());x.timeout=4000;x.onerror=x.ontimeout=function(){fin(null)};
 x.onload=function(){var o=null;if(x.status===200)try{o=JSON.parse(x.responseText)}catch(e){}if(o){last=o;knowMac(o);fresh(o);angleIs(o.angle)}fin(o)};x.send()}
function reload(){try{if(Date.now()-(+sessionStorage.getItem('re')||0)<60000)return;sessionStorage.setItem('re',Date.now())}catch(e){return}location.reload()}
var ac=window.applicationCache;
if(ac)ac.addEventListener('updateready',function(){try{ac.swapCache()}catch(e){}reload()});
// TVs start their screensaver unless a video plays, and quick mode only draws. So a silent black video plays behind the picture while the
// Mac casts. It comes from a tiny drawing and needs no decoder: old TVs often have just one, and smooth video needs that.
var dozer=null,dozeN=0;
function awake(){var on=!off&&!bye&&state0!=='new',c,x;
 if(!on){if(dozer&&!dozer.paused)dozer.pause();return}
 if(!dozer){c=document.createElement('canvas');if(!c.captureStream||!('srcObject' in v)){if(!dozeN++)note('awake: not possible');return}
  c.width=c.height=16;dozer=document.createElement('video');dozer.muted=true;dozer.setAttribute('playsinline','');x=dozer.ink=c.getContext('2d');x.fillRect(0,0,16,16);
  dozer.srcObject=c.captureStream(5);dozer.addEventListener('playing',function(){if(dozeN<1)note('awake: on');dozeN=1});document.body.insertBefore(dozer,document.body.firstChild)}
 dozer.ink.fillStyle=dozer.ink.fillStyle==='#000000'?'#010101':'#000000';dozer.ink.fillRect(0,0,16,16);
 if(dozer.paused){x=dozer.play();if(x&&x['catch'])x['catch'](function(){})}}
setInterval(awake,2000);
function fresh(o){if(o.v===VER)return;if(ac&&ac.status!==0)try{ac.update();return}catch(e){}reload()}
// The Mac does not know this device, or has disconnected it: go and ask.
function lost(o,code){if(bye)return;if(code===403||code===404){picRun++;gen++;quiet();if(stop)stop();location.replace('/pair');return}
 if(!off){seatClose();choosing=false;found=[];msel=0;off=true;gen++;picRun++;quiet();if(stop)stop();hush(true);if(state0!=='new')state0='lost'}
 var a=['Not connected to the Mac','On the Mac, open Beltoile and click Start Casting.','Check that the Mac is awake and on the same network as this TV.','If Beltoile shows a different address, open that one here.'];
 if(o)a=['Waiting for the Mac\\'s picture','The Mac is connected but is not sending a picture yet.','Wake the Mac\\'s screen, or stop and start casting again.',''];
 else if(code===404)a=['Casting was restarted','Beltoile now uses another address.','Open the address it shows on the Mac.',''];
 if(choosing)return;
 el('oh').textContent=a[0];el('o1').textContent=a[1];el('o2').textContent=a[2];el('o3').textContent=a[3];el('o').style.display='block';if(!o){seek();seekKnown()}macList();fitOff()}
function back(){off=false;clearTimeout(goTimer);seeking=0;if(choosing)macList();else{el('ol').innerHTML='';el('o').style.display='none'}begin(last)}
// Auto unless the person chose otherwise. A choice in the menu is remembered.
var ext=false;
var mode='auto',modeTimer=0,canAuto=!!(window.WebSocket&&window.Blob&&window.DataView&&(window.MediaSource||window.WebKitMediaSource)&&!/[?&](whole|simple)/.test(location.search));
function want(){var m='';try{m=localStorage.getItem('pm'+(ext?1:0))||''}catch(e){}if(m==='quick'||m==='smooth')return m;return canAuto?'auto':ext?'quick':'smooth'}
function setMode(m){mode=m;try{localStorage.setItem('pm'+(ext?1:0),m)}catch(e){}clearTimeout(modeTimer);modeTimer=setTimeout(function(){if(off)return;
 if(m==='auto'){autoStart();banner('mode','tv','Auto mode','Quick while you use the mouse, smooth when you stop.',4500,0)}
 else if(m==='quick'){simple=false;pictures('chosen in menu');banner('mode','bolt','Quick mode','Best for working.',3000,0)}else{smooth();banner('mode','play','Smooth video','Best for films.',3000,0)}
 if(shown()){label();hint()}},900)}
// Auto: quick while the mouse is used on the cast screen, smooth when it rests and something plays. The Mac decides.
// The one on top (c: canvas, v: video) stays until the other has a picture, so nothing goes black in between.
var auto=false,top0='',link=null,turnNo=0,heard=true;
function tellMac(x){try{link.send(x)}catch(e){}}
function reveal(){covering=false;top0='c';cv.style.visibility='visible';paint();im.style.visibility=el('j').style.visibility='hidden';mute();settle()}
function endVideo(){covering=false;if(stop)stop();stop=null;eye=null;gen++;try{v.pause()}catch(e){}v.muted=true;v.style.display='none'}
function settle(){if(!auto||!simple)return;if(heard)v.muted=true;if(heard&&top0==='c')endVideo()}
function autoStart(){thaw();auto=true;mode='auto';simple=true;top0='';heard=true;turnNo++;glide=0;rests=0;restTill=0;hiccups=0;endVideo();cv.style.visibility=im.style.visibility=el('j').style.visibility='hidden';var run=++picRun;
 if(!armed)soundOn=false;note('auto: quick');tiles(run);sound()}
function turn(q){
 if(q){if(simple)return;simple=true;var n=++turnNo;note('auto: quick');modeNow(true);
  if(top0==='c'){glide=0;if(flow)flow.go();endVideo();if(!ctx&&!tele)sound()}
  else{heard=!soundOn||!!ear;if(!ear)sound();setTimeout(function(){if(n!==turnNo)return;heard=true;if(top0==='c')settle();else reveal()},1500)}}
 else{if(!simple){if(top0==='v')tellMac('pause');return}
  simple=false;turnNo++;extra=0;v.muted=true;v.style.display='';video()}
 if(shown()){label();hint()}}
// One player carries the sound through both modes, so there is never a second copy to repeat or skip. Only its delay changes:
// the sound and the quick pictures fall back a little slower than normal until they are level with the smooth video, and then it is shown.
// All of this is counted in film time, the Mac's own clock. ear: the moment being heard, eye: the moment the video shows.
var glide=0,joinT=0,ear=null,eye=null,eyeOff=null,flow=null,early=null,drawn=0;
function wall(){return (window.performance&&performance.now?performance.now():Date.now())/1000}
function seen(){var f=eye?eye():null;if(f===null)return eyeOff=null;var o=f-wall();eyeOff=eyeOff===null||Math.abs(o-eyeOff)>0.12?o:eyeOff+(o-eyeOff)*0.1;return eyeOff+wall()}
function following(){return auto&&!simple&&!!eye}
// The video on top is loading or waiting: the sound goes on as it was, instead of running ahead and having to come back.
function resting(){return auto&&!simple&&top0==='v'&&(v.paused||seen()===null)}
function mute(){v.muted=!soundOn||(auto&&(top0!=='v'||!!ctx||!!tele))}
function onTop(){if(!auto||simple||top0==='v'||glide)return;if(!ear)return swap(0);glide=wall();early=null;clearInterval(joinT);var lost=0;
 joinT=setInterval(function(){if(!glide||!auto||simple)return clearInterval(joinT);
  var e=ear?ear():null,f=seen(),d=e===null||f===null?null:e-f+sync/1000,t=wall()-glide;if(d===null)lost++;else lost=0;
  if(d!==null&&t>1.2&&Math.abs(d)<(t>8?0.06:0.02)||lost>30||t>12){clearInterval(joinT);swap(d)}},50)}
// Smooth video is level with what is heard: show it.
function swap(d){var t=glide?wall()-glide:0,f=seen(),pic=drawn&&f!==null?((drawn-f)*1000).toFixed(0)+' ms':'unknown';glide=0;top0='v';paintSoon();cv.style.visibility='hidden';if(flow)flow.drop();tellMac('pause');mute();
 note('auto: smooth');note('joined after '+t.toFixed(1)+'s, apart '+(d===null?'unknown':(d*1000).toFixed(0)+' ms')+', picture '+pic);modeNow(false)}
function leaveAuto(){if(auto)note('auto: off');auto=false;glide=0;turnNo++}
function plain(run){if(!auto)return frames(run);leaveAuto();canAuto=false;mode=want();simple=false;if(mode==='quick')pictures('no socket');else smooth()}
function begin(o){ext=!!(o&&o.ext);mode=/[?&]simple/.test(location.search)?'quick':want();if(mode==='auto')autoStart();else if(mode==='quick'){simple=false;pictures(ext?'second screen':'preferred')}else smooth()}
function check(){hi(function(o,code){
  if(o&&o.live){misses=0;if(off)back();advise(o)}
  else if(off||++misses>=2)lost(o,code);
  setTimeout(check,off||misses?3000:10000)})}
var TITLE={network:'Slow connection',player:'Picture lowered for this TV',stalled:'Smooth video stopped'};
// A new version of the Mac app: said once on each TV, and only when nothing else is on top.
var toldNew='';
function newVersion(o){if(!o['new']||toldNew===o['new']||!armed||shown())return;toldNew=o['new'];try{if(localStorage.getItem('toldNew')===toldNew)return;localStorage.setItem('toldNew',toldNew)}catch(e){}
 banner('new','good','Beltoile '+toldNew+' is available','Open Beltoile on '+(o.macName||'the Mac')+' and click Update.',10000,1)}
function advise(o){newVersion(o);var x=o.tip,d=Date.now();
 if(!x){if(tipText){tipText='';clear('net');banner('net','good','Connection is good again','Full quality is back.',3500,0)}
  // Late without being slow enough for advice: say so when it lasts.
  lateN=simple&&o.late>0.3?lateN+1:0;if(lateN>1&&d-lateAt>300000){lateAt=d;banner('late','wifi','The picture is running late','About '+o.late.toFixed(1)+' s behind. The Mac is sending lighter pictures.',6000,1)}return}
 if(x===tipText&&d-tipAt<900000)return;tipText=x;tipAt=d;banner('net',o.why==='network'?'wifi':'warn',TITLE[o.why]||'For a better picture',x,9000,1)}
// What this TV does itself, counted all the time and shown by Developer info.
var W0={n:0,by:0,moved:0,dec:0,draw:0,late:0,re:0,last:'',snd:'none yet',vid:'',size:''},mark={},tickAt=Date.now();
setInterval(function(){var d=Date.now();W0.late+=Math.max(0,d-tickAt-100);tickAt=d},100);
function since(name){var a=mark[name],d=Date.now(),b={t:d,n:W0.n,by:W0.by,dec:W0.dec,draw:W0.draw,late:W0.late};mark[name]=b;if(!a||d<=a.t)return null;
 var s=(d-a.t)/1000,n=b.n-a.n;return {rate:n/s,mbps:(b.by-a.by)*8/1e6/s,dec:n?(b.dec-a.dec)/n:0,draw:n?(b.draw-a.draw)/n:0,busy:Math.min(100,(b.late-a.late)/s/10)}}
since('note');
function work(x){return 'unpack '+x.dec.toFixed(0)+' ms, draw '+x.draw.toFixed(1)+' ms, page busy '+x.busy.toFixed(0)+'%'}
var ctx=null,gain=null,soundRun=0,picRun=0;
var soundLag=0,sync=0,SID=Math.random().toString(36).slice(2,10);try{sync=Math.max(-400,Math.min(400,+localStorage.getItem('sync')||0))}catch(e){}
var tele=null,audioFails=0;
// A sound player that is closed while it starts answers with an error nobody needs.
function mild(p){if(p&&p['catch'])p['catch'](function(){})}
function quiet(){soundLag=0;ear=null;soundRun++;if(tele){try{tele.pause();tele.removeAttribute('src');tele.load()}catch(e){}tele=null}if(ctx&&ctx.close)try{mild(ctx.close())}catch(e){}ctx=gain=null}
function sound(){quiet();var run=soundRun,AC=window.AudioContext||window.webkitAudioContext;if(!AC||audioFails>1||/[?&]aac/.test(location.search))return aacSound(run);
 var step='open';try{ctx=new AC();step='gain';gain=ctx.createGain();gain.gain.value=soundOn?1:0;step='connect';gain.connect(ctx.destination)}
 catch(e){note('Web Audio '+e.name+' at '+step+': '+e.message);audioFails++;quiet();run=soundRun;setTimeout(function(){if((simple||auto)&&run===soundRun)sound()},800);return}
 var pos=0,at=0,gaps=0,lead=0.15,played=0,told=0,lastT=-1,movedAt=Date.now(),me=ctx;
 // light: a quarter of the data, for slow connections. It starts that way, and goes back to it at the first sign of trouble.
 // lead: how much sound is kept in hand. It grows when the network is uneven and shrinks again when it has been calm.
 var light=true,calmAt=Date.now(),calmFor=20000,wentUp=0,rest0=0,jumpAt=0,ended=false,rise=false,slow=false,roomy=false,fails=0,leadAt=Date.now();
 function rough(){var w=Date.now();calmAt=leadAt=w;if(!light){light=true;calmFor=w-wentUp<120000?Math.min(calmFor*3,960000):60000;note('sound: light')}}
 // Start over with a new player: some TVs stop theirs for good after a pause in the sound.
 function again(why,ms){if(run!==soundRun)return;note('sound restart: '+why);soundRun++;ear=null;setTimeout(function(){if((simple||auto)&&run+1===soundRun)sound()},ms)}
 var reel=Reel(),film=0,segs=[],fast=false,fix=false,late=me.outputLatency||me.baseLatency||0;
 function filmOf(n){return film-(reel.end-n)/48000}
 function hears(){var t=me.currentTime-late,i;for(i=segs.length-1;i>=0;i--){var g=segs[i];if(t>=g.at)return t<g.at+g.len+0.02?g.a+(g.b-g.a)*(t-g.at)/g.len:null}return null}
 var beat=setInterval(function(){if(run!==soundRun)return clearInterval(beat);pump()},60);
 function ask(){if(run!==soundRun)return;var x=new XMLHttpRequest();x.open('GET',base+'/pcm?'+pos+'&z='+(light?1:0)+'&'+Date.now());x.responseType='arraybuffer';x.timeout=8000;
  x.onerror=x.ontimeout=function(){if(run!==soundRun)return;rough();if(++fails>3)again('no reply',1500);else setTimeout(ask,300)};
  x.onload=function(){if(run!==soundRun)return;if(x.status!==200)return again('http '+x.status,x.status===404?10000:1500);
   fails=0;pos=+x.getResponseHeader('X-Next');var xf=+x.getResponseHeader('X-Film');roomy=x.getResponseHeader('X-Room')==='1';try{play(x.getResponseHeader('X-Light')==='1'?unpack(x.response):new Int16Array(x.response),xf)}catch(e){return again(e.name+' '+e.message,1500)}setTimeout(ask,0)};x.send()}
 function play(d,xf){var f=d.length>>1,now=me.currentTime,w=Date.now();if(now!==lastT){lastT=now;movedAt=w}
  if(me.state==='suspended'){movedAt=w;return}if(!f)return;
  if(w-movedAt>2500)return again('player stopped at '+now.toFixed(1)+'s, '+me.state,100);
  var left=(reel.end-reel.at)/48000+Math.max(0,at-now);
  if(played&&(left<0.06||f>16800)){rough();if(left<0.06&&lead<0.8)lead+=0.05}
  else{if(!roomy)calmAt=w;if(light&&w-calmAt>calmFor){light=false;wentUp=calmAt=w;note('sound: full')}if(w-leadAt>60000&&lead>0.15){leadAt=w;lead-=0.05}}
  reel.put(d,pos/4-f);film=xf;pump()}
 // Hand over the next 0.35 s only, so a change of speed is heard soon.
 function pump(){if(me.state==='suspended'||!reel.end)return;var now=me.currentTime,F=2400,l,r,stock,off,b,want,p0,jump;
  while(at-now<0.35){stock=(reel.end-reel.at)/48000+Math.max(0,at-now);want=lead+0.1+Math.max(0,sync)/1000;
   if(at<now+0.02){if(at&&stock<0.05)return;if(at){gaps++;rough();if(lead<0.8)lead=Math.min(0.8,lead+0.15);note('sound short, '+gaps+' gaps, keeps '+lead.toFixed(2)+'s');want=lead+0.1+Math.max(0,sync)/1000}
    at=now+(following()?0.05:Math.max(0.03,want-stock));rise=!!played;ended=false}
   // off: how far the sound is ahead of where it should be, in seconds. Ahead is stretched, behind is shortened, the pitch stays.
   jump=false;var w1=Date.now(),still=resting(),f=following()&&!still?seen():null,pause=0,ease=0.15;if(!still)rest0=0;else if(!rest0)rest0=w1;
   if(still&&w1-rest0<10000)off=0;
   else if(f!==null){off=filmOf(reel.at)-(f+at-now+late-sync/1000);if(Math.abs(off)>(glide?0.015:0.035))fix=true;else if(Math.abs(off)<0.012)fix=false;if(!fix)off=0;jump=Math.abs(off)>1.4;if(!glide)ease=0.08}
   else{if(stock>want+0.25)fast=true;else if(stock<want+0.05)fast=false;if(stock<want-0.2)slow=true;else if(stock>want-0.05)slow=false;off=fast||slow?want-stock:0;jump=off<-1}
   if(jump&&w1-jumpAt<3000)jump=false;
   // The sound to go back to may be gone after a pause in the network. Then wait for the picture in silence: repeating what is left stutters.
   if(jump&&off>0&&(reel.at-reel.from)/48000<off){pause=Math.min(3,off);jump=false;off=0}
   b=me.createBuffer(2,F,48000);l=b.getChannelData(0);r=b.getChannelData(1);p0=reel.at;var n=F;
   if(!reel.take(l,r,F,Math.round(off*48000),jump,ease)){if(ended||at-now>0.1)break;n=reel.last(l,r,F);if(!n)break;ended=true}
   if(jump||pause){jumpAt=w1;note(pause?'sound waits '+pause.toFixed(2)+'s':'sound jumped '+off.toFixed(2)+'s')}
   if(rise){rise=false;for(var i=0;i<480;i++){l[i]*=i/480;r[i]*=i/480}}
   if(pause)for(var i=0;i<480;i++){l[F-1-i]*=i/480;r[F-1-i]*=i/480}
   var o=me.createBufferSource();o.buffer=b;o.connect(gain);o.start(at);segs.push({at:at,len:n/48000,a:filmOf(p0),b:filmOf(reel.at)});if(segs.length>60)segs.shift();ear=hears;
   if(!heard&&!played){var tn=turnNo;setTimeout(function(){if(tn===turnNo){heard=true;settle()}},Math.max(0,(at-now)*1000))}
   at+=n/48000;played+=n/48000;if(ended){rise=true;break}if(pause){at+=pause;rise=true}}
  stock=(reel.end-reel.at)/48000+at-now;soundLag=soundLag*0.95+stock*0.05;W0.sn=stock;W0.snd='Web Audio'+(light?', light':'')+', '+stock.toFixed(2)+' s behind, '+gaps+' gaps';
  var w=Date.now();if(w-told>10000){told=w;note('sound playing, rate '+me.sampleRate+' played '+played.toFixed(1)+'s ahead '+stock.toFixed(2)+'s gaps '+gaps+(light?' light':'')+(soundOn?'':' (off)'))}}
 ask()}
// The light sound: 4 bits a sample, see Sources/LightSound.swift.
var ST=[7,8,9,10,11,12,13,14,16,17,19,21,23,25,28,31,34,37,41,45,50,55,60,66,73,80,88,97,107,118,130,143,157,173,190,209,230,253,279,307,337,371,408,449,494,544,598,658,724,796,876,963,1060,1166,1282,1411,1552,1707,1878,2066,2272,2499,2749,3024,3327,3660,4026,4428,4871,5358,5894,6484,7132,7845,8630,9493,10442,11487,12635,13899,15289,16818,18500,20350,22385,24623,27086,29794,32767],MV=[-1,-1,-1,-1,2,4,6,8];
function unpack(b){var u=new Uint8Array(b),n=Math.max(0,u.length-8),o=new Int16Array(2*n),c,i,g,a,k,s,m;
 for(c=0;c<2;c++){g=(u[4*c]|u[4*c+1]<<8)<<16>>16;a=u[4*c+2];
  for(i=0;i<n;i++){k=c?u[8+i]>>4:u[8+i]&15;s=ST[a];m=s>>3;if(k&4)m+=s;if(k&2)m+=s>>1;if(k&1)m+=s>>2;g=k&8?g-m:g+m;if(g>32767)g=32767;else if(g<-32768)g=-32768;a+=MV[k&7];if(a<0)a=0;else if(a>88)a=88;o[2*i+c]=g}}
 return o}
// The last seconds of sound. It can be played a little slower or faster at the same pitch, by repeating or leaving out
// single waves (5 to 25 ms) where the sound matches itself best.
function Reel(){var N=288000,A=new Float32Array(N),B=new Float32Array(N),X=480,me={from:0,end:0,at:0},credit=0;
 function m(n){n%=N;return A[n]+B[n]}
 function like(p,L,st){var ab=0,aa=1e-9,bb=1e-9,j,a,b;for(j=0;j<X;j+=st){a=m(p+j);b=m(p+j-L);ab+=a*b;aa+=a*a;bb+=b*b}return aa+bb<1e-4?1:ab/Math.sqrt(aa*bb)}
 function pick(p,dir,most){var best=-2,L=0,k,c;for(k=240;k<=most;k+=4){c=like(p,dir*k,4);if(c>=best){best=c;L=k}}
  var k0=L;for(k=Math.max(240,k0-3);k<=Math.min(most,k0+3);k++){c=like(p,dir*k,2);if(c>best){best=c;L=k}}return best<0.6&&credit<1800?0:L}
 me.put=function(d,n0){var f=d.length>>1,i,k;if(n0!==me.end){me.from=me.end=me.at=n0;credit=0}
  for(i=0;i<f;i++){k=(n0+i)%N;A[k]=d[2*i]/32768;B[k]=d[2*i+1]/32768}me.end=n0+f;me.from=Math.max(me.from,me.end-N)};
 // Fills l and r with F frames. off: frames ahead (above 0, repeat some) or behind (below 0, leave some out).
 // The very end of what there is, fading out, so that running dry does not click.
 me.last=function(l,r,F){var n=Math.min(F,me.end-me.at),q=Math.min(n,960),i,k,g;for(i=0;i<n;i++){k=(me.at+i)%N;g=Math.min(1,(n-i)/q);l[i]=A[k]*g;r[i]=B[k]*g}me.at+=n;return n};
 me.take=function(l,r,F,off,jump,ease){var p=me.at,L=0,i,a,b,w,dir=off>0?1:-1;if(p<me.from)p=me.at=me.from;if(p+F>me.end)return false;
  if(jump)L=Math.max(p+F+X-me.end,Math.min(p-me.from,off));
  else if(off){credit=Math.min(1800,credit+F*ease);var most=Math.min(1200,credit,Math.abs(off)*1.1)|0;
   if(credit>=600||most<credit)if(most>=240&&(dir>0?p-most>=me.from:p+most+F+X<=me.end)){L=dir*pick(p,dir,most);credit-=Math.abs(L)}}
  else credit=0;
  for(i=0;i<F;i++){b=(p+i-L)%N;if(L&&i<X){a=(p+i)%N;w=i/X;l[i]=A[a]*(1-w)+A[b]*w;r[i]=B[a]*(1-w)+B[b]*w}else{l[i]=A[b];r[i]=B[b]}}
  me.at=p+F-L;return true};
 return me}
// The Mac's mouse pointer, drawn here the moment it moves. Places and sizes come in sixteenths of a pixel of the 1920 x 1080 picture.
var ptr=el('ptr'),MP=null,mpX=0,mpY=0,mpOn=false,mpAt=0,mpUrl='';
function pointIs(d,b){MP={x:d.getUint16(7,true),y:d.getUint16(9,true),w:d.getUint16(11,true),h:d.getUint16(13,true)};if(mpUrl)URL.revokeObjectURL(mpUrl);
 mpUrl=URL.createObjectURL(new Blob([new Uint8Array(b,15)],{type:'image/png'}));ptr.src=mpUrl;pointDraw()}
function pointAt(x,y,on){mpX=x;mpY=y;mpOn=!!on;mpAt=Date.now();pointDraw()}
function pointDraw(){var see=mpOn&&MP&&!off&&PW&&(top0==='c'||top0==='v'&&auto&&Date.now()-mpAt<3000);if(!see){if(ptr.style.visibility!=='hidden')ptr.style.visibility='hidden';return}
 var k=Math.min(PW/1920,PH/1080),t='translate('+((PW-1920*k)/2+(mpX-MP.x)/16*k).toFixed(2)+'px,'+((PH-1080*k)/2+(mpY-MP.y)/16*k).toFixed(2)+'px)';
 ptr.style.width=(MP.w/16*k).toFixed(2)+'px';ptr.style.height=(MP.h/16*k).toFixed(2)+'px';ptr.style.webkitTransform=t;ptr.style.transform=t;if(ptr.style.visibility!=='visible')ptr.style.visibility='visible'}
// Rests out of sight while a film plays, and goes when the connection does.
setInterval(function(){if(ptr.style.visibility==='visible'){if(!link||link.readyState!==1)mpOn=false;pointDraw()}},500);
// Viewing angle, done here when this TV is quick enough: the picture on top (canvas or video) is drawn once more through WebGL
// with the same correction as Sources/Angle.swift. The Mac says from which moment of the film its pictures come uncorrected.
var AN=null,SOFT={soft:1,level:0,tx:0,ty:0,n:-7,raw:true,was:true,from:0},loss=0,sharpAt=0,sharpN=-1,glS=null,angleN=0,vg=el('vg'),gl=null,bent=-1,vgCan=0,slow=0,tries=0,againAt=0,cost=0,keepTill=0,glWhy='',glP=null,trying=false,soon=false,loopOn=false,paints=0,shownAt=-1;
var angleText=null,newsT=0;
var modeAsk=null;
function angleIs(a){if(!a)return;if(modeAsk!==null&&a.modeN>modeAsk&&a.mode)setMode(a.mode==='auto'&&!canAuto?'quick':a.mode);modeAsk=a.modeN||0;seatShow(a.two);if(angleText!==null&&a.text!==angleText&&!SEAT)banner('angle','tv','Viewing angle',a.text,2500,1);angleText=a.text;var had=AN;angleN=a.n;AN=a.level?a:had===SOFT?SOFT:null;if(!AN){if(had)hideAngle();return}
 if(AN!==SOFT&&vgCan&&a.can!==vgCan)note(vgCan>0?'angle: tv ok '+cost.toFixed(1)+' ms':'angle: tv slow');paintSoon();loop()}
// Smooth video that is smaller than the screen gets its edges back, as long as this TV has power to spare. Called with every report.
// It never draws brighter or darker than the spots around, so there are no halos. A TV that loses pictures by it goes without for a day.
function soften(lost){var on=AN===SOFT,want=!off&&!simple&&v.videoHeight>0&&v.videoHeight<Math.min(PW,1920)*9/16*0.95&&!SEAT;
 if(on&&vgCan>0&&lost>Math.max(0.08,loss+0.05)){try{localStorage.setItem('sharpOff',Date.now())}catch(e){}sharpAt=Date.now()+86400000;note('sharpen: off, pictures lost '+(lost*100).toFixed(0)+'%');AN=null;return hideAngle()}
 if(on&&!want){AN=null;hideAngle();note('sharpen: not needed')}
 if(!on){loss=lost;if(want&&!AN&&lost<0.05&&Date.now()>sharpAt&&vgCan>=0){AN=SOFT;paintSoon();loop()}}}
try{sharpAt=(+localStorage.getItem('sharpOff')||0)+86400000}catch(e){}
function onScreen(){if(off)return null;if(auto)return top0==='v'?v:top0==='c'?cv:null;return simple?(cv.style.visibility==='visible'?cv:null):v}
function isRaw(){if(!AN)return false;if(AN===SOFT)return onScreen()===v;var x=onScreen(),f=x===v?seen():drawn;return f===null||f>=AN.from?AN.raw:AN.was}
function hideAngle(){if(vg.style.visibility!=='hidden')vg.style.visibility='hidden'}
function glStart(){if(gl)return !gl.isContextLost();var o={alpha:false,depth:false,stencil:false,antialias:false,preserveDrawingBuffer:false},i;
 try{gl=vg.getContext('webgl',o)||vg.getContext('experimental-webgl',o)}catch(e){}if(!gl){glWhy=': no context';return false}
 var w=Math.min(1920,Math.round((PW>PH?PW:PH)*(window.devicePixelRatio||1)))||1920;vg.width=w;vg.height=Math.round(w*9/16);gl.viewport(0,0,vg.width,vg.height);
 var hp=gl.getShaderPrecisionFormat(gl.FRAGMENT_SHADER,gl.HIGH_FLOAT),P=gl.createProgram();
 function add(t,x){var h=gl.createShader(t);gl.shaderSource(h,x);gl.compileShader(h);if(!gl.getShaderParameter(h,gl.COMPILE_STATUS))glWhy+=': '+gl.getShaderInfoLog(h);gl.attachShader(P,h)}
 add(gl.VERTEX_SHADER,'attribute vec2 a;varying vec2 u;void main(){u=vec2(a.x+1.,1.-a.y)*.5;gl_Position=vec4(a,0.,1.);}');
 add(gl.FRAGMENT_SHADER,'precision '+(hp&&hp.precision>0?'highp':'mediump')+' float;varying vec2 u;uniform sampler2D t;uniform vec3 p,s;void main(){vec3 c=texture2D(t,u).rgb;if(s.z>0.){vec3 a=texture2D(t,u+vec2(s.x,0.)).rgb,b=texture2D(t,u-vec2(s.x,0.)).rgb,d=texture2D(t,u+vec2(0.,s.y)).rgb,e=texture2D(t,u-vec2(0.,s.y)).rgb;c=clamp(c+s.z*(c-(a+b+d+e)*.25),min(c,min(min(a,b),min(d,e))),max(c,max(max(a,b),max(d,e))));}float g=exp2(p.x*max(0.,1.+dot(p.yz,u*2.-1.)));gl_FragColor=vec4(pow(c,vec3(g)),1.);}');
 gl.linkProgram(P);if(!gl.getProgramParameter(P,gl.LINK_STATUS)){glWhy=(glWhy+': '+gl.getProgramInfoLog(P)+' error '+gl.getError()).slice(0,300);return false}gl.useProgram(P);
 gl.bindBuffer(gl.ARRAY_BUFFER,gl.createBuffer());gl.bufferData(gl.ARRAY_BUFFER,new Float32Array([-1,-1,3,-1,-1,3]),gl.STATIC_DRAW);var at=gl.getAttribLocation(P,'a');gl.enableVertexAttribArray(at);gl.vertexAttribPointer(at,2,gl.FLOAT,false,0,0);
 var T=[gl.TEXTURE_MIN_FILTER,gl.LINEAR,gl.TEXTURE_MAG_FILTER,gl.LINEAR,gl.TEXTURE_WRAP_S,gl.CLAMP_TO_EDGE,gl.TEXTURE_WRAP_T,gl.CLAMP_TO_EDGE];gl.bindTexture(gl.TEXTURE_2D,gl.createTexture());for(i=0;i<8;i+=2)gl.texParameteri(gl.TEXTURE_2D,T[i],T[i+1]);
 gl.uniform1i(gl.getUniformLocation(P,'t'),0);glP=gl.getUniformLocation(P,'p');glS=gl.getUniformLocation(P,'s');bent=-1;sharpN=-1;
 vg.addEventListener('webglcontextlost',function(e){e.preventDefault();giveUp('lost')});return true}
// Draws one picture. With timed, it waits until the graphics chip is done and returns the milliseconds it all took.
function bend(){gl.uniform3f(glP,AN.level,AN.tx,AN.ty);bent=AN.n}
function drawAngle(x,timed){var w=wall();if(bent!==AN.n)bend();var z=x===v&&v.videoHeight<vg.height*0.95?v.videoHeight:0;if(z!==sharpN){sharpN=z;gl.uniform3f(glS,z?1/v.videoWidth:0,z?1/z:0,z?0.9:0)}gl.texImage2D(gl.TEXTURE_2D,0,gl.RGB,gl.RGB,gl.UNSIGNED_BYTE,x);gl.drawArrays(gl.TRIANGLES,0,3);
 if(timed)gl.readPixels(0,0,1,1,gl.RGBA,gl.UNSIGNED_BYTE,new Uint8Array(4));return (wall()-w)*1000}
// The Mac needs a moment to take over, so carry on until its corrected pictures arrive.
function giveUp(why){vgCan=-1;againAt=Date.now()+600000*Math.pow(2,Math.min(4,tries++));keepTill=Date.now()+(why==='lost'||!why.indexOf('no graphics')?0:5000);if(keepTill<=Date.now())hideAngle();note((AN===SOFT?'sharpen: off, ':'angle: tv slow ')+why);if(AN===SOFT){AN=null;hideAngle()}}
// Can this TV do it without falling behind? Time real pictures, out of sight.
function tryAngle(){if(trying||vgCan||!AN)return;var x=onScreen();if(!x||(x===v&&v.readyState<2))return;trying=true;var L=[];
 try{if(!glStart()){trying=false;gl=null;return giveUp('no graphics'+glWhy)}}catch(e){trying=false;return giveUp(e.name)}
 requestAnimationFrame(function step(){var y=onScreen();if(!AN){trying=false;return}
  try{if(y)L.push(drawAngle(y,true));else{trying=false;return}}catch(e){trying=false;return giveUp(e.name)}
  if(L.length<14)return requestAnimationFrame(step);
  trying=false;L=L.slice(4).sort(function(a,b){return a-b});cost=L[5];if(cost<=8&&L[8]<=16){vgCan=1;slow=0;note((AN===SOFT?'sharpen: on, ':'angle: tv ok ')+cost.toFixed(1)+' ms')}else giveUp(cost.toFixed(1)+' ms')})}
function paintSoon(){if(!AN||soon)return;soon=true;requestAnimationFrame(function(){soon=false;paint()})}
function paint(){if(!AN)return hideAngle();if(vgCan<0&&Date.now()>againAt)vgCan=0;if(!vgCan)return tryAngle();
 var x=onScreen();if(vgCan<0&&Date.now()>keepTill||!x||!isRaw()||(x===v&&v.readyState<2))return hideAngle();
 try{var check=++paints%30===0,c=drawAngle(x,check)}catch(e){return giveUp(e.name)}
 if(vg.style.visibility!=='visible')vg.style.visibility='visible';
 if(check&&vgCan>0){cost+=(c-cost)*0.3;slow=c>14?slow+1:0;if(slow>3)giveUp(c.toFixed(1)+' ms')}}
// Smooth video has a new picture about every 33 ms. Where the browser cannot say when, look at every screen refresh.
function loop(){if(loopOn)return;loopOn=true;var n=0,from=wall(),late=0,cb=!!v.requestVideoFrameCallback;
 function go(){if(cb&&onScreen()===v&&!v.paused)v.requestVideoFrameCallback(turnOver);else requestAnimationFrame(turnOver)}
 function turnOver(){if(!AN){loopOn=false;return hideAngle()}var x=onScreen(),t=v.currentTime;
  if(x!==v){shownAt=-1;n=0;from=wall();if(!vgCan||vg.style.visibility==='visible'&&!isRaw())paintSoon();return setTimeout(go,100)}
  if(cb||shownAt<0||Math.abs(t-shownAt)>(cost<5?0.012:0.03)){shownAt=t;paint()}
  // Too few refreshes while a video plays means the extra work is holding the TV up.
  n++;var s=wall()-from;if(s>4){late=vgCan>0&&!v.paused&&!document.hidden&&vg.style.visibility==='visible'&&n/s<20?late+1:0;n=0;from=wall();if(late>1&&vgCan>0){late=0;giveUp('few pictures')}}
  go()}
 go()}
// Choosing how strong the correction has to be. The Mac asks, this page only shows picture 1 and 2; Back on the remote ends it.
var SEAT=null,seatGone=0;
function seatShow(c){if(!c||c.n===seatGone)return seatClose();if(off||SEAT&&SEAT.n===c.n)return;if(!SEAT){if(custom)customize(false);if(shown())hide();if(choosing)macClose();note('compare: shown')}
 SEAT=c;el('k').style.display='block';el('k1').lastChild.textContent=c.last?'Original':'';el('k2').lastChild.textContent=c.last?'Adjusted':'';press();try{seatDraw()}catch(e){note('compare: '+e.message)}cursor()}
function seatClose(){if(!SEAT)return;SEAT=null;el('k').style.display='none';cursor();press()}
function seatEnd(){seatGone=SEAT.n;seatClose();var x=new XMLHttpRequest();x.open('GET',base+'/seat?stop');x.send()}
// A small scene with what washes out first: faces, evening light, dark clothes, and steps from black to white.
function scene(x,X,Y,w,h){function box(c,a,b,d,e){x.fillStyle=c;x.fillRect(X+a*w,Y+b*h,d*w,e*h)}function dot(c,a,b,d,e){x.fillStyle=c;x.beginPath();x.save();x.translate(X+a*w,Y+b*h);x.scale(d*w,e*w);x.arc(0,0,1,0,7);x.restore();x.fill()}
 var g=x.createLinearGradient(0,Y,0,Y+h*0.7);g.addColorStop(0,'#1f3a68');g.addColorStop(0.55,'#a4637a');g.addColorStop(1,'#f0b070');x.save();x.beginPath();x.rect(X,Y,w,h);x.clip();x.fillStyle=g;x.fillRect(X,Y,w,h);
 dot('#ffe2a0',0.78,0.36,0.06,0.06);dot('#4c4a66',0.2,0.95,0.45,0.3);dot('#383c55',0.8,0.98,0.5,0.28);box('#20283a',0,0.72,1,0.28);
 dot('#26222c',0.3,0.84,0.17,0.17);dot('#1a2a2c',0.62,0.86,0.17,0.17);box('#c98f6c',0.27,0.55,0.06,0.12);box('#70452e',0.59,0.57,0.06,0.12);
 dot('#2a1c18',0.3,0.42,0.094,0.105);dot('#e2ad88',0.3,0.46,0.075,0.092);dot('#15110f',0.62,0.44,0.094,0.105);dot('#875539',0.62,0.48,0.075,0.092);
 for(var i=0;i<4;i++)box(['#3a3442','#322e3a','#2f4043','#253638'][i],i<2?0.24:0.56,0.76+i%2*0.05,0.12,0.02);
 for(i=0;i<12;i++){var v=Math.round(i*255/11);box('rgb('+v+','+v+','+v+')',i/12,0.9,1/12+0.002,0.1)}x.restore()}
// The same sum as ViewingAngle.level in Sources/Angle.swift, worked out once for every 16 dots.
function seatDraw(){if(!SEAT)return;var c=el('kc'),x=c.getContext('2d'),W=Math.min(1280,Math.round(PW)),H=Math.round(W*PH/PW),w=Math.round(W*0.455),h=Math.round(H*0.6),Y=Math.round(H*0.17),z=16;c.width=W;c.height=H;x.fillStyle='#000';x.fillRect(0,0,W,H);
 for(var n=0;n<2;n++){var X=n?W-w-Math.round(W*0.035):Math.round(W*0.035);scene(x,X,Y,w,h);var L=SEAT.two[n];if(!L)continue;var I=x.getImageData(X,Y,w,h),D=I.data,T=[];
  for(var b=0;b<h;b+=z)for(var a=0;a<w;a+=z){var g=Math.pow(2,L*Math.max(0,1+SEAT.tx*(2*(X+a+z/2)/W-1)+SEAT.ty*(2*(Y+b+z/2)/H-1))),i,j,k;for(i=0;i<256;i++)T[i]=Math.round(255*Math.pow(i/255,g));
   for(j=b;j<Math.min(h,b+z);j++)for(i=a;i<Math.min(w,a+z);i++){k=(j*w+i)*4;D[k]=T[D[k]];D[k+1]=T[D[k+1]];D[k+2]=T[D[k+2]]}}
  x.putImageData(I,X,Y)}}
// A saved page can find Macs that are casting, also after the network gave them other addresses. Nothing answers for the whole network,
// so it asks the nearby addresses one by one: the ones it knows first, then this TV's own network, then the usual home networks.
var found=[],msel=0,seeking=0,seekAt=0,sweeps=0,choosing=false,goTimer=0,myMac=null,PORTS='@P@'.split(',').map(Number),USUAL=['192.168.0','192.168.1','192.168.2','192.168.100','10.0.0','172.20.10'];
try{myMac=JSON.parse(localStorage.getItem('mac')||'null')}catch(e){}
function listOn(){return choosing||off&&found.length>0}
function knowMac(o){if(!o.mac||myMac&&myMac.id===o.mac&&myMac.name===o.macName)return;myMac={id:o.mac,name:o.macName};try{localStorage.setItem('mac',JSON.stringify(myMac))}catch(e){}}
function ownNets(cb){var out=[],m=/^(\\d+\\.\\d+\\.\\d+)\\.\\d+$/.exec(location.hostname),R=window.RTCPeerConnection||window.webkitRTCPeerConnection,over=false,pc;
 function add(n){if(/^(10\\.|192\\.168\\.|172\\.(1[6-9]|2\\d|3[01])\\.)/.test(n)&&out.indexOf(n)<0)out.push(n)}
 function end(){if(over)return;over=true;if(m)add(m[1]);try{pc.close()}catch(e){}cb(out)}
 if(!R)return end();
 try{pc=new R({iceServers:[]});pc.createDataChannel('x');pc.onicecandidate=function(e){if(!e.candidate)return;var a=/ (\\d+\\.\\d+\\.\\d+)\\.\\d+ \\d+ typ host/.exec(e.candidate.candidate);if(a)add(a[1])};
  pc.createOffer(function(d){pc.setLocalDescription(d,function(){},function(){})},function(){})}catch(e){return end()}
 setTimeout(end,1200)}
function seek(){if(seeking||!listOn()&&!off)return;var run=seeking=++seekAt;macList();ownNets(function(own){if(run!==seeking)return;var usual=USUAL.filter(function(n){return own.indexOf(n)<0}),jobs=[],i,p,n,busy=0,dead={},skip=sweeps++%3!==2;
  if(location.port&&PORTS.indexOf(+location.port)<0)PORTS.unshift(+location.port);
  for(p=0;p<PORTS.length;p++)jobs.push(location.hostname+':'+PORTS[p]);
  function sweep(net,port,far){for(var h=1;h<255;h++)jobs.push(net+'.'+h+':'+port+(far?':far':''))}
  for(p=0;p<PORTS.length;p++)for(n=0;n<own.length;n++)sweep(own[n],PORTS[p]);
  for(p=0;p<PORTS.length;p++)for(n=0;n<usual.length;n++)sweep(usual[n],PORTS[p],true);
  function ask(){while(busy<32&&jobs.length&&run===seeking){var j=jobs.shift().split(':');if(!((skip||j[2])&&dead[j[0]]))one(j[0]+':'+j[1])}if(!jobs.length&&!busy&&run===seeking){seeking=0;macList();setTimeout(function(){if(off||choosing)seek()},20000)}}
  // An address that stays silent has nobody there, so its other ports are skipped. Some firewalls stay silent too: every third round asks all.
  function one(at){busy++;var x=new XMLHttpRequest(),over=false,t0=Date.now();function end(){if(over)return;over=true;busy--;if(x.status===0&&Date.now()-t0>1300)dead[at.split(':')[0]]=1;ask()}
   x.open('GET','http://'+at+'/who');x.timeout=1500;x.onerror=x.ontimeout=end;x.onload=function(){var o=null;try{o=JSON.parse(x.responseText)}catch(e){}if(o&&(o.beltoile||o.tellybeam||o.castmirror)&&run===seeking)macFound(at,o);end()};try{x.send()}catch(e){end()}}
  ask()})}
// Between the rounds: a Mac that starts casting again is mostly where it was, perhaps on another port.
function seekKnown(){PORTS.forEach(function(p){var at=location.hostname+':'+p,x=new XMLHttpRequest();if(at===location.host)return;x.open('GET','http://'+at+'/who');x.timeout=2500;
 x.onload=function(){var o=null;try{o=JSON.parse(x.responseText)}catch(e){}if(o&&(o.beltoile||o.tellybeam||o.castmirror)&&off)macFound(at,o)};try{x.send()}catch(e){}})}
function macFound(at,o){// One Mac can answer at two addresses, but on two ports it is two copies of the app.
 for(var i=0;i<found.length;i++)if(found[i].id===o.id&&found[i].at.split(':')[1]===at.split(':')[1])return;if(found.length>4)return;found.push({at:at,id:String(o.id),name:String(o.name||'Mac').slice(0,40)});note('found a Mac');
 // The Mac used before has only moved to another address: go there without asking, unless the person is choosing.
 if(off&&!choosing&&myMac&&myMac.id===o.id&&at!==location.host){clearTimeout(goTimer);goTimer=setTimeout(function(){if(off&&!choosing)macOpen(at)},4000)}
 macList()}
function macOpen(at){if(bye)return;if(at===location.host&&!off){if(choosing)macClose();return}clearTimeout(goTimer);location.replace('http://'+at+'/')}
// Leaving: everything stops, and what is left is a plain page with a pointer that catches no buttons, so the TV's own Back and address bar work again.
var bye=false;
function leave(){if(bye)return;note('left the page');var live=!off;setFull(false);off=true;gen++;picRun++;quiet();if(stop)stop();hush(true);try{if(tele)tele.pause()}catch(e){}try{if(ctx)ctx.close()}catch(e){}bye=true;
 for(var i=setTimeout(function(){},0);i>0;i--){clearTimeout(i);clearInterval(i)}
 var d=document;d.open();d.write("<!DOCTYPE html><html><head><meta charset='utf-8'><meta name='viewport' content='width=device-width,initial-scale=1'><title>Beltoile</title></head><body style='margin:0;background:#0b0d14;color:#d5d7de;font:"+Math.round(unit*.34)+"px/1.5 sans-serif;text-align:center;padding:22vh 8% 0'><h1 style='color:#fff;margin:0 0 .3em'>You have left Beltoile</h1><p>Press Back or Home on the remote, or go to another page.</p>"+(live?'<p>The Mac is still casting.</p>':'')+"<button style='font:inherit;padding:.4em 1.2em;margin-top:.8em' onclick='location.reload()'>Watch again</button></body></html>");d.close();
 if(alone)try{window.close()}catch(e){}}
function macRows(){var r=found.map(function(m){return {name:m.name,sub:m.at===location.host&&!off?'connected now':m.at,at:m.at}});if(choosing)r.push({name:'Close',sub:'',at:null});if(off)r.push({name:'Exit',sub:'leave this page',at:null,bye:true});return r}
function macList(){var box=el('ol'),r=macRows(),i,b,sm;box.innerHTML='';if(!off&&!choosing)return;
 var p=document.createElement('p');p.textContent=found.length?(off&&!choosing&&myMac&&found.some(function(m){return m.id===myMac.id&&m.at!==location.host})?'Your Mac has a new address. Opening it now.':'Choose a Mac with up and down, then press OK.'):seeking?'Looking for Macs on this network...':'No other Mac is casting on this network. Looking again soon.';box.appendChild(p);
 for(i=0;i<r.length;i++){b=document.createElement('div');b.className='mac';b.textContent=r[i].name;if(r[i].sub){sm=document.createElement('small');sm.textContent=r[i].sub;b.appendChild(sm)}b.onmouseover=(function(k){return function(){if(ctl==='free')macPick(k)}})(i);box.appendChild(b)}
 macPick(Math.min(msel,Math.max(0,r.length-1)));fitOff()}
function macPick(i){var b=el('ol').querySelectorAll('.mac'),n=b.length;if(!n)return;msel=(i+n)%n;for(var k=0;k<n;k++)b[k].className='mac'+(k===msel?' on':'')}
function macGo(){var r=macRows()[msel];if(!r)return;clearTimeout(goTimer);if(r.bye)return leave();if(!r.at)return macClose();macOpen(r.at)}
function macChoose(){if(custom)customize(false);if(shown())hide();choosing=true;found=[];msel=0;seeking=0;el('oh').textContent='Macs on this network';el('o1').textContent='Every Mac that is casting with Beltoile shows up here.';el('o2').textContent=el('o3').textContent='';el('o').style.display='block';cursor();seek();macList()}
function macClose(){choosing=false;seeking=0;el('ol').innerHTML='';if(!off)el('o').style.display='none';else macList();cursor()}
function macClick(e){var b=el('ol').querySelectorAll('.mac'),i;if(ctl!=='free')return macGo();for(i=0;i<b.length;i++)if(b[i].contains(e.target)){msel=i;return macGo()}}
// Installing: browsers that can do it offer it through this event. The others only have their own menu for it.
var offer=null,alone=!!(window.matchMedia&&(matchMedia('(display-mode: standalone)').matches||matchMedia('(display-mode: fullscreen)').matches&&!document.fullscreenElement)||navigator.standalone);
window.addEventListener('beforeinstallprompt',function(e){e.preventDefault();offer=e});
window.addEventListener('appinstalled',function(){offer=null;note('installed');banner('app','good','Beltoile is installed','Open it from the home screen of this TV.',5000,1)});
function appHow(){var u=navigator.userAgent;if(alone)return 'Beltoile is installed on this TV.';if(offer)return 'Press OK to install Beltoile on this TV.';
 if(/Tizen|SMART-TV|SmartTV|Web0S|webOS|Opera TV|OPR\\/.*TV|InettvBrowser|Sony/i.test(u)&&!/Android/.test(u))return 'This browser cannot install pages. Save this page as a bookmark, and it opens from there.';
 if(/Android/.test(u))return 'Open the browser\\'s own menu and choose Add to Home screen or Install.';
 return 'Look for Install or Add to Home screen in the browser\\'s own menu, or save a bookmark.'}
function appGo(){note('install: '+(offer?'asked':alone?'already':'by hand')+' secure='+!!window.isSecureContext);if(offer){try{offer.prompt()}catch(e){}offer=null}hint()}
// Some TVs refuse Web Audio. Their video player still takes the sound on its own.
function aacSound(run){var MS=window.MediaSource||window.WebKitMediaSource;if(!MS)return note('no way to play sound');
 var a=tele=document.createElement('audio'),ms=new MS(),sb=null,from=0,base1=0,q=[],told=0,fails=0,film=0,rate=1,rateAt=0,rateC=0,stiff=false,fix=false;a.muted=!soundOn;
 function hears(){return a.paused||a.seeking||!film?null:film+a.currentTime}
 function pace(x){x=Math.round(x*100)/100;if(x===rate)return;rate=x;rateAt=wall();rateC=a.currentTime;try{a.playbackRate=x}catch(e){stiff=true}}
 function dead(){return run!==soundRun}
 function again(why){if(dead())return;note('sound player: '+why);quiet();if(++audioFails>8)return mute();var r=soundRun;setTimeout(function(){if((simple||auto)&&r===soundRun)sound()},2000)}
 function feed(){if(!dead()&&sb&&!sb.updating&&q.length)try{sb.appendBuffer(q.shift())}catch(e){again('append '+e.name)}}
 function ask(){if(dead())return;var x=new XMLHttpRequest();x.open('GET',base+'/aac?'+from+'&'+base1+'&'+Date.now());x.responseType='arraybuffer';x.timeout=8000;
  x.onerror=x.ontimeout=function(){if(++fails>3)again('no reply');else setTimeout(ask,1000)};
  x.onload=function(){if(dead())return;if(x.status!==200)return again('http '+x.status);fails=0;from=x.getResponseHeader('X-Next');base1=x.getResponseHeader('X-Base');film=+x.getResponseHeader('X-Film');q.push(new Uint8Array(x.response));feed();setTimeout(ask,0)};x.send()}
 function tick(){if(dead())return;var b=a.buffered,d=Date.now();setTimeout(tick,200);if(a.error)return again('decode error '+a.error.code);if(!b.length)return;
  var z=b.end(b.length-1),lag=z-a.currentTime,s0=b.start(b.length-1);
  var f=following()?seen():null,e=hears(),off=0;
  // Some players accept another speed but do not follow it. Those have to jump instead.
  if(rate!==1&&!stiff&&!a.paused&&wall()-rateAt>1.5){var did=(a.currentTime-rateC)/(wall()-rateAt);if(Math.abs(did-1)<Math.abs(rate-1)*0.3){stiff=true;note('sound player: keeps its own speed, '+did.toFixed(2)+' for '+rate)}else{rateAt=wall();rateC=a.currentTime}}
  if(a.currentTime<s0||lag>3)a.currentTime=Math.max(s0,z-0.35);
  else if(f!==null&&e!==null){off=e-(f-sync/1000);if(Math.abs(off)>0.05||glide&&Math.abs(off)>0.02)fix=true;else if(Math.abs(off)<0.015)fix=false;
   if((stiff&&Math.abs(off)>0.15||Math.abs(off)>1.6)&&a.currentTime-off>s0&&a.currentTime-off<z-0.05){note('sound jumped '+off.toFixed(2)+'s');pace(1);a.currentTime-=off}
   else pace(fix&&!stiff?1-(off>0?1:-1)*Math.min(0.15,Math.max(0.03,Math.abs(off)*0.6)):1)}
  else{if(lag>0.75)fix=true;else if(lag<0.5)fix=false;if(stiff&&lag>0.9)a.currentTime=Math.max(s0,z-0.35);pace(fix&&!stiff?1.15:1)}
  ear=hears;
  if(a.paused&&z-s0>0.3){var p=a.play();if(p&&p['catch'])p['catch'](function(){})}
  if(!a.paused)soundLag=Math.min(1.2,lag);W0.sn=lag;W0.snd='video player, '+lag.toFixed(2)+' s ahead';
  if(a.currentTime-b.start(0)>20&&!sb.updating)try{sb.remove(0,a.currentTime-8)}catch(e){}
  if(d-told>10000){told=d;note('sound through the video player, at '+a.currentTime.toFixed(1)+'s ahead '+lag.toFixed(2)+'s'+(a.paused?' paused':'')+(soundOn?'':' (off)'))}}
 ms.addEventListener('sourceopen',function(){if(sb||dead())return;try{sb=ms.addSourceBuffer('audio/mp4; codecs="mp4a.40.2"')}catch(e){return again('open '+e.name)}sb.addEventListener('updateend',feed);ask();tick()});
 a.src=URL.createObjectURL(ms)}
// Quick mode: the Mac pushes just the parts of the screen that changed, over one open connection.
var cv=document.getElementById('c'),cx=null,wsFails=0;
function tiles(run){
 var ws,q=[],n=0,t0=Date.now(),lastAt=t0,first=true,timer=0,wait=0,due=0,watch=0;
 if(!cx)try{cx=cv.getContext('2d',{alpha:false})}catch(e){}if(!cx)return plain(run);
 try{ws=new WebSocket('ws://'+location.host+base+'/ws')}catch(e){return plain(run)}
 ws.binaryType='arraybuffer';link=ws;ws.onopen=function(){ws.send('pointer');if(!/[?&]still/.test(location.search))ws.send('moves');if(auto)ws.send('auto')};
 function gone(){return run!==picRun}
 function end(){clearInterval(watch);clearTimeout(timer);ws.onclose=ws.onmessage=ws.onerror=null;try{ws.close()}catch(e){}q=[]}
 function drain(){clearTimeout(timer);if(gone())return end();
  while(q.length&&!q[0].left){var m=q[0],w=held(m);if(w>4){timer=setTimeout(drain,w);return}
   q.shift();var w0=Date.now();var area=0;if(m.film)drawn=m.film;for(var i=0;i<m.v.length;i++){var t=m.v[i];area+=t[2]*t[3];W0.moved++;cx.drawImage(cv,t[4],t[5],t[2],t[3],t[0],t[1],t[2],t[3])}
   for(i=0;i<m.p.length;i++){var p=m.p[i];area+=p.w*p.h;if(p.ok)cx.drawImage(p.im,p.x,p.y,p.w,p.h);URL.revokeObjectURL(p.u)}
   paintSoon();if(first){first=false;wsFails=0;live()}if((simple||covering)&&top0!=='c'&&(!auto||area>cv.width*cv.height*0.9))reveal()
   W0.draw+=Date.now()-w0;W0.n++;n++;if(!m.told)tell(m)}}
 flow={go:function(){due=0;for(var i=0;i<q.length;i++)q[i].due=0;drain()},drop:function(){due=0;for(var i=0;i<q.length;i++)for(var k=0;k<q[i].p.length;k++)URL.revokeObjectURL(q[i].p[k].u);q=[]}};
 // On the way to smooth video a picture waits for its own sound. Pictures start out ahead of it, and lose that lead within a second.
 function held(m){if(!glide)return m.due-Date.now();var h=ear?ear():null;if(h===null||!m.film)return 0;
  var a=m.film-h-sync/1000;if(early===null)early=Math.max(0,a);a-=early*Math.max(0,1-(wall()-glide)/1.1);return a>0.004?Math.max(5,Math.min(100,a*1000)):0}
 function tell(m){m.told=true;try{ws.send('a'+m.id+' '+(Date.now()-m.at))}catch(e){}}
 ws.onmessage=function(e){if(gone())return end();lastAt=Date.now();W0.by+=e.data.byteLength;
  var d=new DataView(e.data),c=d.getUint8(5),o=6,m={at:lastAt,id:d.getUint32(0,true),left:c,p:[],v:[],due:0};if(!c){var say=e.data.byteLength>6?d.getUint8(6):9;if(say===2){if(!newsT)newsT=setTimeout(function(){newsT=0;hi(function(){})},120)}else if(say===3)pointAt(d.getUint16(7,true),d.getUint16(9,true),d.getUint16(11,true));else if(say===4)pointIs(d,e.data);else if(say===5){try{ws.send('e')}catch(x){}}else if(auto&&say<2)turn(say===1);return}
  // While a film plays, its picture waits for its sound. Everything else shows at once.
  var age=d.getUint8(4);
  m.film=d.getUint32(e.data.byteLength-4,true)/1000;if(auto)due=0
  else if(age&&soundOn&&soundLag)due=Math.max(due,lastAt+Math.max(0,soundLag*1000-30-5*age-sync));
  m.due=due;q.push(m);
  for(var i=0;i<c;i++)(function(){var p={x:d.getUint16(o,true),y:d.getUint16(o+2,true),w:d.getUint16(o+4,true),h:d.getUint16(o+6,true),im:new Image(),ok:false},z=d.getUint32(o+8,true);
   p.u=URL.createObjectURL(new Blob([new Uint8Array(e.data,o+12,z)],{type:'image/jpeg'}));o+=12+z;m.p.push(p);
   function done(ok){p.ok=ok;if(--m.left)return;W0.dec+=Date.now()-m.at;W0.last=c+(c>1?' areas, ':' area, ')+(e.data.byteLength/1024).toFixed(0)+' KB';if((glide||m.due>Date.now()+4)&&!m.told)tell(m);drain()}
   p.im.onload=function(){done(true)};p.im.onerror=function(){done(false)};p.im.src=p.u})();
  // Parts that only moved: where to, and from where.
  if(o+4<e.data.byteLength)for(var j=0,k=d.getUint8(o++);j<k;j++){var t=[];for(i=0;i<6;i++,o+=2)t.push(d.getUint16(o,true));m.v.push(t)}};
 ws.onclose=function(){end();if(gone())return;
  hi(function(o,code){if(gone())return;if(!o||!o.live)return lost(o,code);
   if(first&&++wsFails>2){note('no socket, using whole pictures');return plain(run)}W0.re++;if(!auto||simple||top0==='c')trouble();setTimeout(function(){if(!gone())tiles(run)},700)})};
 watch=setInterval(function(){if(gone())return end();var d=Date.now();
  if(d-lastAt>7000)return ws.onclose();
  if(d-t0>10000&&auto&&top0==='v'){n=0;t0=d}if(d-t0>10000){var x=since('note');note('pictures '+(1000*n/(d-t0)).toFixed(1)+' per second'+(x?', TV work: '+work(x):''));n=0;t0=d}},1000)}
function pictures(why){if(simple&&!auto)return;thaw();leaveAuto();mode='quick';simple=true;top0='';if(!armed)soundOn=true;endVideo();cv.style.visibility='hidden';var run=++picRun;note('simple mode: '+why);
 if(window.WebSocket&&window.Blob&&window.DataView&&!/[?&]whole/.test(location.search))tiles(run);else frames(run);
 sound()}
function frames(run){cv.style.visibility='hidden';
 var a=im,b=document.getElementById('j'),n=0,t0=Date.now(),wd=0,id=0;
 function next(){clearTimeout(wd);if(run!==picRun)return;wd=setTimeout(next,5000);b.src=base+'/frame?'+(++id)+'-'+Date.now()+'&id='+SID+'&d='+(soundOn&&soundLag?Math.max(0,Math.round(soundLag*1000-60-sync)):0)}
 a.onload=b.onload=function(){if(run!==picRun||this!==b)return;b.style.visibility='visible';a.style.visibility='hidden';live();var x=a;a=b;b=x;
  n++;if(Date.now()-t0>10000){note('pictures '+(1000*n/(Date.now()-t0)).toFixed(1)+' per second');n=0;t0=Date.now()}next()};
 a.onerror=b.onerror=function(){if(run!==picRun)return;clearTimeout(wd);hi(function(o,code){if(run!==picRun)return;if(!o||!o.live)return lost(o,code);trouble();wd=setTimeout(next,1500)})};
 next()}
function smooth(){leaveAuto();mode='smooth';picRun++;quiet();simple=false;top0='v';v.muted=!soundOn;cv.style.visibility=im.style.visibility=document.getElementById('j').style.visibility='hidden';v.style.display='';extra=0;video()}
// Old TV players stall in different ways, so each failure moves on to a gentler way of feeding them.
// n: least frames per piece; k: pieces start with a full picture; s: picture and sound in separate buffers.
var ways=[{n:1,hold:0.5,max:2.5,a:1,k:1,s:1},{n:24,hold:1.5,max:5,a:1,k:1,s:1},{n:24,hold:1.5,max:5,a:1,k:1,s:0},{n:24,hold:1.5,max:5,a:0,k:1,s:0}],way=0,extra=0,netTries=0,hiccups=0
// Start with what worked last time on this TV.
// A gentler way costs over a second of delay, so try the faster one again after a day.
try{way=Math.min(3,+localStorage.getItem('way4')||0);if(way&&Date.now()-(+localStorage.getItem('way4At')||0)>86400000){way--;localStorage.setItem('way4At',Date.now())}}catch(e){}
// A decoder that will not start says little about the way of feeding it: old TVs need a moment to free it, above all after a new
// picture size. So wait a little longer each time, and only then try the next way. When none is left, begin again after a rest.
var WAITS=[1000,2000,4000,8000],REST=30000,rests=0,restTill=0,covering=false,falls=0;
function failed(why,ran,ran1){W0.re++;note('problem way '+way+' after '+(ran/1000).toFixed(0)+'s: '+why);
 var net=!why.indexOf('network'),g=gen,wait=1000;if(auto)cover();else{if(ran1)freeze();trouble(!net)}
 // A lost connection is not the player's fault, so ask the Mac first.
 hi(function(o,code){if(g!==gen||off)return;if(!o||!o.live){thaw();return lost(o,code)}
  if(!net&&!ran1&&hiccups<(auto?4:2))wait=WAITS[hiccups++];
  else if(!net&&ran1&&++falls<2);      // one break in the middle of a film: the same way again
  else if(ran<60000&&(!net||++netTries>4)){way++;netTries=hiccups=falls=0}
  if(way>=ways.length){way=0;if(!auto)return pictures('every way stalled');
   wait=Math.min(300000,REST*Math.pow(2,rests++));restTill=Date.now()+wait;note('video rests for '+(wait/1000).toFixed(0)+'s')}
  setTimeout(function(){if(g===gen)video()},wait)})}
// Auto: the quick pictures take over at once when the video stops, so nothing freezes or goes black.
function cover(){if(!auto||simple||top0!=='v'||covering)return false;covering=true;tellMac('resume');var g=turnNo;setTimeout(function(){if(covering&&g===turnNo&&auto)reveal()},1500);return true}
// A fresh start of the video, behind the quick pictures.
function restart(){var g=gen,n=0;if(!cover()&&!covering){freeze();return video()}
 (function wait(){if(g!==gen)return;if(top0==='c'||n++>32)video();else setTimeout(wait,50)})()}
// Smooth video alone has no quick pictures to put on top, so its last picture stays until the new video moves.
var ice=null;
function freeze(){if(auto||simple||!v.videoWidth)return;try{if(!ice){ice=document.createElement('canvas');cv.parentNode.insertBefore(ice,cv);ice.style.cssText='position:absolute;top:0;left:0;width:100%;height:100%;object-fit:contain'}
 ice.width=v.videoWidth;ice.height=v.videoHeight;ice.getContext('2d').drawImage(v,0,0);ice.style.display=''}catch(e){thaw()}}
function thaw(){if(ice)ice.style.display='none'}
var seam=true;      // the player takes a new picture size without starting again
function sizeNote(){var vh=v.videoHeight,dd=Date.now();
    if(tall0&&vh!==tall0&&dd-sizeAt>30000){sizeAt=dd;banner('size',vh>tall0?'good':'wifi',vh>tall0?'Sharper picture':'Picture lowered','Now '+vh+'p'+(vh>tall0?'.':', to keep the video smooth.'),3500,0)}tall0=vh}
function video(){
 if(simple)return;
 if(auto&&Date.now()<restTill){var g0=++gen;setTimeout(function(){if(g0===gen)video()},restTill-Date.now());return}
 var MS=window.MediaSource||window.WebKitMediaSource;if(!MS)return pictures('no MediaSource');
 var W=ways[way],me=++gen,ms=new MS(),sb=null,bufs=[],xhr=null,from=0,base0='',timer=0,over=false,started=false,leaving=false;
 var now=Date.now(),born=now,lastEnd=-1,endAt=now,lastC=-1,moveAt=now,replyAt=now,appendAt=now,seekAt=0,replies=0,appends=0,seeks=0,reportC=0,reportAt=0,size='',turnAt=0,drops=0,shown=0,waits=0,saved=false,got=0,took=0,piece=0,calmAt=now;
 function list(b){var x=[],i;for(i=0;i<b.length&&i<4;i++)x.push(b.start(i).toFixed(2)+'-'+b.end(i).toFixed(2));return '['+x.join(' ')+']'}
 function state(){var d=Date.now(),x='',i;for(i=0;i<bufs.length;i++)x+=' sb'+i+list(bufs[i].b.buffered)+(bufs[i].b.updating?'updating':'')+'q'+bufs[i].q.length;
  return 'pos '+v.currentTime.toFixed(2)+' buf '+list(v.buffered)+x+' rs'+v.readyState+(v.seeking?' seeking':'')+(v.paused?' paused':'')+' ms='+ms.readyState+' replies '+replies+' ('+(d-replyAt)+'ms ago) appends '+appends+' ('+(d-appendAt)+'ms ago) seeks '+seeks}
 function end(why){if(over)return;var st='';try{st=why?state():''}catch(e){}over=true;clearInterval(timer);try{if(xhr)xhr.abort()}catch(e){}if(why&&me===gen){if(turnAt&&Date.now()-turnAt<15000){seam=false;note('this player needs a restart for a new size')}if(!started){try{v.removeAttribute('src');v.load()}catch(e){}}failed(why+'; '+st,Date.now()-born,started)}}
 if(stop)stop();stop=function(){end()};
 eye=function(){return started&&!over&&!v.seeking?+base0+v.currentTime:null};eyeOff=null;
 function feed(o){if(over||o.b.updating||!o.q.length)return;var q=o.q;
  // One piece per append.
  try{o.b.appendBuffer(q.shift());appends++}catch(e){end('append '+e.name)}}
 function open(type){var o={b:ms.addSourceBuffer(type),q:[]};o.b.addEventListener('updateend',function(){appendAt=Date.now();feed(o)});bufs.push(o)}
 function tick(){
  if(over||!sb)return;if(v.error)return leaving||end('decode error '+v.error.code);
  var d=Date.now(),b=v.buffered,c=v.currentTime;
  if(b.length){var a=b.start(b.length-1),z=b.end(b.length-1);
   if(z!==lastEnd){lastEnd=z;endAt=d}
   if(c!==lastC){lastC=c;moveAt=d}
   var hold=Math.max(W.hold,piece+0.25)+extra,lag=z-c;W0.size=v.videoWidth+' x '+v.videoHeight;W0.lag=lag;W0.vid=lag.toFixed(2)+' s waiting here, reserve '+hold.toFixed(1)+' s, '+waits+' pauses';
   // Too far behind: a fresh start is quicker and safer on old players than jumping.
   if(started&&!leaving&&lag>Math.max(W.max,hold+1.5)+extra&&d-born>8000){leaving=true;note('catching up from '+lag.toFixed(1)+'s');return restart()}
   if(!started&&!v.seeking&&z-a>=hold&&d-seekAt>2500&&c<a-(d-moveAt>2000?0:0.05)){seekAt=d;seeks++;v.currentTime=Math.max(a,z-hold)}
   // Ran dry: pause until there is a reserve again, and keep a slightly bigger one from now on.
   if(started&&!v.paused&&lag<0.04){v.pause();waits++;calmAt=d;if(d-reportAt>3000)reportAt=d-10000;waitN=d-waitAt>60000?1:waitN+1;if(waitN===1)waitAt=d;if(waitN===2)banner('wait','wifi','Waiting for the network','The video pauses briefly to catch up.',4000,1);if(extra<1.2)extra+=0.2}
   if(extra>0&&d-calmAt>60000){calmAt=d;extra=Math.max(0,extra-0.2)}
   if(started&&!v.paused){var rate=lag>hold+0.6?1.05:1;if(auto&&(ctx||tele)&&lag>hold+0.4)rate=1.1;if(v.playbackRate!==rate)try{v.playbackRate=rate}catch(e){}}
   if(!saved&&started&&d-born>20000){saved=true;rests=falls=0;try{localStorage.setItem('way4',way);if(way)localStorage.setItem('way4At',Date.now())}catch(e){}}
   if(v.paused&&c>=a-0.05&&lag>=hold){var p=v.play();if(p&&p['catch'])p['catch'](function(){})}
   if(!started&&!v.paused&&!v.seeking&&v.readyState>2){started=true;hiccups=0;setTimeout(thaw,250);reportC=c;reportAt=d-7000;note('playing way '+way+' '+v.videoWidth+'x'+v.videoHeight+(W.a?'':' without sound'));onTop();live();sizeNote()}
   if(started&&v.videoHeight&&v.videoHeight!==tall0)sizeNote();
   if(started&&d-reportAt>=10000){var qy=v.getVideoPlaybackQuality?v.getVideoPlaybackQuality():{};if(qy.totalVideoFrames===undefined)qy={droppedVideoFrames:v.webkitDroppedFrameCount||0,totalVideoFrames:v.webkitDecodedFrameCount||0};
    var lost=Math.max(0,qy.droppedVideoFrames-drops),all0=Math.max(0,qy.totalVideoFrames-shown);drops=qy.droppedVideoFrames;shown=qy.totalVideoFrames;
    note('way '+way+' lag '+(z-c).toFixed(2)+'s moved '+(c-reportC).toFixed(1)+'s dropped '+lost+'/'+all0+' waits '+waits+' reserve '+hold.toFixed(1)+' kbps '+(took>0?Math.round(got*8/took):0)+' at '+((+base0)+c).toFixed(3)+(LOOK.dev===1?' panel':''));reportC=c;reportAt=d;got=took=0;soften(all0>80?lost/all0:0)}
   if(c-b.start(0)>20)for(var i=0;i<bufs.length;i++)if(!bufs[i].b.updating&&!bufs[i].q.length)try{bufs[i].b.remove(0,c-8)}catch(e){}}
  if(leaving)return;if(d-endAt>7000)end('no new data');else if(d-moveAt>7000)end('picture stuck')}
 ms.addEventListener('sourceopen',function(){if(!sb&&!over&&!xhr)ask()});
 function ask(){if(over)return;xhr=new XMLHttpRequest();xhr.open('GET',base+'/seg?'+from+'&b='+base0+'&n='+W.n+'&a='+W.a+'&k='+W.k+'&s='+W.s+(seam&&size?'&z='+size:'')+'&o='+sync+'&t='+Date.now());xhr.responseType='arraybuffer';xhr.timeout=8000;
  xhr.onerror=function(){end('network error')};xhr.ontimeout=function(){end('network timeout')};
  var h0=0;xhr.onreadystatechange=function(){if(this.readyState===2)h0=Date.now()};
  xhr.onload=function(){if(over)return;if(xhr.status===409){leaving=true;return restart()}     // new picture size
   if(h0&&xhr.response&&xhr.response.byteLength>20000){got+=xhr.response.byteLength;took+=Math.max(1,Date.now()-h0)}
   if(xhr.status!==200)return end('http '+xhr.status);
   replies++;W0.n++;W0.by+=xhr.response.byteLength;replyAt=Date.now();from=xhr.getResponseHeader('X-Next');
   base0=xhr.getResponseHeader('X-Base');var sz=xhr.getResponseHeader('X-Size');if(size&&sz!==size){turnAt=Date.now();note('new picture size without a restart')}size=sz;if(+xhr.getResponseHeader('X-Angle')!==angleN)hi(function(){});
   piece=Math.max(Math.min(1.1,+xhr.getResponseHeader('X-Seconds')||0),piece*0.95);
   if(!sb){var co=xhr.getResponseHeader('X-Codecs').split(', '),types=W.s?['video/mp4; codecs="'+co[0]+'"']:['video/mp4; codecs="'+co.join(', ')+'"'];
    if(W.s&&co[1])types.push('audio/mp4; codecs="'+co[1]+'"');
    try{for(var i=0;i<types.length;i++){if(!MS.isTypeSupported(types[i]))return end('unsupported '+types[i]);open(types[i])}}catch(e){return end('addSourceBuffer '+e.name)}
    sb=true;endAt=moveAt=Date.now()}
   var all=xhr.response,cut=+xhr.getResponseHeader('X-Split');
   if(bufs.length>1){bufs[0].q.push(new Uint8Array(all,0,cut));bufs[1].q.push(new Uint8Array(all,cut));feed(bufs[0]);feed(bufs[1])}
   else{bufs[0].q.push(new Uint8Array(all));feed(bufs[0])}
   setTimeout(ask,0)};
  xhr.send()}
 timer=setInterval(tick,200);v.src=URL.createObjectURL(ms);
 setTimeout(function(){if(!sb)end(replies?'did not start':'network: no video came')},12000)}
function isFull(){return !!(document.fullscreenElement||document.webkitFullscreenElement)}
function setFull(on){var d=document,e=d.documentElement,f=on?(e.requestFullscreen||e.webkitRequestFullscreen):(d.exitFullscreen||d.webkitExitFullscreen);
 if(f&&isFull()!==on){var p=f.call(on?e:d);if(p&&p['catch'])p['catch'](function(){})}}
function setSound(on){soundOn=on;mute();if(gain)gain.gain.value=on?1:0;if(tele){tele.muted=!on;if(on&&tele.paused){var pp=tele.play();if(pp&&pp['catch'])pp['catch'](function(){})}}if(on&&ctx&&ctx.resume)try{mild(ctx.resume())}catch(e){}}
function full(){armed=true;setSound(true);setFull(true);clear('link');press()}

// Menu for a TV remote. Many remotes move a mouse pointer: moving it opens the menu, and OK clicks. Others send arrow keys.
// The first OK is always sound and full screen.
var menu=el('m'),mt=el('mt'),sel=0,menuTimer=0,noted=0,custom=false,sync0=0;
// What the person can change. It is kept on this TV.
var LOOK={accent:0,size:0,pos:0,glass:0,clock:1,anim:1,dev:0,ctl:0,tell:0};
var accents=[['Blue','#0a84ff'],['Purple','#bf5af2'],['Pink','#ff375f'],['Orange','#ff9f0a'],['Green','#30d158'],['White','#ffffff']];
// Settings has a short first page (p 0) and three pages behind it, so that no list is long.
var PAGES=['Settings','','Menu look','This TV','Help'],page=0;
var opts=[{k:'sync',p:0,t:'Sound timing',h:'Use this if sound and picture do not match. Each step is 0.05 s.'},
 {k:'go',go:2,p:0,t:'Menu look',a:'›',h:'Color, text size, position, clock and animations.'},
 {k:'go',go:3,p:0,t:'This TV',a:'›',h:'Notifications, remote control, other Macs and installing.'},
 {k:'go',go:4,p:0,t:'Help',a:'›',h:'If the picture is stuck, reset and version.'},
 {k:'dev',p:0,t:'Developer info',v:['Off','On'],h:'Live graphs of delay, pictures, network and sound.'},
 {k:'size',p:2,t:'Text size',v:['Standard','Large','Extra large'],h:'Larger text is easier to read from the sofa.'},
 {k:'accent',p:2,t:'Color',v:accents.map(function(a){return a[0]}),h:'Changes the highlight color.'},
 {k:'pos',p:2,t:'Position',v:['Bottom','Top'],h:'Move the menu away from what you are watching.'},
 {k:'glass',p:2,t:'Background',v:['Glass','Clear','Solid'],h:'Solid is the easiest to read.'},
 {k:'clock',p:2,t:'Clock',v:['Off','On'],h:'Shows the time in this menu.'},
 {k:'anim',p:2,t:'Animations',v:['Off','On'],h:'Turn off if the menu feels slow.'},
 {k:'tell',p:3,t:'Notifications',v:['All','Important','Off'],h:'Important shows only problems and advice.'},
 {k:'ctl',p:3,t:'Remote control',v:['Automatic','Arrows','Pointer'],h:''},
 {k:'macs',p:3,t:'Other Macs',a:'Find',h:'Shows every Mac that is casting on this network. Press OK.'},
 {k:'app',p:3,t:'Install on this TV',a:'How',h:''},
 {k:'again',p:4,t:'Picture is stuck',a:'Reconnect',h:'Connects to the Mac again. Press OK.'},
 {k:'reset',p:4,t:'Reset all settings',a:'Reset',h:'Puts all settings on this TV back as they were. Press OK.'},
 {k:'ver',p:4,t:'Version',a:'',h:'The version of Beltoile on the Mac. This page always matches it.'},
 {k:'done',p:-1,t:'Done',h:''}];
try{var kept=JSON.parse(localStorage.getItem('look')||'{}');for(var kk in LOOK)if(kept[kk]>=0&&kept[kk]<9)LOOK[kk]=kept[kk]|0}catch(e){}
function dress(){var c=accents[LOOK.accent]||accents[0];document.documentElement.className='s'+LOOK.size+' p'+LOOK.pos+' k'+LOOK.glass+(LOOK.anim?' an':'')+(LOOK.dev?' dv':'')+(custom?' cu':'');
 try{document.documentElement.style.setProperty('--a',c[1])}catch(e){}dev()}
// Live details, once a second and only while they are on.
var devTimer=0,rtcList='checking';
function dev(){var on=LOOK.dev===1;el('d').style.display=on?'block':'none';if(!on){clearInterval(devTimer);devTimer=0;return}if(!devTimer){since('dev');HIST={d:[],p:[],n:[],s:[]};vidT=0;devTimer=setInterval(details,1000);setTimeout(details,0)}}
var HIST={d:[],p:[],n:[],s:[]},vidN=0,vidT=0;
function track(k,x){HIST[k].push(typeof x==='number'&&isFinite(x)?x:null);if(HIST[k].length>60)HIST[k].shift()}
function vidRate(){var q=v.getVideoPlaybackQuality?v.getVideoPlaybackQuality().totalVideoFrames:v.webkitDecodedFrameCount,d=Date.now(),x=vidT&&q>=vidN&&d>vidT?(q-vidN)*1000/(d-vidT):null;vidN=q||0;vidT=d;return x}
function card(g,x,y,w,h,k){g.beginPath();g.moveTo(x+k,y);g.arcTo(x+w,y,x+w,y+h,k);g.arcTo(x+w,y+h,x,y+h,k);g.arcTo(x,y+h,x,y,k);g.arcTo(x,y,x+w,y,k);g.closePath()}
// One minute of one number: a round curve in its own card, with the newest value in large type.
function graph(g,e,x,y,w,h,name,unit,a,least,digits,late){var n=a.length,now=n?a[n-1]:null,top=least,i,X=[],Y=[],col=(accents[LOOK.accent]||accents[0])[1],y0=y+h*0.46,y1=y+h-0.5*e,run=[],bad=now!==null&&late&&now>late;
 for(i=0;i<n;i++)if(a[i]>top)top=a[i];if(bad)col='#ff9f0a';
 g.save();card(g,x,y,w,h,1.25*e);g.fillStyle='rgba(255,255,255,.07)';g.fill();g.clip();
 function draw(){var m=run.length,q;if(m<2){run=[];return}g.beginPath();g.moveTo(run[0][0],run[0][1]);for(q=1;q<m-1;q++)g.quadraticCurveTo(run[q][0],run[q][1],(run[q][0]+run[q+1][0])/2,(run[q][1]+run[q+1][1])/2);g.lineTo(run[m-1][0],run[m-1][1]);
  g.strokeStyle=col;g.lineWidth=0.14*e;g.lineJoin=g.lineCap='round';g.stroke();g.lineTo(run[m-1][0],y+h);g.lineTo(run[0][0],y+h);g.closePath();var f=g.createLinearGradient(0,y0,0,y+h);f.addColorStop(0,col);f.addColorStop(1,'rgba(0,0,0,0)');g.globalAlpha=0.35;g.fillStyle=f;g.fill();g.globalAlpha=1;run=[]}
 for(i=0;i<n;i++){if(a[i]===null){draw();continue}run.push([x+w-0.75*e-(n-1-i)*(w-0.75*e)/59,y1-(y1-y0)*a[i]/top])}var end=run.length?run[run.length-1]:null;draw();
 if(end){g.beginPath();g.arc(end[0],end[1],0.24*e,0,7);g.fillStyle='#fff';g.fill()}
 g.textBaseline='alphabetic';g.textAlign='left';g.fillStyle='#c3c6d0';g.font=(0.8*e)+'px sans-serif';g.fillText(name,x+0.9*e,y+1.3*e);
 var big=now===null?'–':now.toFixed(digits);g.fillStyle=bad?col:'#fff';g.font='600 '+(1.5*e)+'px sans-serif';g.fillText(big,x+0.9*e,y+2.95*e);var bw=g.measureText(big).width;g.fillStyle='#c3c6d0';g.font=(0.8*e)+'px sans-serif';if(now!==null)g.fillText(unit,x+1.2*e+bw,y+2.95*e);
 g.textAlign='right';g.fillText('max '+(top===least&&!a.some(function(z){return z===least})?Math.max.apply(null,a.concat(0)):top).toFixed(digits),x+w-0.9*e,y+1.3*e);g.restore()}
function graphs(){var c=el('dg'),z=Math.min(2,window.devicePixelRatio||1),w=Math.round(c.offsetWidth*z),h=Math.round(c.offsetHeight*z);if(!w||!h)return;if(c.width!==w||c.height!==h){c.width=w;c.height=h}
 var g=c.getContext('2d'),e=w/25,s=0.5*e,cw=(w-s)/2,ch=(h-s)/2;g.clearRect(0,0,w,h);
 graph(g,e,0,0,cw,ch,simple?'Delay, Mac to TV':'Delay, held here','s',HIST.d,0.2,2,simple?0.4:4);graph(g,e,cw+s,0,cw,ch,'Pictures','a second',HIST.p,10,0,0);
 graph(g,e,0,ch+s,cw,ch,'Network in use','Mbps',HIST.n,2,1,0);graph(g,e,cw+s,ch+s,cw,ch,'Sound in reserve','s',HIST.s,0.3,2,0)}
function details(){hi(function(){});var o=last||{},x=since('dev')||{rate:0,mbps:0,dec:0,draw:0,busy:0},L=[],fr=vidRate();function add(a,b){L.push((a+'            ').slice(0,12)+b)}
 track('d',off?null:simple?(o.late||null):W0.lag);track('p',off?null:simple?x.rate:fr);track('n',off?null:x.mbps);track('s',off||!soundOn?null:ctx||tele?W0.sn:simple?null:W0.lag);
 el('dh').lastChild.textContent=off?'Not connected':(auto?'Auto: ':'')+(simple?'Quick mode':'Smooth video');el('dh').firstChild.textContent='last minute';
 if(simple){add('Quality',(o.moving||'')+' while moving, 1080p when still');add('Last update',W0.last+(cv.style.visibility==='visible'?'':', whole picture'));add('Connection',o.link?'about '+o.link.toFixed(0)+' Mbps':'measuring');add('Sound',soundOn?W0.snd:'off');add('TV work',work(x))}
 else{add('Quality',(o.enc||'').replace(' pictures a second, at up to ',' a second, '));add('Picture',W0.size+', H.264, way '+way);add('Reserve',W0.vid.replace(' waiting here, reserve ',' of ').replace(/ s,/,' s wanted,'));add('Connection',o.net?'about '+o.net+' Mbps':'measuring');add('Sound',soundOn?(ctx||tele?W0.snd:'in the video'):'off');add('TV work','page busy '+x.busy.toFixed(0)+'%')}
 if(o.bal)add('Balance',o.bal);if(!simple&&AN&&vgCan>0&&sharpN>0)add('Sharpening','by this TV, '+cost.toFixed(1)+' ms');if(AN&&AN!==SOFT)add('Angle',(isRaw()?'this TV':'the Mac')+(cost?', '+cost.toFixed(1)+' ms here':''));add('Mac work',(o.cpu||0)+'% of one core');add('Remote',CTL[ctl]+', pointer '+(mpOn?'drawn by this TV':'in the picture'));add('Reconnects',W0.re+', TV kept awake: '+(dozer&&!dozer.paused?'yes':simple?'no':'by the video'));add('Version',(o.app||'')+', page '+PW+' x '+PH+' at '+(window.devicePixelRatio||1)+'x');
 el('dt').textContent=L.join('\\n');fitDev();graphs()}
// One size unit for every TV. Browsers report anything from 640 to 3840 across for the same picture, so text and spacing follow
// the visible page, never fixed pixels. Whatever still does not fit (other fonts, large text settings) is then made smaller.
var PW=0,PH=0,unit=100,sized='',sizes=0,devLen=0;
function fit(){var e=document.documentElement,w=window.innerWidth||e.clientWidth,h=window.innerHeight||e.clientHeight;if(!w||!h)return;
 var up=h>w;PW=w;PH=h;unit=up?Math.min(w/8,h/12):Math.min(w/19.2,h/10.8);e.style.fontSize=unit.toFixed(2)+'px';
 document.body.className=up?'up':'';fitMenu();fitOff();fitBanner();if(SEAT)seatDraw();
 var z=w+'x'+h;if(z!==sized&&sizes++<8){sized=z;note('page '+z+' at '+(window.devicePixelRatio||1)+'x, unit '+unit.toFixed(1))}}
function squeeze(box,text,maxW,maxH){text.style.fontSize='';
 for(var i=0;i<5;i++){var k=Math.min((maxW+2)/Math.max(box.offsetWidth,box.scrollWidth),(maxH+2)/Math.max(box.offsetHeight,box.scrollHeight));if(!(k<1))return;
  text.style.fontSize=(parseFloat(getComputedStyle(text).fontSize)*k*0.99).toFixed(2)+'px'}}
function fitMenu(){if(shown())squeeze(el('mp'),menu,PW*0.94,PH*0.88);devLen=0;fitDev()}
function fitDev(){var d=el('d'),n=d.textContent.length;if(d.style.display==='none'||n<=devLen)return;devLen=n;var up=PH>PW,w=PW*0.92,h=PH*0.9;
 d.style.visibility='';if(shown()){var b=el('mp').getBoundingClientRect();if(custom&&!up)w=b.left-PW*0.055;else{h=(LOOK.pos?PH-b.bottom:b.top)-PH*0.08;if(h<PH*0.2){d.style.visibility='hidden';return}}}
 squeeze(d,d,w,h);graphs()}
function fitOff(){var o=el('o');if(o.style.display!=='none')squeeze(o,o,PW,PH)}
// Some TV browsers change the page size without saying so, for example when their address bar goes away.
setInterval(function(){press();var e=document.documentElement;if(PW&&((window.innerWidth||e.clientWidth)!==PW||(window.innerHeight||e.clientHeight)!==PH))fit()},1000);
window.addEventListener('resize',fit);window.addEventListener('orientationchange',function(){setTimeout(fit,300)});window.addEventListener('load',fit);
dress();
var bt=[],rw=[];
function hover(i,row){return function(){if(ctl==='free'&&custom===row&&shown())pick(i)}}
for(var bi=0;bi<5;bi++){bt.push(el('b'+bi));bt[bi].onmouseover=hover(bi,false)}
for(var ri=0;ri<opts.length;ri++){var rd=document.createElement('div');rd.className='row';rd.innerHTML='<span></span><b></b>';rd.firstChild.textContent=opts[ri].t;rd.onmouseover=hover(ri,true);el('r1').appendChild(rd);rw.push(rd)}
function shown(){return menu.style.display!=='none'}
function openPage(p){page=p;for(var i=0;i<opts.length;i++)rw[i].style.display=opts[i].p===page||opts[i].p<0?'':'none';rw[opts.length-1].firstChild.textContent=page?'Back':'Done';values();label();sel=0;pick(0);fitMenu()}
function up(){if(page){var p=page;openPage(0);return pick(p-1)}customize(false);pick(3)}
function values(){for(var i=0;i<opts.length;i++){var o=opts[i],b=rw[i].lastChild,x='';if(o.k==='ver'){b.textContent=last&&last.app||'';continue}
  if(o.v)x=o.v[LOOK[o.k]]||o.v[0];else if(o.a)x=o.k==='app'?(alone?'Installed':offer?'Install':'How'):o.a;else if(o.k==='sync')x=sync?Math.abs(sync)/1000+' s '+(sync>0?'later':'earlier'):'Normal';
  b.textContent=(o.v||o.k==='sync')?'‹  '+x+'  ›':x;
  if(o.k==='accent')b.insertBefore(document.createElement('i'),b.firstChild)}}
function change(d){var o=opts[sel];if(!o)return;
 if(o.k==='sync')sync=Math.max(-400,Math.min(400,sync+50*d));
 else if(o.v){LOOK[o.k]=(LOOK[o.k]+d+o.v.length)%o.v.length;keep()}
 values();stay()}
function keep(){dress();try{localStorage.setItem('look',JSON.stringify(LOOK))}catch(e){}label();fitMenu()}
function customize(on){custom=on;page=0;dress();el('r0').style.display=on?'none':'';el('r1').style.display=on?'':'none';
 if(on){sync0=sync;openPage(0)}
 else if(sync!==sync0){try{localStorage.setItem('sync',sync)}catch(e){}note('sound timing '+sync);sync0=sync;if(simple)sound();else video()}
 label();fitMenu()}
function hide(){setTimeout(press,0);if(custom)customize(false);menu.style.display='none';next();devLen=0;fitDev();cursor();clearTimeout(menuTimer);if(document.activeElement&&document.activeElement.blur)document.activeElement.blur()}
function hint(){var x=[isFull()?'Press OK to leave full screen.':'Press OK to fill the whole screen.',
  soundOn?'The Mac\\'s sound plays here. Press OK to turn it off.':'Sound is off. Press OK to play the Mac\\'s sound on this TV.',
  mode==='auto'?'Auto: quick while you use the mouse, smooth when you stop. OK: Quick only.':mode==='quick'?'Quick: always fast, best for working. Press OK for Smooth only.':'Smooth: always best for films, slower mouse. Press OK for '+(canAuto?'Auto.':'Quick.'),
  'Sound timing, how this menu looks, other Macs and help.','Leaves this page and brings the pointer back.'];
 var oo=opts[sel<0?0:sel];el('mh').textContent=custom?(oo&&oo.k==='done'?(page?'Back to Settings.':'Back to the menu.'):oo&&oo.k==='app'?appHow():oo&&oo.k==='ctl'?'In use now: '+CTL[ctl]+'.':oo?oo.h:''):sel<0?'':!armed&&sel===0?'Press OK for sound and full screen.':x[sel]}
function pick(i){var tall=el('mp').offsetHeight;var set=custom?rw:bt,n=set.length;var step=i<sel?-1:1;sel=(i+n)%n;while(custom&&rw[sel].style.display==='none')sel=(sel+step+n)%n;for(var k=0;k<n;k++){set[k].className=(custom?'row ':'')+(k===sel?'on':'')}hint();if(el('mp').offsetHeight>tall)fitMenu();stay()}
function stay(){clearTimeout(menuTimer);menuTimer=setTimeout(hide,custom?30000:ctl==='free'?5000:10000)}
// The name of a button never changes. Its state is written below it, and only things that are on get the color.
function text(i,x,state,on){var b=bt[i];b.querySelector('span').textContent=x;b.lastChild.textContent=state||'';if(on)b.setAttribute('data-hot','1');else b.removeAttribute('data-hot')}
function label(){var d=new Date(),h=d.getHours(),m=d.getMinutes();
 mt.textContent=custom?PAGES[page]:(mode==='auto'?'Auto is on: '+(simple||top0==='c'?'quick now':'smooth now'):simple?'Quick mode is on':'Smooth video is on')+(last&&last.late&&simple?' · about '+last.late.toFixed(2)+' s behind the Mac':'');
 el('mc').textContent=LOOK.clock?h+':'+(m<10?'0':'')+m:'';
 var w=!custom&&last&&last.tip||'';el('mw').textContent=w;el('mw').style.display=w?'':'none';
 var f=isFull();text(0,'Full screen',f?'On':'Off',f);text(1,'Sound',soundOn?'On':'Off',soundOn);text(2,'Picture mode',mode==='auto'?'Auto':mode==='quick'?'Quick':'Smooth');text(3,'Settings');text(4,'Exit');
 el('mv').textContent=!custom&&last&&last.app?'Beltoile '+last.app:''}
var mx=-1,my=-1,lastMove=0,lastStep=0,ax=0,ay=0,spent=false,told2=0;
// Remotes come in three kinds, and some TVs can switch between them at any time, so every press is judged afresh:
// keys: arrow buttons send keys. push: arrow buttons nudge a pointer, always exactly along one axis. free: a real pointer (air mouse,
// mouse, touch), which soon moves diagonally.
var TV=!/Macintosh|Windows NT|CrOS/.test(navigator.userAgent)||/[?&]tv/.test(location.search);
var CTL={keys:'arrow buttons',push:'arrow buttons that move a pointer',free:'pointer'},ctl=TV?'push':'free',diag=[],straight=0,keyAt=0,okAt=0,clickAt=0,twin=false,pend=0;
try{var kc=localStorage.getItem('ctl');if(CTL[kc])ctl=kc}catch(e){}
// Outside full screen the pointer shows whenever it moves, whatever the remote is, so that the browser's own buttons can be reached.
var movedAt=0,ptrTimer=0;
function cursor(){document.body.style.cursor=(shown()||SEAT||listOn())&&ctl==='free'||!isFull()&&Date.now()-movedAt<4000?'':'none'}
function moved(){movedAt=Date.now();cursor();clearTimeout(ptrTimer);ptrTimer=setTimeout(cursor,4100)}
document.addEventListener('fullscreenchange',moved);document.addEventListener('webkitfullscreenchange',moved);
function under(){var e=document.elementFromPoint(mx,my),set=custom?rw:bt;if(e)for(var i=0;i<set.length;i++)if(set[i].contains(e))return i;return -1}
function setCtl(c){if(c===ctl)return;ctl=c;note('remote: '+c);try{localStorage.setItem('ctl',c)}catch(e){}cursor();if(!shown())return;
 if(c==='free'){var i=under();if(i>=0)pick(i)}else pick(sel<0?0:sel)}
function kind(dx,dy,now){if(LOOK.ctl)return LOOK.ctl===2?'free':'push';
 if(dx&&dy){straight=0;diag.push(now);while(now-diag[0]>1000)diag.shift();if(diag.length>2)return 'free'}
 else if(now-lastMove>220&&++straight>3&&TV)return 'push';
 return ctl==='free'?'free':'push'}
function show(){setTimeout(press,0);label();hush();menu.style.display='block';cursor();if(ctl==='free'){pick(0);sel=-1;bt[0].className='';hint();var i=under();if(i>=0)pick(i)}else pick(0);fitMenu()}
function push(dx,dy){var d=Date.now(),fresh=d-lastMove>220;if(told2<16){told2++;note('pointer '+dx+','+dy+' after '+Math.min(9999,d-lastMove)+'ms')}
 lastMove=d;if(fresh){ax=ay=0;spent=false}ax+=dx;ay+=dy;if(spent)return;
 // The first movement of a push is one step; holding the button repeats.
 var far=Math.max(Math.abs(ax),Math.abs(ay));if(!fresh&&(far<PW/32||d-lastStep<300))return;
 var side=Math.abs(ax)>=Math.abs(ay),fwd=side?ax>0:ay>0;ax=ay=0;lastStep=d;
 if(SEAT)return;
 if(listOn()&&!shown()){if(!side)macPick(msel+(fwd?1:-1));else if(!choosing){show();spent=true}return}
 if(!shown()){show();spent=true}
 else move(side,fwd)}
// In the menu: left and right choose a button, up and down close it. In Customize: up and down choose a line, left and right change it.
function move(side,fwd){if(custom){if(side)change(fwd?1:-1);else pick(sel+(fwd?1:-1))}else if(side)pick(sel+(fwd?1:-1));else{hide();spent=true}}
// Browsers also report a move when the page changes under a still pointer, so compare positions.
document.addEventListener('mousemove',function(e){var far=Math.abs(e.clientX-mx)+Math.abs(e.clientY-my);if(mx<0){mx=e.clientX;my=e.clientY;return}
 if(far<(ctl==='free'&&!TV?4:Math.max(1,PW/960)))return;var dx=e.clientX-mx,dy=e.clientY-my,now=Date.now();mx=e.clientX;my=e.clientY;moved();
 if(now-keyAt<400)return;        // this TV sends a key and moves its pointer for the same press
 var k=kind(dx,dy,now);setCtl(k);
 if(k==='free'){lastMove=now;clearTimeout(pend);pend=0;if(SEAT||listOn()&&!shown()){cursor();return}if(shown())stay();else show();return}
 if(!twin)return push(dx,dy);
 if(!pend)pend=setTimeout(function(){pend=0;twin=false;push(dx,dy)},130)});      // no key came along: the TV has changed its mode
document.addEventListener('touchstart',function(e){var p=e.touches&&e.touches[0];if(!p||LOOK.ctl===1)return;mx=p.clientX;my=p.clientY;keyAt=Date.now();setCtl('free')});
function again(){if(off){hi(function(o){if(o&&o.live&&off)back()});return hide()}state0='lost';restTill=0;if(mode==='auto')autoStart();else if(simple){simple=false;pictures('reconnect')}else video();hide()}
function choose(i){if(!custom&&i===4)return leave();
 if(custom){var o=opts[i];if(o.k==='done')return up();if(o.k==='go')return openPage(o.go);if(o.k==='again'){customize(false);return again()}if(o.k==='ver')return stay();
  if(o.k==='reset'){LOOK={accent:0,size:0,pos:0,glass:0,clock:1,anim:1,dev:0,ctl:0,tell:0};sync=0;keep();values();return stay()}
  if(o.k==='macs')return macChoose();if(o.k==='app'){sel=i;return appGo()}
  sel=i;return change(1)}
 if(i===0&&!armed){full();return hide()}armed=true;note('menu: '+bt[i].querySelector('span').textContent+' '+bt[i].lastChild.textContent);
 if(i===0)setFull(!isFull());
 if(i===1)setSound(!soundOn);
 if(i===2){setMode(mode==='auto'?'quick':mode==='quick'?'smooth':canAuto?'auto':'quick');label();return pick(2)}
 if(i===3){return customize(true)}
 if(i===1){label();pick(1)}else hide()}
document.addEventListener('click',function(e){var now=Date.now();if(now-okAt<400)return;clickAt=now;if(SEAT)return;if(listOn()&&!shown()){lastMove=now;return macClick(e)}
 if(ctl!=='free'&&shown()){lastMove=now;spent=true;return choose(sel<0?0:sel)}
 if(shown()){var set=custom?rw:bt;for(var i=0;i<set.length;i++)if(set[i].contains(e.target)){
   // On a line with a value, the left arrow goes back.
   var vb=custom&&set[i].lastChild.getBoundingClientRect();if(vb&&vb.width&&(opts[i].v||opts[i].k==='sync')&&e.clientX>=vb.left&&e.clientX<vb.left+vb.width/2){sel=i;change(-1);return pick(i)}
   choose(i);if(custom&&shown())pick(sel);return}}
 if(!armed){full();hide()}else if(!shown())show();else if(menu.contains(e.target))stay();else hide()});
document.addEventListener('keydown',function(e){var k=e.keyCode,arrow=k>=37&&k<=40,ok=k===13||k===32,back=k===8||k===27||k===461||k===10009||k===166,used=true;
 if(noted<12&&!arrow&&!ok){noted++;note('key '+k)}       // helps to learn what this remote sends
 var now=Date.now();if(ok){if(now-clickAt<400)return e.preventDefault();okAt=now}
 if(arrow){clearTimeout(pend);pend=0;keyAt=now;if(!twin&&ctl==='push'&&now-lastStep<150){twin=true;setCtl('keys');return e.preventDefault()}setCtl('keys')}
 if(SEAT){if(back)seatEnd();return e.preventDefault()}
 if(listOn()&&!shown()&&(ok||arrow||back&&choosing)){if(ok)macGo();else if(back)macClose();else if(k===38||k===40)macPick(msel+(k===40?1:-1));else if(!choosing)show();return e.preventDefault()}
 if(shown()){if(sel<0)sel=0;if(arrow){move(k===37||k===39,k>38)}else if(ok)choose(sel);else if(back){if(custom)up();else hide()}else used=false}
 else if(ok&&!armed)full();else if(ok||arrow)show();else if(k===48||k===96)setMode('quick');
 else if(back){used=isFull();setFull(false);show();pick(4)}     // the way out: full screen first, and Exit is ready to press
 else used=false;
 if(used)e.preventDefault()});
icon('tv');setInterval(function(){if(shown()){label();fitMenu()}},10000);
fit();
var nc=navigator.connection||{},MT=window.MediaSource;function can(c){try{return !!(MT&&MT.isTypeSupported('video/mp4; codecs="'+c+'"'))}catch(e){return false}}
note('screen '+Math.round(screen.width*(window.devicePixelRatio||1))+' plays h264='+can('avc1.640028')+' hevc='+can('hvc1.1.6.L120.B0')+' av1='+can('av01.0.08M.08')+' vp9='+(MT?MT.isTypeSupported('video/webm; codecs="vp9"'):false)+' network='+(nc.type||nc.effectiveType||'unknown')+' offline copy='+(ac?ac.status:'no'));
// Which video formats would WebRTC accept here? This only asks the browser. Nothing is connected or sent to the TV's player.
function rtcFormats(sdp){var out=[],m,re=/a=rtpmap:(\\d+) ([\\w-]+)\\/90000/g,v=sdp.indexOf('m=video');if(v<0)return null;sdp=sdp.slice(v);
 while(m=re.exec(sdp)){if(/^(rtx|red|ulpfec|flexfec.*)$/i.test(m[2]))continue;var p=new RegExp('a=fmtp:'+m[1]+' .*profile-level-id=([0-9a-fA-F]+)').exec(sdp),n=m[2]+(p?' '+p[1]:'');if(out.indexOf(n)<0)out.push(n)}
 return out}
function rtcCheck(){var R=window.RTCPeerConnection||window.webkitRTCPeerConnection,pc,step=0,over=false;
 function done(x){if(over)return;over=true;rtcList=x;note('WebRTC video formats: '+x);try{pc.close()}catch(e){}}
 if(!R)return done('no WebRTC');
 // Old browsers take the request in one of two shapes, so try both.
 var ask=[{offerToReceiveVideo:1,offerToReceiveAudio:1},{mandatory:{OfferToReceiveVideo:true,OfferToReceiveAudio:true}}];
 function got(d){var f=rtcFormats(d.sdp);if(f&&f.length)done(f.join(', '));else bad('no video in the answer')}
 function bad(e){if(++step<ask.length)go();else done('unknown ('+(e&&(e.message||e.name)||e)+')')}
 function go(){try{pc.createOffer(got,bad,ask[step])}catch(e){bad(e)}}
 try{pc=new R({iceServers:[]})}catch(e){return done('could not start ('+e.name+')')}
 setTimeout(function(){done('no answer')},8000);go()}
setTimeout(rtcCheck,3000);
note('rtc='+!!(window.RTCPeerConnection||window.webkitRTCPeerConnection)+' webgl='+!!window.WebGLRenderingContext+' wasm='+!!window.WebAssembly+' mse='+!!window.MediaSource+' fetch='+!!window.fetch+' stream='+!!window.ReadableStream+' screen='+screen.width+'x'+screen.height);
hi(function(o){begin(o)});
setTimeout(check,3000);
</script></body></html>
"""
