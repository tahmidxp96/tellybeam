import Foundation
import Network

enum Net {
    /// Our address on the interface that routes to `host`.
    static func localIP(toward host: String) -> String? {
        let fd = socket(AF_INET, SOCK_DGRAM, 0)
        defer { close(fd) }
        var a = sockaddr_in()
        a.sin_family = sa_family_t(AF_INET); a.sin_port = in_port_t(9).bigEndian
        guard inet_pton(AF_INET, host, &a.sin_addr) == 1 else { return nil }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &a) { p in
            p.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, len) == 0 && getsockname(fd, $0, &len) == 0 }
        }
        return ok ? String(cString: inet_ntoa(a.sin_addr)) : nil
    }

    static func interfaceIPs() -> [String] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        var out: [String] = []
        for p in sequence(first: list!, next: { $0.pointee.ifa_next }) {
            let f = Int32(p.pointee.ifa_flags)
            guard let sa = p.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                  f & IFF_UP != 0, f & IFF_MULTICAST != 0, f & IFF_LOOPBACK == 0 else { continue }
            out.append(sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { String(cString: inet_ntoa($0.pointee.sin_addr)) })
        }
        return out
    }

    static func ipv4(_ e: NWEndpoint?) -> String? {
        guard case .hostPort(let h, _)? = e else { return nil }
        let s = "\(h)".split(separator: "%").first.map(String.init) ?? ""
        return s.hasPrefix("::ffff:") ? String(s.dropFirst(7)) : s
    }
}

/// Serves the live stream to the TV at an unguessable URL.
final class StreamServer {
    private final class Client {
        let c: NWConnection
        var live = false, waitingForKey = true, pending = 0
        let since = Date()
        init(_ c: NWConnection) { self.c = c }
    }
    let path = "/" + UUID().uuidString.lowercased() + "/live.ts"
    var mime = "video/mp2t", contentFeatures = ""
    var onJoin: (() -> Void)?
    private let q = DispatchQueue(label: "cast.http", qos: .userInteractive)
    private var listener: NWListener?
    private var clients: [ObjectIdentifier: Client] = [:]
    private(set) var port: UInt16 = 0

    func configure(mime: String, features: String) { q.sync { self.mime = mime; contentFeatures = features } }

    func start() async throws {
        let p = NWParameters.tcp
        (p.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options)?.noDelay = true
        let l = try NWListener(using: p)
        listener = l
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
        port = l.port?.rawValue ?? 0
    }

    func stop() {
        q.sync {
            listener?.cancel(); listener = nil
            clients.values.forEach { $0.c.cancel() }
            clients = [:]
        }
    }

    /// Seconds the longest-running viewer has been watching, or nil if nobody is.
    var watching: Double? {
        q.sync { clients.values.filter { $0.live && !$0.waitingForKey }.map { -$0.since.timeIntervalSinceNow }.max() }
    }

    func send(_ chunk: TSChunk) {
        q.async {
            for cl in self.clients.values where cl.live {
                if cl.waitingForKey {
                    guard chunk.isKey else { continue }
                    cl.waitingForKey = false
                }
                if cl.pending > 6_000_000 {     // network stalled: skip ahead to the next keyframe
                    cl.waitingForKey = true
                    self.onJoin?()
                    continue
                }
                cl.pending += chunk.data.count
                cl.c.send(content: chunk.data, completion: .contentProcessed { [weak cl] _ in cl?.pending -= chunk.data.count })
            }
        }
    }

    private func accept(_ c: NWConnection) {
        let cl = Client(c)
        clients[ObjectIdentifier(cl)] = cl
        c.stateUpdateHandler = { [weak self, weak cl] st in
            guard let self, let cl else { return }
            switch st {
            case .failed, .cancelled: self.clients[ObjectIdentifier(cl)] = nil
            default: break
            }
        }
        c.start(queue: q)
        readRequest(cl, Data())
    }

    private func readRequest(_ cl: Client, _ acc: Data) {
        cl.c.receive(minimumIncompleteLength: 1, maximumLength: 8192) { [weak self] d, _, eof, err in
            guard let self else { return }
            let buf = acc + (d ?? Data())
            if let end = buf.range(of: Data("\r\n\r\n".utf8)) {
                self.respond(cl, String(decoding: buf[..<end.lowerBound], as: UTF8.self))
            } else if eof || err != nil || buf.count > 16384 {
                cl.c.cancel()
            } else {
                self.readRequest(cl, buf)
            }
        }
    }

    private func respond(_ cl: Client, _ request: String) {
        let f = request.split(separator: "\r\n").first?.split(separator: " ") ?? []
        let method = f.first ?? "", ok = f.count > 1 && f[1] == path && (method == "GET" || method == "HEAD")
        logLine("HTTP \(method) from \(Net.ipv4(cl.c.endpoint) ?? "?") -> \(ok ? 200 : 404)")
        let head = ok
            ? "HTTP/1.1 200 OK\r\nContent-Type: \(mime)\r\nAccept-Ranges: none\r\nCache-Control: no-cache\r\nConnection: close\r\ntransferMode.dlna.org: Streaming\r\ncontentFeatures.dlna.org: \(contentFeatures)\r\n\r\n"
            : "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
        let stream = ok && method == "GET"
        cl.c.send(content: Data(head.utf8), completion: .contentProcessed { _ in if !stream { cl.c.cancel() } })
        guard stream else { return }
        cl.live = true
        onJoin?()
        watchForClose(cl)
    }

    private func watchForClose(_ cl: Client) {
        cl.c.receive(minimumIncompleteLength: 1, maximumLength: 1024) { [weak self] _, _, eof, err in
            if eof || err != nil { cl.c.cancel() } else { self?.watchForClose(cl) }
        }
    }
}

private let logFile: FileHandle? = {
    let u = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/TellyBeam.log")
    let size = (try? FileManager.default.attributesOfItem(atPath: u.path)[.size] as? Int) ?? 0
    if size == 0 || size > 1_000_000 { try? Data().write(to: u) }
    chmod(u.path, 0o600)        // for this user only
    let fd = open(u.path, O_WRONLY | O_APPEND)      // append, so that two copies running cannot overwrite each other
    let h = fd < 0 ? nil : FileHandle(fileDescriptor: fd, closeOnDealloc: false)
    try? h?.write(contentsOf: Data("--- started \(Date())\n".utf8))
    return h
}()

func logLine(_ s: String) {
    let d = Data((s + "\n").utf8)
    FileHandle.standardError.write(d)
    try? logFile?.write(contentsOf: d)
}
