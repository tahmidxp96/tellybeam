import Foundation

struct Renderer: Hashable {
    let name, model, host: String
    let avTransport: URL
    let connectionManager: URL?
}

enum DLNA {
    /// SSDP search. With `host`, asks that address directly instead of the whole network.
    static func discover(host: String? = nil, seconds: Double = 3) async throws -> [Renderer] {
        let locations = try await withCheckedThrowingContinuation { (k: CheckedContinuation<Set<URL>, Error>) in
            DispatchQueue.global().async { k.resume(with: Result { try search(host: host, seconds: seconds) }) }
        }
        return await withTaskGroup(of: Renderer?.self) { g in
            for u in locations { g.addTask { try? await describe(u) } }
            var seen = Set<URL>(), out: [Renderer] = []
            for await r in g { if let r, seen.insert(r.avTransport).inserted { out.append(r) } }
            return out.sorted { $0.name < $1.name }
        }
    }

    static func find(host: String) async throws -> Renderer {
        if let r = try? await discover(host: host, seconds: 1.5).first { return r }
        // Some TVs only answer a search sent to the whole network.
        if let r = try? await discover().first(where: { $0.host == host }) { return r }
        // Sony Bravia's usual description address, for sets that ignore a direct search.
        if let r = try? await describe(URL(string: "http://\(host):52323/dmr.xml")!) { return r }
        throw CastError("No DLNA screen answered at \(host). Check the TV is on and its Renderer / Home Network option is enabled.")
    }

    private static func search(host: String?, seconds: Double) throws -> Set<URL> {
        var socks: [Int32] = []
        defer { socks.forEach { close($0) } }
        var found = Set<URL>(), sent = false, lastErr: Int32 = 0
        let target = host ?? "239.255.255.250"
        for ip in host == nil ? Net.interfaceIPs() : ["0.0.0.0"] {
            let fd = socket(AF_INET, SOCK_DGRAM, 0)
            guard fd >= 0 else { continue }
            socks.append(fd)
            var a = sockaddr_in()
            a.sin_family = sa_family_t(AF_INET)
            inet_pton(AF_INET, ip, &a.sin_addr)
            _ = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, 16) } }
            setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &a.sin_addr, 4)
            var ttl: UInt8 = 4
            setsockopt(fd, IPPROTO_IP, IP_MULTICAST_TTL, &ttl, 1)
            _ = fcntl(fd, F_SETFL, O_NONBLOCK)
        }
        var dst = sockaddr_in()
        dst.sin_family = sa_family_t(AF_INET); dst.sin_port = in_port_t(1900).bigEndian
        guard inet_pton(AF_INET, target, &dst.sin_addr) == 1 else { throw CastError("\"\(target)\" is not an IP address.") }
        let start = Date()
        var rounds = 0
        while -start.timeIntervalSinceNow < seconds {
            if Double(rounds) * 0.7 <= -start.timeIntervalSinceNow, rounds < 3 {
                rounds += 1
                for st in ["urn:schemas-upnp-org:device:MediaRenderer:1", "urn:schemas-upnp-org:service:AVTransport:1"] {
                    let m = Array("M-SEARCH * HTTP/1.1\r\nHOST: \(target):1900\r\nMAN: \"ssdp:discover\"\r\nMX: 1\r\nST: \(st)\r\n\r\n".utf8)
                    for fd in socks {
                        let n = withUnsafePointer(to: &dst) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { sendto(fd, m, m.count, 0, $0, 16) } }
                        if n > 0 { sent = true } else { lastErr = errno }
                    }
                }
            }
            var fds = socks.map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
            poll(&fds, nfds_t(fds.count), 100)
            for f in fds where f.revents & Int16(POLLIN) != 0 {
                var b = [UInt8](repeating: 0, count: 4096)
                let n = recv(f.fd, &b, b.count, 0)
                guard n > 0 else { continue }
                for line in String(decoding: b[..<n], as: UTF8.self).components(separatedBy: "\r\n")
                where line.lowercased().hasPrefix("location:") {
                    if let u = URL(string: line.dropFirst(9).trimmingCharacters(in: .whitespaces)), u.scheme == "http" { found.insert(u) }
                }
            }
        }
        if !sent {
            throw CastError(lastErr == EHOSTUNREACH
                ? "macOS is blocking local network access. Turn on TellyBeam in System Settings > Privacy & Security > Local Network."
                : "Could not search the network. Are you connected to Wi-Fi or Ethernet?")
        }
        return found
    }

    static func describe(_ url: URL) async throws -> Renderer {
        var req = URLRequest(url: url); req.timeoutInterval = 4
        let xml = String(decoding: try await URLSession.shared.data(for: req).0, as: UTF8.self)
        func control(_ type: String) -> URL? {
            for svc in all("service", xml) where svc.contains("service:\(type):") {
                if let p = all("controlURL", svc).first { return URL(string: unescape(p), relativeTo: url)?.absoluteURL }
            }
            return nil
        }
        guard let av = control("AVTransport"), let host = av.host, host == url.host else { throw CastError("Not a renderer") }
        return Renderer(name: unescape(all("friendlyName", xml).first ?? host), model: unescape(all("modelName", xml).first ?? ""),
                        host: host, avTransport: av, connectionManager: control("ConnectionManager"))
    }

    static func all(_ tag: String, _ xml: String) -> [String] {
        let re = try! NSRegularExpression(pattern: "<(?:\\w+:)?\(tag)(?:\\s[^>]*)?>(.*?)</(?:\\w+:)?\(tag)>", options: .dotMatchesLineSeparators)
        return re.matches(in: xml, range: NSRange(xml.startIndex..., in: xml)).map {
            String(xml[Range($0.range(at: 1), in: xml)!]).trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
    static func escape(_ s: String) -> String {
        s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
    static func unescape(_ s: String) -> String {
        s.replacingOccurrences(of: "&lt;", with: "<").replacingOccurrences(of: "&gt;", with: ">")
            .replacingOccurrences(of: "&quot;", with: "\"").replacingOccurrences(of: "&apos;", with: "'")
            .replacingOccurrences(of: "&amp;", with: "&")
    }

    @discardableResult
    static func soap(_ url: URL, _ service: String, _ action: String, _ args: [(String, String)]) async throws -> String {
        let urn = "urn:schemas-upnp-org:service:\(service):1"
        let body = "<?xml version=\"1.0\" encoding=\"utf-8\"?><s:Envelope xmlns:s=\"http://schemas.xmlsoap.org/soap/envelope/\" s:encodingStyle=\"http://schemas.xmlsoap.org/soap/encoding/\"><s:Body><u:\(action) xmlns:u=\"\(urn)\">"
            + args.map { "<\($0.0)>\(escape($0.1))</\($0.0)>" }.joined() + "</u:\(action)></s:Body></s:Envelope>"
        var r = URLRequest(url: url)
        r.httpMethod = "POST"; r.timeoutInterval = 10
        r.setValue("text/xml; charset=\"utf-8\"", forHTTPHeaderField: "Content-Type")
        r.setValue("\"\(urn)#\(action)\"", forHTTPHeaderField: "SOAPACTION")
        r.httpBody = Data(body.utf8)
        let (d, resp) = try await URLSession.shared.data(for: r)
        let text = String(decoding: d, as: UTF8.self), code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard code == 200 else {
            if action == "Play", all("errorCode", text).first == "501" {
                throw CastError("The TV refused to start playback. Check its screen is on and showing the Home menu or a TV channel, look for an \"allow this device\" message, and check that this Mac is allowed in the TV's network Renderer settings.")
            }
            throw CastError("The TV refused \(action) (\(all("errorDescription", text).first ?? "HTTP \(code)"), code \(all("errorCode", text).first ?? "-")).")
        }
        return text
    }
}

protocol CastSession: AnyObject {
    var onEnded: ((String) -> Void)? { get set }
    func start() async throws
    func stop() async
}

final class DLNASession: CastSession {
    var onEnded: ((String) -> Void)?
    private let tv: Renderer, pipeline: Pipeline, server = StreamServer()
    private var monitor: Task<Void, Never>?

    init(_ tv: Renderer, _ s: StreamSettings) {
        self.tv = tv
        pipeline = Pipeline(s)
    }

    func start() async throws {
        guard let ip = Net.localIP(toward: tv.host) else { throw CastError("No network route to the TV.") }
        pipeline.onChunk = { [server] in server.send($0) }
        pipeline.onFailure = { [weak self] in self?.onEnded?($0) }
        server.onJoin = { [weak pipeline] in pipeline?.requestKeyframe(0) }
        try await server.start()
        try await pipeline.start()
        let url = "http://\(ip):\(server.port)\(server.path)"

        var firstError: Error?
        for (mime, pn) in await formats() {
            try Task.checkCancellation()
            // Live, not seekable, streaming transfer, DLNA 1.5.
            let features = pn.map { "DLNA.ORG_PN=\($0);" } ?? ""
            let info = features + "DLNA.ORG_OP=00;DLNA.ORG_CI=1;DLNA.ORG_FLAGS=8D700000000000000000000000000000"
            server.configure(mime: mime, features: info)
            logLine("Trying \(mime) \(pn ?? "(no profile)")")
            let didl = "<DIDL-Lite xmlns=\"urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/\" xmlns:dc=\"http://purl.org/dc/elements/1.1/\" xmlns:upnp=\"urn:schemas-upnp-org:metadata-1-0/upnp/\"><item id=\"0\" parentID=\"-1\" restricted=\"1\"><dc:title>Mac screen</dc:title><upnp:class>object.item.videoItem</upnp:class><res protocolInfo=\"http-get:*:\(mime):\(info)\">\(url)</res></item></DIDL-Lite>"
            do {
                _ = try? await DLNA.soap(tv.avTransport, "AVTransport", "Stop", [("InstanceID", "0")])
                try await DLNA.soap(tv.avTransport, "AVTransport", "SetAVTransportURI",
                                    [("InstanceID", "0"), ("CurrentURI", url), ("CurrentURIMetaData", didl)])
                try await DLNA.soap(tv.avTransport, "AVTransport", "Play", [("InstanceID", "0"), ("Speed", "1")])
                // TVs often probe with short requests first; only a steady reader counts as playing.
                var tick = 0
                for _ in 0..<48 {
                    try await Task.sleep(nanoseconds: 250_000_000)
                    if (server.watching ?? 0) >= 4 { startMonitor(); return }
                    tick += 1
                    if tick % 8 == 0, server.watching == nil {
                        try await DLNA.soap(tv.avTransport, "AVTransport", "GetTransportInfo", [("InstanceID", "0")])
                    }
                }
            } catch is CancellationError { throw CancellationError() } catch is URLError {
                // Some sets crash and reboot when told to play. Never retry into that.
                throw CastError("The TV stopped responding when asked to play, and may be restarting. TellyBeam has stopped trying. If this repeats, this TV can't play the stream; use HDMI instead.")
            } catch {
                logLine("  \(error.localizedDescription)")
                if firstError == nil { firstError = error }   // later formats are less likely, so less telling
            }
        }
        throw firstError ?? CastError("The TV accepted the request but did not play the stream.")
    }

    /// Formats to offer, best match for what the TV advertises first.
    private func formats() async -> [(String, String?)] {
        var out: [(String, String?)] = [], generic = ["video/mp2t", "video/mpeg", "video/vnd.dlna.mpeg-tts"]
        if let cm = tv.connectionManager,
           let x = try? await DLNA.soap(cm, "ConnectionManager", "GetProtocolInfo", []), let sink = DLNA.all("Sink", x).first {
            let entries = DLNA.unescape(sink).split(separator: ",").map { $0.split(separator: ":", maxSplits: 3).map(String.init) }
            let listed = Set(entries.filter { $0.count == 4 }.map { $0[2] })
            generic = generic.filter(listed.contains) + generic.filter { !listed.contains($0) }
            // *_ISO profiles are plain 188-byte transport streams, which is what we send.
            for e in entries where e.count == 4 && e[3].contains("AVC_TS") {
                if let pn = e[3].split(separator: ";").first(where: { $0.hasPrefix("DLNA.ORG_PN=") })?.dropFirst(12), pn.hasSuffix("_ISO") {
                    out.append((e[2], String(pn)))
                    break
                }
            }
        }
        return out + generic.map { ($0, nil) }
    }

    private func startMonitor() {
        monitor = Task { [weak self] in
            var idle = 0
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                guard let self, !Task.isCancelled else { return }
                idle = self.server.watching == nil ? idle + 1 : 0
                if idle >= 8 { self.onEnded?("The TV stopped playing."); return }
            }
        }
    }

    func stop() async {
        monitor?.cancel()
        _ = try? await DLNA.soap(tv.avTransport, "AVTransport", "Stop", [("InstanceID", "0")])
        await pipeline.stop()
        server.stop()
    }
}
