import AppKit

/// The mouse pointer, sent apart from the picture: the TV moves a small image at once instead of unpacking new squares for every step.
/// Used only while every TV can draw it; otherwise the pointer stays part of the captured picture.
final class PointerFeed {
    typealias Send = (Data, @escaping () -> Void) -> Void
    /// Where the captured screen lies inside the 1920 x 1080 picture.
    struct View {
        var screen: CGRect, picture: CGRect
        var scale: CGFloat { picture.width / max(1, screen.width) }

        /// As large as possible and in the middle.
        static func fit(_ s: CGRect, width w: CGFloat, height h: CGFloat) -> CGRect {
            let k = min(w / max(1, s.width), h / max(1, s.height))
            return CGRect(x: (w - s.width * k) / 2, y: (h - s.height * k) / 2, width: s.width * k, height: s.height * k)
        }
        /// The area macOS reports, in pixels or in points: only one of the two fills the picture. Nil when neither does.
        static func area(_ r: CGRect, _ scale: CGFloat, width w: CGFloat, height h: CGFloat) -> CGRect? {
            for k in [1, scale] {
                let a = CGRect(x: r.minX * k, y: r.minY * k, width: r.width * k, height: r.height * k)
                if abs(a.width - w) < 3 || abs(a.height - h) < 3, a.maxX < w + 3, a.maxY < h + 3 { return a }
            }
            return nil
        }
    }

    private let q = DispatchQueue(label: "cast.pointer", qos: .userInteractive)
    private var timer: DispatchSourceTimer?, ticks = 0
    private var outs: [ObjectIdentifier: Out] = [:]
    private var shape: Data?, view: View?, looking = false
    private let where_: () -> CGPoint?, viewNow: () -> View
    private final class Out { let send: Send; var busy = false, last = Data(), shape: Data?; init(_ s: @escaping Send) { send = s } }

    init(place: @escaping () -> CGPoint?, view: @escaping () -> View) { where_ = place; viewNow = view }

    /// The TVs that draw the pointer themselves. None stops the work.
    func set(_ list: [ObjectIdentifier: Send]) {
        q.async {
            for (id, o) in self.outs where list[id] == nil { o.send(Self.hidden, {}) }
            self.outs = self.outs.filter { list[$0.key] != nil }
            for (id, s) in list where self.outs[id] == nil { self.outs[id] = Out(s) }
            if self.outs.isEmpty { self.timer?.cancel(); self.timer = nil; return }
            guard self.timer == nil else { return }
            let t = DispatchSource.makeTimerSource(flags: .strict, queue: self.q)
            t.schedule(deadline: .now(), repeating: 0.008, leeway: .milliseconds(1))
            t.setEventHandler { [weak self] in self?.tick() }
            t.resume(); self.timer = t
        }
    }

    private static let hidden = message(3, [0, 0, 0])
    private static func message(_ kind: UInt8, _ n: [Int]) -> Data {
        var d = Data([0, 0, 0, 0, 0, 0, kind])
        for v in n { let u = UInt16(clamping: v); d.append(UInt8(u & 255)); d.append(UInt8(u >> 8)) }
        return d
    }

    /// In sixteenths of a picture pixel. Nil when the point is not on this screen.
    static func place(_ p: CGPoint, _ v: View) -> (x: Int, y: Int)? {
        guard v.screen.contains(p) else { return nil }
        return (Int(((p.x - v.screen.minX) * v.scale + v.picture.minX) * 16), Int(((p.y - v.screen.minY) * v.scale + v.picture.minY) * 16))
    }

    private func tick() {
        ticks += 1
        if ticks % 12 == 1 { view = viewNow(); look() }     // about ten times a second
        guard let v = view else { return }
        let at = shape == nil ? nil : where_().flatMap { Self.place($0, v) }
        let m = at.map { Self.message(3, [$0.x, $0.y, 1]) } ?? Self.hidden
        for o in outs.values where !o.busy {        // a slow network gets the newest place, never a queue of old ones
            var d: Data?
            if let shape, o.shape != shape { o.shape = shape; o.last = Data(); d = shape } else if o.last != m { o.last = m; d = m }
            guard let d else { continue }
            o.busy = true
            o.send(d) { self.q.async { o.busy = false } }
        }
    }

    private func look() {
        guard !looking, let scale = view?.scale else { return }
        looking = true
        DispatchQueue.main.async {
            let c = NSCursor.currentSystem      // nil while an app hides the pointer
            let d = c.flatMap { Self.picture($0, scale) }
            self.q.async { self.looking = false; self.shape = d }
        }
    }

    /// The pointer as a PNG at twice the size it is shown at, with its hot spot and size in sixteenths of a picture pixel.
    static func picture(_ c: NSCursor, _ scale: CGFloat) -> Data? {
        let size = c.image.size, w = Int((size.width * scale * 2).rounded(.up)), h = Int((size.height * scale * 2).rounded(.up))
        guard w > 1, h > 1, w <= 1024, h <= 1024,
              let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true,
                                         isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
              let g = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState(); defer { NSGraphicsContext.restoreGraphicsState() }
        NSGraphicsContext.current = g; g.imageInterpolation = .high
        c.image.draw(in: NSRect(x: 0, y: 0, width: w, height: h))
        g.flushGraphics()
        guard let png = rep.representation(using: .png, properties: [:]) else { return nil }
        return message(4, [Int(c.hotSpot.x * scale * 16), Int(c.hotSpot.y * scale * 16), Int(size.width * scale * 16), Int(size.height * scale * 16)]) + png
    }
}
