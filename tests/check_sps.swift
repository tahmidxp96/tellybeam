import Foundation
import VideoToolbox
// swiftc -O -parse-as-library Sources/SPS.swift tests/check_sps.swift -o /tmp/sps && /tmp/sps /tmp     The header that says pictures come in order. Needs ffmpeg.
@main struct Check { static func main() {
    let dir = CommandLine.arguments[1]; var bad = 0
    func ok(_ n: String, _ x: Bool, _ y: Any = "") { print(x ? "ok  " : "BAD ", n, y); if !x { bad += 1 } }
    func sh(_ c: String) -> String { let p = Process(), o = Pipe(); p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = ["-c", "PATH=$PATH:/opt/homebrew/bin:/usr/local/bin; " + c]; p.standardOutput = o; try! p.run(); let d = o.fileHandleForReading.readDataToEndOfFile(); p.waitUntilExit(); return String(decoding: d, as: UTF8.self) }
    func film(_ w: Int, _ h: Int, _ profile: CFString) -> (sets: [[UInt8]], frames: [[UInt8]]) {
        var s: VTCompressionSession?, sets = [[UInt8]](), frames = [[UInt8]]()
        VTCompressionSessionCreate(allocator: nil, width: Int32(w), height: Int32(h), codecType: kCMVideoCodecType_H264, encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil, outputCallback: nil, refcon: nil, compressionSessionOut: &s)
        for (k, v) in [kVTCompressionPropertyKey_RealTime: true, kVTCompressionPropertyKey_AllowFrameReordering: false, kVTCompressionPropertyKey_ProfileLevel: profile, kVTCompressionPropertyKey_AverageBitRate: 4_000_000, kVTCompressionPropertyKey_ExpectedFrameRate: 30,
            kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2, kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2, kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2] as [CFString: Any] { VTSessionSetProperty(s!, key: k, value: v as CFTypeRef) }
        for i in 0..<20 {
            var p: CVPixelBuffer?; CVPixelBufferCreate(nil, w, h, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &p)
            CVPixelBufferLockBaseAddress(p!, []); let a = CVPixelBufferGetBaseAddress(p!)!.assumingMemoryBound(to: UInt8.self), n = CVPixelBufferGetBytesPerRow(p!)
            for y in 0..<h { for x in 0..<n { a[y * n + x] = UInt8(truncatingIfNeeded: (x / 4 + i * 9) ^ y) } }
            CVPixelBufferUnlockBaseAddress(p!, [])
            VTCompressionSessionEncodeFrame(s!, imageBuffer: p!, presentationTimeStamp: CMTime(value: Int64(i), timescale: 30), duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { _, _, b in
                guard let b, let f = b.formatDescription, let d = b.dataBuffer else { return }
                if sets.isEmpty { for n in 0..<2 { var q: UnsafePointer<UInt8>?, c = 0; CMVideoFormatDescriptionGetH264ParameterSetAtIndex(f, parameterSetIndex: n, parameterSetPointerOut: &q, parameterSetSizeOut: &c, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil); sets.append(Array(UnsafeBufferPointer(start: q, count: c))) } }
                var raw = [UInt8](repeating: 0, count: d.dataLength); CMBlockBufferCopyDataBytes(d, atOffset: 0, dataLength: raw.count, destination: &raw)
                var i = 0; while i + 4 < raw.count { let n = raw[i..<i + 4].reduce(0) { $0 << 8 | Int($1) }; frames.append([0, 0, 0, 1] + raw[i + 4..<i + 4 + n]); i += 4 + n } } }
        VTCompressionSessionCompleteFrames(s!, untilPresentationTimeStamp: .invalid)
        return (sets, frames)
    }
    for (name, profile) in [("high", kVTProfileLevel_H264_High_AutoLevel), ("baseline", kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel)] {
        for (w, h) in [(1920, 1080), (1280, 720), (960, 540)] {
            let f = film(w, h, profile), new = SPS.inOrder(f.sets[0]), n = "\(name) \(h)p"
            func save(_ s: [UInt8], _ file: String) { try! Data([0, 0, 0, 1] + s + [0, 0, 0, 1] + f.sets[1] + f.frames.joined()).write(to: URL(fileURLWithPath: "\(dir)/\(file).h264")) }
            save(f.sets[0], "a"); save(new, "b")
            let said = ["a", "b"].map { x in sh("ffmpeg -v trace -i \(dir)/\(x).h264 -c copy -bsf:v trace_headers -f null - 2>&1 | sed -n '/Sequence Parameter Set/,/Picture Parameter Set/p' | sed -n 's/.*\\] *[0-9][0-9]* *\\([a-z_0-9\\[\\]*\\]*\\) .*= \\(.*\\)/\\1=\\2/p' | awk '!s[$0]++'").split(separator: "\n").map(String.init) }
            let gone = said[0].filter { !said[1].contains($0) }, come = said[1].filter { !said[0].contains($0) }
            ok("\(n) says in order", come.contains("max_num_reorder_frames=0"))
            ok("\(n) changes nothing else", said[0].count > 15 && gone.allSatisfy { ["bitstream_restriction_flag=0", "vui_parameters_present_flag=0"].contains($0) || $0.hasPrefix("rbsp_") }, gone)
            let sums = ["a", "b"].map { sh("ffmpeg -v error -i \(dir)/\($0).h264 -f md5 - 2>&1") }
            ok("\(n) gives the same pictures", sums[0] == sums[1] && sums[0].hasPrefix("MD5="))
            ok("\(n) twice is the same", SPS.inOrder(new) == new)
        }
    }
    var odd = 0
    for i in 0..<20000 { let x = (0..<(i % 40)).map { _ in UInt8.random(in: 0...255) }, y = SPS.inOrder(x); if x.first.map({ $0 & 0x1F != 7 }) ?? true, y != x { odd += 1 } }
    ok("nonsense is left alone", odd == 0)
    print(bad == 0 ? "all header checks ok" : "\(bad) BAD"); exit(bad == 0 ? 0 : 1)
} }
