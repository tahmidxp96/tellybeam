import AVFoundation
import ScreenCaptureKit
import VideoToolbox

struct StreamSettings {
    var width = 1920, height = 1080, fps = 30
    var captureFPS = 30         // quick mode reacts to every capture, not to the frame clock
    var bitrate = 10_000_000
    var baseline = false        // Miracast needs Constrained Baseline
    var audio = true
    var padToBitrate = true     // constant bitrate for DLNA
    var delay = 0.5             // seconds between capture and presentation timestamps
    var keyframeSeconds = 1.0
    var displayID: CGDirectDisplayID = CGMainDisplayID()
    var testPattern = false, busy = false, still = false, pointer = false, breakEncoder = false, mouseDemo = false, cursorBoth = false, words = false, scroll = false     // still: the pattern changes only twice a second
    var angle = ViewingAngle()
    var extended = false        // displayID is our own extra screen
    var pageCode = true         // web page: ask for the 4-digit code
    var ownTrust = false        // tests: keep allowed devices in memory only
    var port: UInt16 = 0        // web page: 0 picks the usual ones
}

struct CastError: LocalizedError {
    let errorDescription: String?
    init(_ s: String) { errorDescription = s }
}

/// Screen (or test pattern) -> H.264/AAC -> MPEG-TS chunks.
final class Pipeline: NSObject, SCStreamOutput, SCStreamDelegate {
    struct VideoFrame { let avcc: [UInt8], key: Bool, time: Double, sps: [UInt8], pps: [UInt8] }
    var onChunk: ((TSChunk) -> Void)?
    // Raw outputs, used by the browser viewer instead of the transport stream.
    var onVideo: ((Int, VideoFrame) -> Void)?       // with the number of its stream
    var onAudio: (([UInt8], Double) -> Void)?
    var onCapture: ((CVPixelBuffer) -> Void)?           // the moment the screen changes
    var onPicture: ((CVPixelBuffer, Bool) -> Void)?     // with whether it changed
    var onPCM: ((Data, Double) -> Void)?    // 48 kHz stereo, 16-bit little-endian, and when it ends on the video's clock
    var onFailure: ((String) -> Void)?

    private var s: StreamSettings       // size and rate change only on q
    private let capture: (width: Int, height: Int)      // stays the same; the encoder scales down
    private let q = DispatchQueue(label: "cast.pipeline", qos: .userInteractive)
    private let audioQ = DispatchQueue(label: "cast.audio", qos: .userInteractive)
    private let muxer: TSMuxer
    private var stream: SCStream?, config: SCStreamConfiguration?
    private var cursorOn = true, content: CGRect?       // where the screen lies in the picture
    /// One H.264 stream. The web page has one for each TV, everything else has only number 0.
    private final class Encoder {
        var s: StreamSettings, vt: VTCompressionSession?
        var on = true, wantKey = true, step = 1, frameIndex: Int64 = 0
        var encodedAt = 0.0, sentAt = 0.0, error: OSStatus = 0     // to notice an encoder that has died
        init(_ s: StreamSettings) { self.s = s }
        deinit { if let vt { VTCompressionSessionInvalidate(vt) } }
    }
    private var encoders: [Int: Encoder] = [:]      // on q
    private var latest: CVPixelBuffer?, shown: CVPixelBuffer?
    private var timer: DispatchSourceTimer?
    private var toneTimer: DispatchSourceTimer?
    private var ticks = 0, fresh = 0
    private var stopped = false
    private let t0 = CACurrentMediaTime() - 1   // 1 s of headroom keeps timestamps positive

    // audio state (audioQ only)
    private var converter: AVAudioConverter?
    private var inFrames: Int64 = 0, outPackets: Int64 = 0
    private var anchor: Double?

    init(_ settings: StreamSettings) {
        s = settings
        capture = (settings.width, settings.height)
        muxer = TSMuxer(hasAudio: settings.audio)
    }

    /// Every new picture comes through here, and is corrected for the viewing angle if that is on.
    private var raw: CVPixelBuffer?, filter: AngleFilter?, redraw = false, angleHow = ""
    private func arrived(_ pb: CVPixelBuffer) {
        raw = pb
        var out = pb
        if s.angle.active {
            if filter == nil { filter = AngleFilter(); if filter == nil { logLine("Viewing angle: the graphics chip is not available."); s.angle.on = false } }
            let done = filter?.apply(s.angle, to: pb)
            out = done ?? pb
            let how = done == nil ? "FAILED: \(filter?.problem ?? "no filter")" : filter?.copying == true ? "works, on a copy of the picture" : "works"
            if how != angleHow { angleHow = how; logLine("Viewing angle on this Mac \(how), format \(CVPixelBufferGetPixelFormatType(pb)), \(CVPixelBufferGetWidth(pb)) x \(CVPixelBufferGetHeight(pb))") }
        }
        latest = out; fresh += 1; onCapture?(out)
    }

    /// Shows a new setting at once, also while the screen is still.
    func setAngle(_ a: ViewingAngle) {
        q.async {
            self.s.angle = a
            guard !self.redraw else { return }
            self.redraw = true      // at most about 15 times a second while a slider moves
            self.q.asyncAfter(deadline: .now() + 0.06) { self.redraw = false; if !self.stopped, let pb = self.raw { self.arrived(pb) } }
        }
    }

    /// The film time of a moment, as used for the labels of video and sound.
    func film(_ uptime: Double) -> Double { uptime - t0 }

    func requestKeyframe(_ id: Int) { q.async { self.encoders[id]?.wantKey = true } }

    /// Pauses only the H.264 work, for when nobody is watching the video.
    func setVideo(_ id: Int, _ on: Bool) { q.async { guard let e = self.encoders[id] else { return }; e.on = on; if on { e.wantKey = true; e.encodedAt = CACurrentMediaTime() } } }

    /// Ends one stream.
    func dropVideo(_ id: Int) { q.async { self.encoders[id] = nil } }

    /// How many pictures really changed since the last call; macOS sends none while the screen is still.
    func takeChanges() -> Int { q.sync { defer { fresh = 0 }; return fresh } }

    /// Changes picture size and rate of one stream while running, or starts that stream, switched off at first. A new size starts a new encoder.
    func setQuality(_ id: Int, _ n: Quality) {
        q.async {
            guard !self.stopped else { return }
            let known = self.encoders[id], e = known ?? Encoder(self.s), before = e.s, old = e.vt
            e.step = max(1, self.s.fps / n.fps)
            (e.s.width, e.s.height, e.s.bitrate, e.s.keyframeSeconds) = (n.width, n.height, n.bitrate, n.keySeconds)
            if known == nil { e.on = false; self.encoders[id] = e }
            if let old, n.width == before.width, n.height == before.height { self.tune(old, e.s) } else {
                if let old { VTCompressionSessionCompleteFrames(old, untilPresentationTimeStamp: .invalid) }
                do { try self.makeEncoder(e); if let old { VTCompressionSessionInvalidate(old) } } catch { e.s = before; logLine("Video stream \(id): \(error.localizedDescription)") }
            }
            e.wantKey = true
        }
    }

    private func tune(_ session: VTCompressionSession, _ s: StreamSettings) {
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_AverageBitRate, value: (s.bitrate * 8 / 10) as CFNumber)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_DataRateLimits, value: [s.bitrate / 8, 1] as CFArray)
        VTSessionSetProperty(session, key: kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration, value: s.keyframeSeconds as CFNumber)
    }

    func start() async throws {
        if onVideo == nil { let e = Encoder(s); try makeEncoder(e); q.sync { encoders[0] = e } }      // the web page asks for its streams itself
        if s.testPattern { startTestPattern() } else { try await startCapture() }
        q.async {
            guard !self.stopped else { return }
            let t = DispatchSource.makeTimerSource(flags: .strict, queue: self.q)
            t.schedule(deadline: .now(), repeating: 1.0 / Double(self.s.fps), leeway: .milliseconds(1))
            t.setEventHandler { self.tick() }   // released when stop() cancels the timer
            t.resume()
            self.timer = t
        }
    }

    func stop() async {
        q.sync {
            stopped = true
            timer?.cancel(); timer = nil
            toneTimer?.cancel(); toneTimer = nil
        }
        if let st = q.sync(execute: { () -> SCStream? in defer { stream = nil }; return stream }) { try? await st.stopCapture() }
        q.sync { encoders = [:] }
    }

    // MARK: capture

    /// Puts the mouse pointer into the picture, or leaves it out. Says whether that worked.
    func setCursor(_ on: Bool, done: @escaping (Bool) -> Void) {
        q.async {
            let before = self.cursorOn
            self.cursorOn = on
            guard let st = self.stream, let c = self.config else { return done(self.s.testPattern) }
            c.showsCursor = on
            st.updateConfiguration(c) { e in
                if let e { logLine("Pointer: macOS refused the change, \(e.localizedDescription)"); self.q.async { self.cursorOn = before; c.showsCursor = before } }
                done(e == nil)
            }
        }
    }

    /// The captured screen and its place in the picture.
    func view() -> PointerFeed.View {
        let screen = s.testPattern ? CGRect(x: 0, y: 0, width: 1920, height: 1080) : CGDisplayBounds(s.displayID)
        return .init(screen: screen, picture: q.sync { content } ?? PointerFeed.View.fit(screen, width: CGFloat(capture.width), height: CGFloat(capture.height)))
    }

    private func startCapture(again: Bool = false) async throws {
        let filter: SCContentFilter
        if CGPreflightScreenCaptureAccess(),
           let content = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true),
           let display = content.displays.first(where: { $0.displayID == s.displayID }) ?? (s.extended || again ? nil : content.displays.first) {
            filter = SCContentFilter(display: display, excludingWindows: [])
        } else {
            // The extra screen cannot be seen on the Mac, so it cannot be clicked in the macOS prompt.
            guard !again else { throw CastError("The screen is not available.") }
            guard !s.extended else { throw CastError("macOS did not let Beltoile read the second screen. Stop, reopen the app and try again.") }
            filter = try await ScreenPicker.choose()
        }
        let c = SCStreamConfiguration()
        c.width = capture.width; c.height = capture.height
        c.scalesToFit = true
        c.preservesAspectRatio = true
        c.backgroundColor = .black
        c.pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        c.colorMatrix = CGDisplayStream.yCbCrMatrix_ITU_R_709_2
        c.minimumFrameInterval = CMTime(value: 1, timescale: CMTimeScale(s.captureFPS))
        c.queueDepth = 8
        c.showsCursor = q.sync { cursorOn }
        c.capturesAudio = s.audio
        c.sampleRate = 48000
        c.channelCount = 2
        c.excludesCurrentProcessAudio = true
        let st = SCStream(filter: filter, configuration: c, delegate: self)
        try st.addStreamOutput(self, type: .screen, sampleHandlerQueue: q)
        if s.audio { try st.addStreamOutput(self, type: .audio, sampleHandlerQueue: audioQ) }
        do { try await st.startCapture() } catch {
            throw CastError("macOS would not start the screen capture: \(error.localizedDescription)")
        }
        // stop() may have run while macOS was starting the capture.
        let late = q.sync { () -> Bool in if !stopped { stream = st; config = c }; return stopped }
        if late { try? await st.stopCapture() }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        let why = "Screen capture stopped: \(error.localizedDescription)"
        let byUser = (error as? SCStreamError)?.code == .userStopped
        guard !byUser, CGPreflightScreenCaptureAccess() else { onFailure?(why); return }
        // macOS ends the capture when screens are added, removed or rearranged. Carry on with the same screen, never another one.
        logLine("\(why) Trying to resume.")
        Task {
            for _ in 0..<10 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if self.q.sync(execute: { self.stopped }) { return }
                if (try? await self.startCapture(again: true)) != nil { logLine("Screen capture resumed."); return }
            }
            self.onFailure?(why)
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sb: CMSampleBuffer, of type: SCStreamOutputType) {
        guard sb.isValid else { return }
        if type == .screen {
            if let a = (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first,
               let d = a[.contentRect] as? NSDictionary, let r = CGRect(dictionaryRepresentation: d), r.width > 1 {
                content = PointerFeed.View.area(r, a[.scaleFactor] as? CGFloat ?? 1, width: CGFloat(capture.width), height: CGFloat(capture.height))
            }
            if let pb = sb.imageBuffer { arrived(pb) }   // idle frames carry no image; keep the last one
        } else if type == .audio, let d = sb.formatDescription {
            let f = AVAudioFormat(cmAudioFormatDescription: d)
            try? sb.withAudioBufferList { list, _ in
                if let b = AVAudioPCMBuffer(pcmFormat: f, bufferListNoCopy: list.unsafePointer) {
                    encodeAudio(b, at: sb.presentationTimeStamp.seconds)
                }
            }
        }
    }

    // MARK: video

    private func makeEncoder(_ e: Encoder) throws {
        let s = e.s
        var session: VTCompressionSession?
        VTCompressionSessionCreate(allocator: nil, width: Int32(s.width), height: Int32(s.height),
                                   codecType: kCMVideoCodecType_H264, encoderSpecification: nil,
                                   imageBufferAttributes: nil, compressedDataAllocator: nil,
                                   outputCallback: nil, refcon: nil, compressionSessionOut: &session)
        guard let session else { throw CastError("Could not start the H.264 encoder.") }
        let props: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: s.baseline ? kVTProfileLevel_H264_ConstrainedBaseline_AutoLevel
                                                               : kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_AverageBitRate: s.bitrate * 8 / 10,
            kVTCompressionPropertyKey_DataRateLimits: [s.bitrate / 8, 1] as [Int],
            kVTCompressionPropertyKey_ExpectedFrameRate: s.fps,
            kVTCompressionPropertyKey_MaxKeyFrameIntervalDuration: s.keyframeSeconds,
            kVTCompressionPropertyKey_ColorPrimaries: kCVImageBufferColorPrimaries_ITU_R_709_2,
            kVTCompressionPropertyKey_TransferFunction: kCVImageBufferTransferFunction_ITU_R_709_2,
            kVTCompressionPropertyKey_YCbCrMatrix: kCVImageBufferYCbCrMatrix_ITU_R_709_2,
        ]
        for (k, v) in props { VTSessionSetProperty(session, key: k, value: v as CFTypeRef) }
        VTCompressionSessionPrepareToEncodeFrames(session)
        e.vt = session
    }

    /// Fixed frame clock: re-sends the last picture when nothing on screen changes.
    private func tick() {
        guard !stopped, let pb = latest else { return }
        onPicture?(pb, shown !== pb)
        shown = pb
        ticks += 1
        for (id, e) in encoders where e.on && ticks % e.step == 0 { encode(pb, id, e) }
    }

    private func encode(_ pb: CVPixelBuffer, _ id: Int, _ e: Encoder) {
        guard let vt = e.vt else { return }
        let clock = CACurrentMediaTime()
        if self.s.breakEncoder, ticks > 240 { self.s.breakEncoder = false; VTCompressionSessionInvalidate(vt) }     // test
        if e.encodedAt == 0 || clock - e.sentAt > 1 { e.encodedAt = clock }      // just started, or the Mac slept
        e.sentAt = clock
        if clock - e.encodedAt > 1.5 {
            logLine("The video encoder stopped (\(e.error)). Starting a new one.")
            e.encodedAt = clock; e.error = 0; e.wantKey = true
            do { try makeEncoder(e); VTCompressionSessionInvalidate(vt) } catch { logLine("\(error)") }
            return
        }
        let now = CACurrentMediaTime() - t0
        // Pictures reach us about 0.03 s after they were on screen; the label must match the sound's.
        let ideal = Int64((now - (onVideo == nil ? 0.1 : 0.03)) * Double(s.fps))
        e.frameIndex = onVideo == nil ? max(e.frameIndex + 1, ideal) : ideal - e.frameIndex - Int64(e.step) > 2 ? ideal : e.frameIndex + Int64(e.step)
        let pts = CMTime(value: e.frameIndex, timescale: CMTimeScale(s.fps))
        let opts = e.wantKey ? [kVTEncodeFrameOptionKey_ForceKeyFrame: true] as CFDictionary : nil
        e.wantKey = false
        let status = VTCompressionSessionEncodeFrame(vt, imageBuffer: pb, presentationTimeStamp: pts, duration: .invalid,
                                        frameProperties: opts, infoFlagsOut: nil) { [weak self, weak e] status, _, sb in
            guard let self, let e else { return }
            guard status == noErr, let sb else { self.q.async { if status != noErr { e.error = status } }; return }
            self.q.async { e.encodedAt = CACurrentMediaTime(); self.muxVideo(sb, id) }
        }
        if status != noErr { e.error = status }
    }

    private func muxVideo(_ sb: CMSampleBuffer, _ id: Int) {
        guard !stopped, let block = sb.dataBuffer, let fmt = sb.formatDescription else { return }
        let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]]
        let key = !(att?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false)
        var raw = [UInt8](repeating: 0, count: block.dataLength)
        guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: raw.count, destination: &raw) == noErr else { return }

        if let onVideo {
            var sets: [[UInt8]] = [[], []]
            for i in 0..<2 {
                var p: UnsafePointer<UInt8>?, n = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &p,
                    parameterSetSizeOut: &n, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                if let p { sets[i] = Array(UnsafeBufferPointer(start: p, count: n)); if i == 0 { sets[0] = SPS.inOrder(sets[0]) } }
            }
            guard sets[0].count > 3, !sets[1].isEmpty else { return }
            return onVideo(id, VideoFrame(avcc: raw, key: key, time: sb.presentationTimeStamp.seconds, sps: sets[0], pps: sets[1]))
        }

        var au: [UInt8] = [0, 0, 0, 1, 0x09, 0xF0]
        au.reserveCapacity(raw.count + 128)
        if key {
            for i in 0..<2 {
                var p: UnsafePointer<UInt8>?, n = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i, parameterSetPointerOut: &p,
                    parameterSetSizeOut: &n, parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                if let p { let set = Array(UnsafeBufferPointer(start: p, count: n)); au += [0, 0, 0, 1]; au += i == 0 ? SPS.inOrder(set) : set }
            }
        }
        var i = 0
        while i + 4 <= raw.count {
            let n = Int(raw[i]) << 24 | Int(raw[i+1]) << 16 | Int(raw[i+2]) << 8 | Int(raw[i+3])
            guard n > 0, i + 4 + n <= raw.count else { break }
            au += [0, 0, 0, 1]
            au += raw[i + 4..<i + 4 + n]
            i += 4 + n
        }
        let pts = Int64((sb.presentationTimeStamp.seconds + s.delay) * 90000)
        let pcr = Int64((CACurrentMediaTime() - t0) * 90000)
        let ts = muxer.video(au, pts: pts, pcr: pcr, key: key, padTo: s.padToBitrate ? s.bitrate / 8 / s.fps : 0)
        onChunk?(TSChunk(data: Data(ts), isKey: key, rtpTime: UInt32(truncatingIfNeeded: pcr)))
    }

    // MARK: audio

    private func encodeAudio(_ pcm: AVAudioPCMBuffer, at time: Double) {
        if converter == nil || converter!.inputFormat != pcm.format {
            var d = AudioStreamBasicDescription(mSampleRate: 48000, mFormatID: kAudioFormatMPEG4AAC, mFormatFlags: 0,
                                                mBytesPerPacket: 0, mFramesPerPacket: 1024, mBytesPerFrame: 0,
                                                mChannelsPerFrame: 2, mBitsPerChannel: 0, mReserved: 0)
            converter = AVAudioFormat(streamDescription: &d).flatMap { AVAudioConverter(from: pcm.format, to: $0) }
            converter?.bitRate = 192_000
            inFrames = 0; outPackets = 0; anchor = nil
        }
        guard let converter else { return }
        let measured = time - Double(inFrames) / 48000
        if anchor == nil || abs(anchor! - measured) > 0.05 { anchor = measured }
        inFrames += Int64(pcm.frameLength)
        if let onPCM, let ch = pcm.floatChannelData {
            let two = pcm.format.channelCount > 1, step = pcm.stride
            let left = ch[0], right = two ? (pcm.format.isInterleaved ? ch[0] + 1 : ch[1]) : ch[0]
            var out = [Int16](repeating: 0, count: Int(pcm.frameLength) * 2)
            for i in 0..<Int(pcm.frameLength) {
                out[2 * i] = Int16(max(-1, min(1, left[i * step])) * 32767)
                out[2 * i + 1] = Int16(max(-1, min(1, right[i * step])) * 32767)
            }
            onPCM(out.withUnsafeBytes { Data($0) }, anchor! + Double(inFrames) / 48000 - t0)
        }

        var fed = false
        while true {
            let out = AVAudioCompressedBuffer(format: converter.outputFormat, packetCapacity: 8,
                                              maximumPacketSize: converter.maximumOutputPacketSize)
            let status = converter.convert(to: out, error: nil) { _, st in
                if fed { st.pointee = .noDataNow; return nil }
                fed = true
                st.pointee = .haveData
                return pcm
            }
            for i in 0..<Int(out.packetCount) {
                let d = out.packetDescriptions![i]
                let n = Int(d.mDataByteSize), full = n + 7
                var adts: [UInt8] = [0xFF, 0xF1, 0x4C, 0x80 | UInt8(full >> 11), UInt8(full >> 3 & 0xFF),
                                     UInt8(full & 7) << 5 | 0x1F, 0xFC]
                adts += UnsafeRawBufferPointer(start: out.data + Int(d.mStartOffset), count: n)
                // 2112 frames is the AAC encoder's priming delay.
                let t = anchor! + Double(outPackets * 1024 - 2112) / 48000 - t0
                outPackets += 1
                q.async { self.muxAudio(adts, t) }
            }
            if status != .haveData || out.packetCount == 0 { break }
        }
    }

    private func muxAudio(_ adts: [UInt8], _ t: Double) {
        guard !stopped else { return }
        if let onAudio { return onAudio(Array(adts[7...]), t) }
        let ts = muxer.audio(adts, pts: Int64((t + s.delay) * 90000))
        onChunk?(TSChunk(data: Data(ts), isKey: false,
                         rtpTime: UInt32(truncatingIfNeeded: Int64((CACurrentMediaTime() - t0) * 90000))))
    }

    // MARK: test pattern (used by the automated checks; needs no permissions)

    /// A long page of text that scrolls for 4 s and rests for 3 s, under a bar that stays.
    private var long: [UInt8] = []
    private func drawScroll(_ y: UnsafeMutableRawPointer, _ stride: Int, _ n: Int) {
        let w = 1920, h = 2700
        if long.isEmpty {
            long = [UInt8](repeating: 235, count: w * h)
            long.withUnsafeMutableBytes { m in
                let c = CGContext(data: m.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
                for i in 0..<117 {
                    let t = NSAttributedString(string: "Line \(i): the quick brown fox jumps over the lazy dog, \(i * 7919) and once more, then \(i * i * 31) times again before it sleeps under tree \(i * 977 % 1000)", attributes: [.font: CTFontCreateWithName("Helvetica" as CFString, 18, nil)])
                    c.textPosition = CGPoint(x: 60, y: h - 30 - i * 23); CTLineDraw(CTLineCreateWithAttributedString(t), c)
                }
            }
        }
        let n = min(n, 1000), k = n % 350, turn = n / 350,       // stays put after 20 s
            moved = min(k, 200) * 8, at = turn % 2 == 0 ? moved : 1600 - moved
        long.withUnsafeBytes { p in for r in 0..<1080 { memcpy(y + r * stride, p.baseAddress! + (r < 70 ? r : at + r) * w, w) } }
        for r in 0..<70 { memset(y + r * stride, 60, 300) }
    }

    /// A page of text on the left that is replaced every second, and a moving film on the right.
    private var pages: [[UInt8]] = []
    private func drawWords(_ y: UnsafeMutableRawPointer, _ stride: Int, _ n: Int) {
        let w = 1152, h = 1080
        if pages.isEmpty {
            for k in 0..<4 {
                var b = [UInt8](repeating: 235, count: w * h)
                b.withUnsafeMutableBytes { m in
                    let c = CGContext(data: m.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w, space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0)!
                    for i in 0..<46 {
                        let t = NSAttributedString(string: "Page \(k) line \(i): the quick brown fox jumps over the lazy dog, \(i * 7919 + k) and once more", attributes: [.font: CTFontCreateWithName("Helvetica" as CFString, 17, nil)])
                        c.textPosition = CGPoint(x: 30, y: 1050 - i * 23); CTLineDraw(CTLineCreateWithAttributedString(t), c)
                    }
                }
                pages.append(b)
            }
        }
        pages[n / 50 % 4].withUnsafeBytes { p in for r in 0..<h { memcpy(y + r * stride, p.baseAddress! + r * w, w) } }
        for r in 0..<h { for x in 0..<96 { memset(y + r * stride + w + x * 8, Int32(90 + 60 * sin(Double(x * 8 + n * 9) / 60) * cos(Double(r + n * 5) / 70)), 8) } }
    }

    private func startTestPattern() {
        var n = 0; let (wide, high) = capture       // like a real screen, the size stays the same when the quality changes
        let fmt = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        let begin = CACurrentMediaTime()
        logLine("Pattern flashes at \(Int(Date().timeIntervalSince1970 * 1000) % 1000) ms past each second")
        let t = DispatchSource.makeTimerSource(queue: audioQ)
        t.schedule(deadline: .now(), repeating: 0.02)
        t.setEventHandler { [weak self] in
            guard let self else { return }
            // A busy Mac drops timer ticks. Make up for them, so that sound and picture keep the same time.
            repeat {
            if self.s.audio {
                let b = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: 960)!
                b.frameLength = 960
                for i in 0..<960 {
                    let v = n % 50 >= 5 ? 0 : Float(sin(Double(n * 960 + i) * 2 * .pi * 440 / 48000)) * 0.2
                    b.floatChannelData![0][i] = v; b.floatChannelData![1][i] = v
                }
                self.encodeAudio(b, at: begin + Double(n) * 0.02)
            }
            var pb: CVPixelBuffer?
            CVPixelBufferCreate(nil, wide, high, kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
                                [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &pb)
            if let pb, !self.s.still || n % 50 == 0 || n % 50 == 5 || self.s.mouseDemo && self.s.cursorBoth {
                CVPixelBufferLockBaseAddress(pb, [])
                let y = CVPixelBufferGetBaseAddressOfPlane(pb, 0)!, stride = CVPixelBufferGetBytesPerRowOfPlane(pb, 0)
                let bar = self.s.pointer ? 300 : n * 8 % (wide - 100)
                for r in 0..<high {
                    memset(y + r * stride, Int32(40 + r * 120 / high), wide)
                    memset(y + r * stride + bar, 235, 100)
                }
                for r in 0..<high / 5 { memset(y + r * stride, n % 50 < 5 && !self.s.pointer ? 235 : 16, wide) }    // flashes with each beep
                if self.s.pointer {     // like a mouse moving, plus a small light that blinks each second
                    let px = 700 + Int(300 * sin(Double(n) / 12)), py = 600 + Int(200 * cos(Double(n) / 17))
                    for r in py..<py + 24 { memset(y + r * stride + px, 16, 16) }
                    for r in 40..<100 { memset(y + r * stride + 80, n % 50 < 5 ? 235 : 16, 60) }
                }
                if self.s.mouseDemo, self.s.cursorBoth || self.q.sync(execute: { self.cursorOn }) {
                    let p = MouseWatch.demo(ProcessInfo.processInfo.systemUptime).place
                    for r in Int(p.y)..<Int(p.y) + 24 { memset(y + r * stride + Int(p.x), 16, 16) }
                }
                if self.s.words { self.drawWords(y, stride, n) }
                if self.s.scroll { self.drawScroll(y, stride, n) }
                if self.s.busy { arc4random_buf(y + high / 2 * stride, stride * high / 4) }     // hard to compress
                memset(CVPixelBufferGetBaseAddressOfPlane(pb, 1)!, 100, CVPixelBufferGetBytesPerRowOfPlane(pb, 1) * high / 2)
                CVPixelBufferUnlockBaseAddress(pb, [])
                self.q.async { self.arrived(pb) }
            }
            n += 1
            } while Double(n) * 0.02 < CACurrentMediaTime() - begin
        }
        t.resume()
        toneTimer = t
    }
}
