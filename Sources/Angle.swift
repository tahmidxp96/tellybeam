import CoreVideo
import Metal

/// The correction for a TV seen from the side (experimental). Where the person sits says which edge of the screen is seen at the steeper
/// angle; how strong the correction has to be is found by comparing two pictures on the TV, never guessed.
struct ViewingAngle: Codable, Equatable {
    static let range = -0.35...1.0
    var on = false, tuned = false       // tuned: the comparison was done
    var level = 0.0                     // above 0 darkens the middle tones, which wash out from the side; below 0 lightens them
    var side = 0, height = 0            // -1 left or low, 0 center or level, 1 right or high
    var active: Bool { on && abs(level) > 0.01 }

    /// How much stronger the correction gets towards the right and the bottom edge. The edge farther from the seat needs more.
    var tilt: (x: Double, y: Double) { (Double(-side) * 0.3, Double(height) * 0.2) }

    /// The level at a spot, with u and v from 0 to 1 starting at the top left. The TV page does the same sum.
    func level(_ u: Double, _ v: Double) -> Double { level * max(0, 1 + tilt.x * (2 * u - 1) + tilt.y * (2 * v - 1)) }

    /// For the notice on the TV.
    var text: String { active ? "Adjusted for your seat" : "Off" }

    static var saved: ViewingAngle {
        get { UserDefaults.standard.data(forKey: "seat").flatMap { try? JSONDecoder().decode(Self.self, from: $0) } ?? .init() }
        set { UserDefaults.standard.set(try? JSONEncoder().encode(newValue), forKey: "seat") }
    }
}

extension ViewingAngle {
    private enum Old: String, CodingKey { case on, seat, amount }
    /// Up to 2.13 five grays were matched instead. Keeps about the same strength.
    init(from d: Decoder) throws {
        self.init()
        let c = try d.container(keyedBy: CodingKeys.self), old = try d.container(keyedBy: Old.self)
        on = try c.decodeIfPresent(Bool.self, forKey: .on) ?? false
        if let seat = try old.decodeIfPresent([Double].self, forKey: .seat), seat.count == 5, seat.allSatisfy({ $0 > 0 && $0 < 255 }) {
            let g = zip(seat, [72.0, 99, 136, 186, 224]).map { log2(log($0 / 255) / log($1 / 255)) }.reduce(0, +) / 5
            level = g * (try old.decodeIfPresent(Double.self, forKey: .amount) ?? 1); tuned = true
        } else {
            level = try c.decodeIfPresent(Double.self, forKey: .level) ?? 0
            tuned = try c.decodeIfPresent(Bool.self, forKey: .tuned) ?? false
            side = max(-1, min(1, try c.decodeIfPresent(Int.self, forKey: .side) ?? 0))
            height = max(-1, min(1, try c.decodeIfPresent(Int.self, forKey: .height) ?? 0))
        }
        level = max(Self.range.lowerBound, min(Self.range.upperBound, level))
    }
}

/// Finds the level with a few choices between two pictures. Each choice drops the third of the range next to the worse one. The last
/// comparison is always the original against the result, so a TV that needs nothing keeps its picture.
struct AngleMatch: Equatable {
    private(set) var lo = ViewingAngle.range.lowerBound, hi = ViewingAngle.range.upperBound, turn = 1, last = false
    var found: Double { ((lo + hi) / 2 * 20).rounded() / 20 }
    /// The levels of picture 1 and 2. The stronger one changes sides, as one side of the TV may always look better.
    var pictures: [Double] {
        if last { return [0, found] }
        let third = (hi - lo) / 3, two = [lo + third, hi - third]
        return turn % 2 == 0 ? two.reversed() : two
    }
    /// 1 or 2, or 0 when both look the same. Returns the level to use once it is settled.
    mutating func pick(_ n: Int) -> Double? {
        if last { return n == 2 ? found : 0 }
        let third = (hi - lo) / 3, low = lo + third, high = hi - third
        if n == 0 { lo = low; hi = high } else if pictures[n - 1] < (lo + hi) / 2 { hi = high } else { lo = low }
        turn += 1
        guard hi - lo < 0.2 else { return nil }
        if abs(found) < 0.06 { return 0 }
        last = true
        return nil
    }
}

/// Bends every red, green and blue alike, as the panel bends each of them on its own. That brings washed-out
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
        let p = [Float(a.level), Float(a.tilt.x), Float(a.tilt.y)]
        func run(_ f: MTLComputePipelineState, _ textures: [CVMetalTexture], _ w: Int, _ h: Int) {
            e.setComputePipelineState(f)
            for (i, t) in textures.enumerated() { e.setTexture(CVMetalTextureGetTexture(t), index: i) }
            e.setBytes(p, length: p.count * MemoryLayout<Float>.stride, index: 0)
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
    // How strongly to bend at this spot: more towards the edge farther from the seat.
    static float power(float2 uv, constant float *p) { return exp2(p[0] * max(0.0, 1 + p[1] * (2 * uv.x - 1) + p[2] * (2 * uv.y - 1))); }
    // Corrected R, G, B of one spot. Video range, BT.709.
    static float3 seen(float y, float2 q, float g) {
        y = (y * 255 - 16) / 219; q = (q * 255 - 128) / 224;
        return pow(clamp(float3(y + 1.5748 * q.y, y - 0.1873 * q.x - 0.4681 * q.y, y + 1.8556 * q.x), 0.0, 1.0), g);
    }
    static float bright(float3 c) { return dot(c, float3(0.2126, 0.7152, 0.0722)); }
    kernel void luma(texture2d<float> a [[texture(0)]], texture2d<float> c [[texture(1)]], texture2d<float, access::write> b [[texture(2)]],
                     constant float *p [[buffer(0)]], uint2 i [[thread_position_in_grid]]) {
        float2 uv = (float2(i) + 0.5) / float2(a.get_width(), a.get_height());
        b.write(float4((bright(seen(a.read(i).r, c.sample(smooth_, uv).rg, power(uv, p))) * 219 + 16) / 255), i);
    }
    kernel void chroma(texture2d<float> a [[texture(0)]], texture2d<float> c [[texture(1)]], texture2d<float, access::write> b [[texture(2)]],
                       constant float *p [[buffer(0)]], uint2 i [[thread_position_in_grid]]) {
        float2 uv = (float2(i) + 0.5) / float2(b.get_width(), b.get_height());
        float3 r = seen(a.sample(smooth_, uv).r, c.read(i).rg, power(uv, p));
        float y = bright(r);
        b.write(float4((float2((r.b - y) / 1.8556, (r.r - y) / 1.5748) * 224 + 128) / 255, 0, 1), i);
    }
    """
}
