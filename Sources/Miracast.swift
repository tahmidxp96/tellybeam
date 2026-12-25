import Foundation
import Network

/// Miracast over an existing network ([MS-MICE]). macOS has no public Wi-Fi Direct API, so ordinary
/// Miracast is impossible; receivers that also listen on TCP 7250 can be reached this way.
final class MiracastSession: CastSession {
    var onEnded: ((String) -> Void)?
    private let endpoint: NWEndpoint
    private var settings: StreamSettings
    private let q = DispatchQueue(label: "cast.miracast", qos: .userInteractive)
    private let sourceID = withUnsafeBytes(of: UUID().uuid) { Array($0) }
    private let name = Array((Host.current().localizedName ?? "Mac").prefix(60))
    private var control: NWConnection?, listener: NWListener?, rtsp: NWConnection?
    private var pipeline: Pipeline?
    private var peer = ""
    private var ready: CheckedContinuation<Void, Error>?
    private var finished = false

    // RTSP
    private var inbox = Data(), cseq = 0
    private var waiting: [Int: (Int, String) -> Void] = [:]
    private var gotM1 = false, gotM2 = false, negotiating = false
    private let session = String(UInt32.random(in: 10_000_000...99_999_999))
    private var keepalive: DispatchSourceTimer?

    // RTP
    private var udp: Int32 = -1, seq = UInt16.random(in: 0...UInt16.max), rtpPort: UInt16 = 0
    private let ssrc = UInt32.random(in: 1...UInt32.max)
    private let rtpQ = DispatchQueue(label: "cast.rtp", qos: .userInteractive)

    init(_ endpoint: NWEndpoint, _ s: StreamSettings) {
        self.endpoint = endpoint
        settings = s
        settings.baseline = true
        settings.padToBitrate = false
        settings.delay = 0.12
        settings.keyframeSeconds = 5      // the receiver asks for extra keyframes when it needs them
        settings.bitrate = min(s.bitrate, 8_000_000)
    }

    func start() async throws {
        let c = NWConnection(to: endpoint, using: .tcp)
        control = c
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
            var done = false
            func finish(_ r: Result<Void, Error>) { if !done { done = true; k.resume(with: r) } }
            let refused = CastError("This receiver does not accept casting over the network (port 7250 is closed). Microsoft lists only its 4K adapter as able to; older adapters need Wi-Fi Direct, which macOS does not offer.")
            c.stateUpdateHandler = { st in
                switch st {
                case .ready: finish(.success(()))
                case .failed: finish(.failure(refused))
                case .waiting(let e): logLine("Miracast connect: \(e)"); c.cancel(); finish(.failure(refused))
                case .cancelled: finish(.failure(CancellationError()))
                default: break
                }
            }
            c.start(queue: q)
            q.asyncAfter(deadline: .now() + 6) { if !done { finish(.failure(refused)); c.cancel() } }
        }
        peer = Net.ipv4(c.currentPath?.remoteEndpoint) ?? Net.ipv4(endpoint) ?? ""
        logLine("Miracast control connected to \(peer)")

        let p = NWParameters.tcp
        p.allowLocalEndpointReuse = true
        let l = try NWListener(using: p, on: 7236)
        listener = l
        l.newConnectionHandler = { [weak self] in self?.accept($0) }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (k: CheckedContinuation<Void, Error>) in
                q.async {
                    self.ready = k
                    l.stateUpdateHandler = { [weak self] st in
                        guard let self else { return }
                        switch st {
                        case .ready:
                            c.send(content: self.message(1, withPort: true), completion: .idempotent)
                            self.readControl()
                        case .failed(let e): self.end("Could not listen on port 7236: \(e.localizedDescription)")
                        default: break
                        }
                    }
                    l.start(queue: self.q)
                    self.q.asyncAfter(deadline: .now() + 20) {
                        if self.ready != nil { self.end("The receiver did not start the session. It may require a PIN or encryption, which this app does not support.") }
                    }
                }
            }
        } onCancel: { q.async { self.end("Cancelled") } }
    }

    func stop() async {
        if let pl = q.sync(execute: { () -> Pipeline? in
            finished = true
            if let k = ready { ready = nil; k.resume(throwing: CancellationError()) }
            keepalive?.cancel(); keepalive = nil
            if rtsp != nil { request("SET_PARAMETER", "rtsp://localhost/wfd1.0", body: "wfd_trigger_method: TEARDOWN\r\n") }
            control?.send(content: message(2, withPort: false), completion: .idempotent)
            defer { pipeline = nil }
            return pipeline
        }) { await pl.stop() }
        try? await Task.sleep(nanoseconds: 300_000_000)   // let the goodbye messages go out
        q.sync { rtsp?.cancel(); control?.cancel(); listener?.cancel() }
        rtpQ.sync { if udp >= 0 { close(udp); udp = -1 } }
    }

    private func end(_ why: String) {
        guard !finished else { return }
        finished = true
        if let k = ready { ready = nil; k.resume(throwing: CastError(why)) } else { onEnded?(why) }
    }

    // MARK: MS-MICE (TCP 7250)

    private func message(_ command: UInt8, withPort: Bool) -> Data {
        func tlv(_ t: UInt8, _ v: [UInt8]) -> [UInt8] { [t, UInt8(v.count >> 8), UInt8(v.count & 0xFF)] + v }
        var b = tlv(0, String(name).utf16.flatMap { [UInt8($0 & 0xFF), UInt8($0 >> 8)] })
        if withPort { b += tlv(2, [0x1C, 0x44]) }   // 7236
        b += tlv(3, sourceID)
        let n = b.count + 4
        return Data([UInt8(n >> 8), UInt8(n & 0xFF), 1, command] + b)
    }

    private func readControl() {
        control?.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] _, _, eof, err in
            guard let self else { return }
            if eof || err != nil {
                if self.rtsp == nil { self.end("The receiver closed the connection.") }
            } else { self.readControl() }
        }
    }

    // MARK: RTSP

    private func accept(_ c: NWConnection) {
        guard rtsp == nil, Net.ipv4(c.endpoint) == peer else { c.cancel(); return }
        rtsp = c
        c.start(queue: q)
        readRTSP()
        request("OPTIONS", "*", headers: ["Require: org.wfa.wfd1.0"]) { [weak self] _, _ in
            self?.gotM1 = true; self?.negotiate()
        }
    }

    private func readRTSP() {
        rtsp?.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] d, _, eof, err in
            guard let self else { return }
            if let d { self.inbox += d; self.parse() }
            if eof || err != nil { self.end("The receiver disconnected.") } else { self.readRTSP() }
        }
    }

    private func parse() {
        while let r = inbox.range(of: Data("\r\n\r\n".utf8)) {
            let lines = String(decoding: inbox[..<r.lowerBound], as: UTF8.self).components(separatedBy: "\r\n")
            var h: [String: String] = [:]
            for l in lines.dropFirst() {
                if let i = l.firstIndex(of: ":") { h[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces) }
            }
            let n = max(0, Int(h["content-length"] ?? "") ?? 0)
            guard n < 65536 else { return end("Bad reply from receiver.") }
            guard inbox.distance(from: r.upperBound, to: inbox.endIndex) >= n else { return }
            let body = String(decoding: inbox[r.upperBound..<r.upperBound + n], as: UTF8.self)
            inbox = Data(inbox[(r.upperBound + n)...])
            let f = (lines.first ?? "").split(separator: " ")
            logLine("RTSP < \(lines.first ?? "")")
            if f.first?.hasPrefix("RTSP/") == true {
                let id = Int(h["cseq"] ?? "") ?? -1
                waiting.removeValue(forKey: id)?(f.count > 1 ? Int(f[1]) ?? 0 : 0, body)
            } else if let m = f.first { handle(String(m), h, body) }
        }
    }

    private func request(_ method: String, _ uri: String, headers: [String] = [], body: String = "",
                         reply: ((Int, String) -> Void)? = nil) {
        cseq += 1
        waiting[cseq] = reply
        var lines = ["\(method) \(uri) RTSP/1.0", "CSeq: \(cseq)"] + headers
        if !body.isEmpty { lines += ["Content-Type: text/parameters", "Content-Length: \(body.utf8.count)"] }
        logLine("RTSP > \(lines[0])")
        rtsp?.send(content: Data((lines.joined(separator: "\r\n") + "\r\n\r\n" + body).utf8), completion: .idempotent)
    }

    private func reply(_ h: [String: String], _ extra: [String] = [], status: String = "200 OK") {
        let lines = ["RTSP/1.0 \(status)", "CSeq: \(h["cseq"] ?? "0")"] + extra
        rtsp?.send(content: Data((lines.joined(separator: "\r\n") + "\r\n\r\n").utf8), completion: .idempotent)
    }

    private func handle(_ method: String, _ h: [String: String], _ body: String) {
        switch method {
        case "OPTIONS":
            reply(h, ["Public: org.wfa.wfd1.0, SETUP, TEARDOWN, PLAY, PAUSE, GET_PARAMETER, SET_PARAMETER"])
            gotM2 = true; negotiate()
        case "SETUP":
            if let r = (h["transport"] ?? "").range(of: #"client_port=\d+"#, options: .regularExpression),
               let p = UInt16(h["transport"]![r].dropFirst(12)) { rtpPort = p }
            guard openRTP() else { reply(h, status: "461 Unsupported Transport"); return end("Could not open the video channel.") }
            reply(h, ["Session: \(session);timeout=60", "Transport: RTP/AVP/UDP;unicast;client_port=\(rtpPort);server_port=\(localPort())"])
        case "PLAY":
            reply(h, ["Session: \(session)"])
            play()
        case "SET_PARAMETER":
            reply(h)
            if body.contains("wfd_idr_request") { pipeline?.requestKeyframe(0) }
        case "TEARDOWN":
            reply(h, ["Session: \(session)"])
            end("The receiver ended the session.")
        case "GET_PARAMETER", "PAUSE": reply(h, ["Session: \(session)"])
        default: reply(h, status: "501 Not Implemented")
        }
    }

    private func negotiate() {
        guard gotM1, gotM2, !negotiating else { return }
        negotiating = true
        request("GET_PARAMETER", "rtsp://localhost/wfd1.0",
                body: "wfd_video_formats\r\nwfd_audio_codecs\r\nwfd_client_rtp_ports\r\n") { [weak self] code, body in
            guard let self else { return }
            guard code == 200 else { return self.end("The receiver rejected capability negotiation (\(code)).") }
            var cap: [String: String] = [:]
            for l in body.components(separatedBy: "\r\n") {
                if let i = l.firstIndex(of: ":") { cap[String(l[..<i])] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces) }
            }
            let v = (cap["wfd_video_formats"] ?? "").split(whereSeparator: { $0 == " " || $0 == "," }).map(String.init)
            let level = v.count > 3 ? UInt32(v[3], radix: 16) ?? 1 : 1
            let cea = v.count > 4 ? UInt32(v[4], radix: 16) ?? 1 : 1
            let bits: UInt32, lvl: String
            if cea & 0x80 != 0, level >= 4 { (self.settings.width, self.settings.height, bits, lvl) = (1920, 1080, 0x80, "04") }
            else if cea & 0x20 != 0 { (self.settings.width, self.settings.height, bits, lvl) = (1280, 720, 0x20, "01") }
            else { return self.end("The receiver supports neither 1080p30 nor 720p30.") }
            let aac = (cap["wfd_audio_codecs"] ?? "").split(separator: ",").contains {
                let p = $0.split(separator: " ")
                return p.count > 1 && p[0] == "AAC" && (UInt32(p[1], radix: 16) ?? 0) & 1 != 0
            }
            self.settings.audio = self.settings.audio && aac
            let ports = (cap["wfd_client_rtp_ports"] ?? "").split(separator: " ")
            self.rtpPort = ports.count > 1 ? UInt16(ports[1]) ?? 0 : 0
            guard self.rtpPort > 0 else { return self.end("The receiver gave no video port.") }

            let ip = Net.localIP(toward: self.peer) ?? "localhost"
            var b = "wfd_video_formats: 00 00 01 \(lvl) \(String(format: "%08X", bits)) 00000000 00000000 00 0000 0000 00 none none\r\n"
            if self.settings.audio { b += "wfd_audio_codecs: AAC 00000001 00\r\n" }
            b += "wfd_presentation_URL: rtsp://\(ip)/wfd1.0/streamid=0 none\r\n"
            b += "wfd_client_rtp_ports: RTP/AVP/UDP;unicast \(self.rtpPort) 0 mode=play\r\n"
            self.request("SET_PARAMETER", "rtsp://localhost/wfd1.0", body: b) { [weak self] code, _ in
                guard code == 200 else { self?.end("The receiver rejected the video format (\(code))."); return }
                self?.request("SET_PARAMETER", "rtsp://localhost/wfd1.0", body: "wfd_trigger_method: SETUP\r\n")
            }
        }
    }

    private func play() {
        guard pipeline == nil, !finished else { pipeline?.requestKeyframe(0); return }
        let p = Pipeline(settings)
        pipeline = p
        p.onChunk = { [weak self] c in self?.sendRTP(c) }
        p.onFailure = { [weak self] why in self?.q.async { self?.end(why) } }
        Task {
            do {
                try await p.start()
                q.async { if let k = self.ready { self.ready = nil; k.resume() } }
            } catch { q.async { self.end(error.localizedDescription) } }
        }
        let t = DispatchSource.makeTimerSource(queue: q)
        t.schedule(deadline: .now() + 25, repeating: 25)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            self.request("GET_PARAMETER", "rtsp://localhost/wfd1.0", headers: ["Session: \(self.session)"])
        }
        t.resume()
        keepalive = t
    }

    // MARK: RTP

    private func openRTP() -> Bool {
        rtpQ.sync {
            if udp >= 0 { close(udp) }
            udp = socket(AF_INET, SOCK_DGRAM, 0)
            var size: Int32 = 2_000_000
            setsockopt(udp, SOL_SOCKET, SO_SNDBUF, &size, 4)
            var a = sockaddr_in()
            a.sin_family = sa_family_t(AF_INET); a.sin_port = rtpPort.bigEndian
            guard inet_pton(AF_INET, peer, &a.sin_addr) == 1 else { return false }
            return withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(udp, $0, 16) == 0 } }
        }
    }

    private func localPort() -> UInt16 {
        var a = sockaddr_in(), n = socklen_t(16)
        _ = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(udp, $0, &n) } }
        return UInt16(bigEndian: a.sin_port)
    }

    private func sendRTP(_ c: TSChunk) {
        rtpQ.async {
            guard self.udp >= 0 else { return }
            let bytes = [UInt8](c.data), t = c.rtpTime, s = self.ssrc
            var i = 0
            while i < bytes.count {
                let n = min(188 * 7, bytes.count - i)
                var p: [UInt8] = [0x80, 33, UInt8(self.seq >> 8), UInt8(self.seq & 0xFF)]
                for v in [t, s] { p += [UInt8(v >> 24), UInt8(v >> 16 & 0xFF), UInt8(v >> 8 & 0xFF), UInt8(v & 0xFF)] }
                p += bytes[i..<i + n]
                self.seq &+= 1
                var tries = 0
                while send(self.udp, p, p.count, 0) < 0, errno == ENOBUFS, tries < 20 { tries += 1; usleep(500) }
                i += n
            }
        }
    }
}
