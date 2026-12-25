import CoreVideo
import Metal

/// The correction for a TV seen from the side. Nothing here is guessed from a panel type or an angle: the person matches four
/// patches on the TV from their own seat, which says what this screen really does to its grays from there.
struct ViewingAngle: Codable, Equatable {
    /// The grays that were matched: 1/16, 1/8, 1/4, 1/2 and 3/4 of full light on a screen with the standard gamma of 2.2.
    static let marks: [Double] = [72, 99, 136, 186, 224]
    var on = false
    var seat: [Double]?             // what the TV has to be sent for each of the marks to look right from the seat
    var amount = 1.0                // 1: as measured, 0.5: halfway, for when others watch from the front
    var active: Bool { on && seat != nil }

    /// Refuses anything that could not come from a real match: it has to rise all the way and stay within reach.
    static func valid(_ s: [Double]) -> Bool {
        guard s.count == marks.count, zip(s, marks).allSatisfy({ $0 >= $1 * 0.15 && $0 <= min(253, $1 * 1.35) }) else { return false }
        return zip([0] + s, s + [255]).allSatisfy { $1 - $0 >= 2 }
    }

    /// What to send for every brightness, as 33 even steps from 0 to 1. A smooth curve through the marks that never turns back.
    var curve: [Float] {
        let x = [0] + Self.marks.map { $0 / 255 } + [1]
        let y = [0] + zip(Self.marks, seat ?? Self.marks).map { ($0 + ($1 - $0) * amount) / 255 } + [1]
        let n = x.count, d = (0..<n - 1).map { (y[$0 + 1] - y[$0]) / (x[$0 + 1] - x[$0]) }
        var m = [d[0]] + (1..<n - 1).map { 2 * d[$0 - 1] * d[$0] / (d[$0 - 1] + d[$0]) } + [d[n - 2]]
        for i in 0..<n - 1 { m[i] = min(m[i], 3 * d[i]); m[i + 1] = min(m[i + 1], 3 * d[i]) }
        return (0...32).map { k in
            let v = Double(k) / 32, i = min(n - 2, x.lastIndex { $0 <= v }!), h = x[i + 1] - x[i], t = (v - x[i]) / h, u = 1 - t
            return Float((1 + 2 * t) * u * u * y[i] + t * u * u * h * m[i] + t * t * (3 - 2 * t) * y[i + 1] - t * t * u * h * m[i + 1])
        }
    }

    /// For the notice on the TV.
    var text: String { !on ? "Off" : seat == nil ? "Not matched to your seat yet" : "Matched to your seat" + (amount < 1 ? ", half" : "") }

    static var saved: ViewingAngle {
        get { UserDefaults.standard.data(forKey: "seat").flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? .init() }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "seat") }
    }
}

/// Sends every red, green and blue through the measured curve, as the panel bends each of them on its own. That brings washed-out
/// colors back too, without a made-up amount of extra color. Runs on the Mac's graphics chip, before sending.
final class AngleFilter {
    private let queue: MTLCommandQueue, luma, chroma: MTLComputePipelineState
    private var cache: CVMetalTextureCache?, pool: CVPixelBufferPool?, size = (0, 0)
    private(set) var copying = false, problem = ""        // copying: macOS does not lend the captured picture to the graphics chip
    var forceCopy = false       // for tests

    init?() {
        guard let d = MTLCreateSystemDefaultDevice(), let queue = d.makeCommandQueue(),
              let lib = try? d.makeLibrary(source: Self.source, options: nil),
              let l = lib.makeFunction(name: "luma").flatMap({ try? d.makeComputePipelineState(function: $0) }),
              let c = lib.makeFunction(name: "chroma").flatMap({ try? d.makeComputePipelineState(function: $0) }) else { return nil }
        (self.queue, luma, chroma) = (queue, l, c)
        CVMetalTextureCacheCreate(nil, nil, d, nil, &cache)
    }

    /// Returns a corrected copy, or nil when that is not possible.
    func apply(_ a: ViewingAngle, to src: CVPixelBuffer) -> CVPixelBuffer? {
        let w = CVPixelBufferGetWidth(src), h = CVPixelBufferGetHeight(src), format = CVPixelBufferGetPixelFormatType(src)
        guard format == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange else { return nil }
        if pool == nil || size != (w, h) {
            pool = nil; size = (w, h)
            CVPixelBufferPoolCreate(nil, nil, [kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h, kCVPixelBufferPixelFormatTypeKey: format,
                                               kCVPixelBufferIOSurfacePropertiesKey: [:], kCVPixelBufferMetalCompatibilityKey: true] as CFDictionary, &pool)
        }
        var made: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &made) == kCVReturnSuccess, let out = made else { problem = "no memory"; return nil }
        var ys = forceCopy ? nil : texture(src, 0, .shaderRead), cs = forceCopy ? nil : texture(src, 1, .shaderRead), mine: CVPixelBuffer?
        if ys == nil || cs == nil {
            copying = true
            guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &mine) == kCVReturnSuccess, let mine, Self.copy(src, mine) else { problem = "no copy"; return nil }
            ys = texture(mine, 0, .shaderRead); cs = texture(mine, 1, .shaderRead)
        }
        defer { withExtendedLifetime(mine) {} }
        guard let y0 = ys, let c0 = cs, let y1 = texture(out, 0, [.shaderRead, .shaderWrite]), let c1 = texture(out, 1, [.shaderRead, .shaderWrite]) else { problem = "no texture"; return nil }
        guard let buffer = queue.makeCommandBuffer(), let e = buffer.makeComputeCommandEncoder() else { problem = "no command"; return nil }
        let curve = a.curve
        func run(_ f: MTLComputePipelineState, _ textures: [CVMetalTexture], _ w: Int, _ h: Int) {
            e.setComputePipelineState(f)
            for (i, t) in textures.enumerated() { e.setTexture(CVMetalTextureGetTexture(t), index: i) }
            e.setBytes(curve, length: curve.count * MemoryLayout<Float>.stride, index: 0)
            e.dispatchThreads(MTLSize(width: w, height: h, depth: 1), threadsPerThreadgroup: MTLSize(width: 32, height: 8, depth: 1))
        }
        run(luma, [y0, c0, y1], w, h)
        run(chroma, [y0, c0, c1], w / 2, h / 2)
        e.endEncoding(); buffer.commit(); buffer.waitUntilCompleted()
        guard buffer.status == .completed else { problem = "\(buffer.error?.localizedDescription ?? "not finished")"; return nil }
        CVBufferPropagateAttachments(src, out)
        return out
    }

    private static func copy(_ a: CVPixelBuffer, _ b: CVPixelBuffer) -> Bool {
        guard CVPixelBufferLockBaseAddress(a, .readOnly) == 0 else { return false }
        defer { CVPixelBufferUnlockBaseAddress(a, .readOnly) }
        guard CVPixelBufferLockBaseAddress(b, []) == 0 else { return false }
        defer { CVPixelBufferUnlockBaseAddress(b, []) }
        for p in 0..<2 {
            guard let from = CVPixelBufferGetBaseAddressOfPlane(a, p), let to = CVPixelBufferGetBaseAddressOfPlane(b, p) else { return false }
            let sa = CVPixelBufferGetBytesPerRowOfPlane(a, p), sb = CVPixelBufferGetBytesPerRowOfPlane(b, p)
            for y in 0..<CVPixelBufferGetHeightOfPlane(a, p) { memcpy(to + y * sb, from + y * sa, min(sa, sb)) }
        }
        return true
    }

    private func texture(_ pb: CVPixelBuffer, _ plane: Int, _ use: MTLTextureUsage) -> CVMetalTexture? {
        guard let cache else { return nil }
        var t: CVMetalTexture?
        CVMetalTextureCacheCreateTextureFromImage(nil, cache, pb, [kCVMetalTextureUsage: use.rawValue] as CFDictionary,
            plane == 0 ? .r8Unorm : .rg8Unorm, CVPixelBufferGetWidthOfPlane(pb, plane), CVPixelBufferGetHeightOfPlane(pb, plane), plane, &t)
        return t
    }

    private static let source = """
    #include <metal_stdlib>
    using namespace metal;
    constexpr sampler smooth_(coord::normalized, address::clamp_to_edge, filter::linear);
    static float bend(float v, constant float *c) { float x = clamp(v, 0.0, 1.0) * 32; int i = min(31, int(x)); return mix(c[i], c[i + 1], x - i); }
    // Corrected R, G, B of one spot. Video range, BT.709.
    static float3 seen(float y, float2 q, constant float *c) {
        y = (y * 255 - 16) / 219; q = (q * 255 - 128) / 224;
        return float3(bend(y + 1.5748 * q.y, c), bend(y - 0.1873 * q.x - 0.4681 * q.y, c), bend(y + 1.8556 * q.x, c));
    }
    static float bright(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }
    kernel void luma(texture2d<float> a [[texture(0)]], texture2d<float> c [[texture(1)]], texture2d<float, access::write> b [[texture(2)]],
                     constant float *p [[buffer(0)]], uint2 i [[thread_position_in_grid]]) {
        float2 uv = (float2(i) + 0.5) / float2(a.get_width(), a.get_height());
        b.write(float4((bright(seen(a.read(i).r, c.sample(smooth_, uv).rg, p)) * 219 + 16) / 255), i);
    }
    kernel void chroma(texture2d<float> a [[texture(0)]], texture2d<float> c [[texture(1)]], texture2d<float, access::write> b [[texture(2)]],
                       constant float *p [[buffer(0)]], uint2 i [[thread_position_in_grid]]) {
        float2 uv = (float2(i) + 0.5) / float2(b.get_width(), b.get_height());
        float3 r = seen(a.sample(smooth_, uv).r, c.read(i).rg, p);
        float y = bright(r);
        b.write(float4((float2((r.b - y) / 1.8556, (r.r - y) / 1.5748) * 224 + 128) / 255, 0, 1), i);
    }
    """
}
