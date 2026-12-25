import CoreImage
import Foundation
@main struct M { static func main() {
  var bad = 0
  for _ in 0..<3000 {     // every marked square is covered, inside the screen, with few rectangles
    var m = [Bool](repeating: false, count: 510); for _ in 0..<Int.random(in: 1...40) { m[Int.random(in: 0..<510)] = true }
    let r = Tiles.cover(m, cols: 30, rows: 17); var c = [Bool](repeating: false, count: 510)
    for q in r { if q.x < 0 || q.y < 0 || q.x + q.w > 30 || q.y + q.h > 17 { bad += 1; continue }; for y in q.y..<q.y+q.h { for x in q.x..<q.x+q.w { c[y*30+x] = true } } }
    if r.count > 6 || zip(m, c).contains(where: { $0 && !$1 }) { bad += 1 }
  }
  func pb(_ f: (UnsafeMutableRawPointer, Int) -> Void) -> CVPixelBuffer { var p: CVPixelBuffer?; CVPixelBufferCreate(nil, 1920, 1080, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &p); CVPixelBufferLockBaseAddress(p!, []); for i in 0..<2 { memset(CVPixelBufferGetBaseAddressOfPlane(p!, i)!, 90, CVPixelBufferGetBytesPerRowOfPlane(p!, i) * CVPixelBufferGetHeightOfPlane(p!, i)) }; f(CVPixelBufferGetBaseAddressOfPlane(p!, 0)!, CVPixelBufferGetBytesPerRowOfPlane(p!, 0)); CVPixelBufferUnlockBaseAddress(p!, []); return p! }
  let a = pb { _, _ in }
  for (x, y) in [(0, 0), (1919, 1079), (64, 64), (63, 1023), (700, 1024)] {
    let b = pb { $0.storeBytes(of: 200, toByteOffset: y * $1 + x, as: UInt8.self) }; var m = [Bool](repeating: false, count: 510)
    if !Tiles.diff(a, b, cols: 30, rows: 17, into: &m) || m.indices.filter({ m[$0] }) != [min(y / 64, 16) * 30 + x / 64] { bad += 1 }
  }
  let c = pb { _, _ in }; var m = [Bool](repeating: false, count: 510); let t = Date(); for _ in 0..<100 { _ = Tiles.diff(a, c, cols: 30, rows: 17, into: &m) }
  print("tile checks bad:", bad, "compare ms:", Date().timeIntervalSince(t) * 10, "same marked:", m.contains(true))
  var small: CVPixelBuffer?; CVPixelBufferCreate(nil, 1280, 720, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange, nil, &small)
  var e = [Float](repeating: 1, count: 510); Tiles.edges(small!, cols: 30, rows: 17, only: [Bool](repeating: true, count: 510), into: &e)     // must not crash
  print("smaller picture ok:", e[29] == 0 && e[509] == 0)
  var d = Data([0x81, 0x82, 1, 2, 3, 4, 97 ^ 1, 49 ^ 2, 0x81, 0x82, 1]); let got = WebSocket.take(&d)
  print("socket:", got?.count ?? -1, String(decoding: got?[0].body ?? Data(), as: UTF8.self), d.count, WebSocket.accept("dGhlIHNhbXBsZSBub25jZQ==") == "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=")
  // Scrolling and dragging: the same detail is found again, copying it in order gives the new picture exactly, and noise finds nothing.
  var seed: UInt64 = 7; func rnd() -> UInt8 { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return UInt8(truncatingIfNeeded: seed >> 33) }
  let W = 1920, H = 1080; var doc = [UInt8](repeating: 235, count: W * 3000); for y in 0..<3000 where y % 24 < 14 { for x in 0..<W where (x / 7 + y / 24 * 13) % 9 != 0 { doc[y * W + x] = rnd() & 3 == 0 ? 30 : 235 } }
  func shot(_ sx: Int, _ sy: Int, _ box: (Int, Int, Int, Int)) -> CVPixelBuffer { pb { y, s in for r in box.1..<box.1 + box.3 { for x in box.0..<box.0 + box.2 { y.storeBytes(of: doc[(r + sy) * W + (x + sx) % W], toByteOffset: r * s + x, as: UInt8.self) } } } }
  func luma(_ p: CVPixelBuffer) -> [UInt8] { CVPixelBufferLockBaseAddress(p, .readOnly); defer { CVPixelBufferUnlockBaseAddress(p, .readOnly) }; let b = CVPixelBufferGetBaseAddressOfPlane(p, 0)!, s = CVPixelBufferGetBytesPerRowOfPlane(p, 0); return (0..<H).flatMap { [UInt8](UnsafeRawBufferPointer(start: b + $0 * s, count: W)) } }
  var fails = 0, least = 1.0, slowest = 0.0
  for (n, (dx, dy, box)) in [(0, -120, (0, 0, W, H)), (0, 37, (0, 0, W, H)), (0, -3, (400, 100, 1100, 900)), (0, 500, (0, 0, W, H)), (55, -31, (0, 0, W, H)), (-90, 0, (0, 0, W, H))].enumerated() {
    let a = shot(200, 1000, box), b = shot(200 - dx, 1000 - dy, box); var m = [Bool](repeating: false, count: 510); _ = Tiles.diff(a, b, cols: 30, rows: 17, into: &m)
    let t = Date(), v = Tiles.shift(a, b, cols: 30, rows: 17, only: m); slowest = max(slowest, Date().timeIntervalSince(t) * 1000)
    guard let v, v == (dx, dy) else { fails += 1; print("  move", n, "found", v as Any, "wanted", dx, dy); continue }
    let k = Tiles.moved(a, b, v.dx, v.dy, cols: 30, rows: 17, only: m), rects = Tiles.exact(k, cols: 30, rows: 17, most: 6, dx: v.dx, dy: v.dy); var tv = luma(a); let want = luma(b); var got = 0
    for q in rects { let w = min(q.w * 64, W - q.x * 64), h = min(q.h * 64, H - q.y * 64); var part: [UInt8] = []; for r in 0..<h { let f = (q.y * 64 + r - dy) * W + q.x * 64 - dx; part += tv[f..<f + w] }
      for r in 0..<h { let f = (q.y * 64 + r) * W + q.x * 64; tv.replaceSubrange(f..<f + w, with: part[r * w..<(r + 1) * w]) }; got += q.area }
    for q in rects { for r in q.y * 64..<min(H, (q.y + q.h) * 64) { let f = r * W + q.x * 64, e = min(W, (q.x + q.w) * 64) + r * W; if tv[f..<e] != want[f..<e] { fails += 1; print("  move", n, "wrong picture"); break } } }
    least = min(least, Double(got) / Double(m.filter { $0 }.count))
  }
  let noise = pb { y, s in for r in 0..<H { for x in 0..<W { y.storeBytes(of: rnd(), toByteOffset: r * s + x, as: UInt8.self) } } }, noise2 = pb { y, s in for r in 0..<H { for x in 0..<W { y.storeBytes(of: rnd(), toByteOffset: r * s + x, as: UInt8.self) } } }
  if Tiles.shift(noise, noise2, cols: 30, rows: 17, only: [Bool](repeating: true, count: 510)) != nil { fails += 1; print("  noise moved?") }
  print("moves bad:", fails, "least share moved:", least, "slowest ms:", slowest)
} }
