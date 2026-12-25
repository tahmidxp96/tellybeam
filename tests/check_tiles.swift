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
} }
