import Foundation

/// One muxed piece of MPEG-TS (always whole 188-byte packets).
struct TSChunk {
    let data: Data
    let isKey: Bool      // starts with PAT/PMT + an IDR frame, so a client can join here
    let rtpTime: UInt32  // 90 kHz
}

/// Minimal MPEG-TS muxer: H.264 + ADTS AAC. PIDs follow the Wi-Fi Display spec.
final class TSMuxer {
    private let pmtPID = 0x100, pcrPID = 0x1000, videoPID = 0x1011, audioPID = 0x1100
    private var cc: [Int: UInt8] = [:]
    private let hasAudio: Bool

    init(hasAudio: Bool) { self.hasAudio = hasAudio }

    func video(_ au: [UInt8], pts: Int64, pcr: Int64, key: Bool, padTo minBytes: Int) -> [UInt8] {
        var out: [UInt8] = []
        out.reserveCapacity(max(minBytes, au.count * 189 / 184) + 1200)
        if key { appendPSI(&out) }
        appendPCR(&out, pcr)
        let pes = pesHeader(streamID: 0xE0, payload: 0, pts: pts) + au
        packetize(&out, pid: videoPID, pes: pes, key: key)
        // Null packets keep the bitrate up on a still screen; TVs prebuffer by byte count.
        while out.count + 188 <= minBytes {
            out += [0x47, 0x1F, 0xFF, 0x10]
            out += [UInt8](repeating: 0xFF, count: 184)
        }
        return out
    }

    func audio(_ adts: [UInt8], pts: Int64) -> [UInt8] {
        var out: [UInt8] = []
        packetize(&out, pid: audioPID, pes: pesHeader(streamID: 0xC0, payload: adts.count, pts: pts) + adts, key: false)
        return out
    }

    private func pesHeader(streamID: UInt8, payload: Int, pts: Int64) -> [UInt8] {
        let len = payload == 0 ? 0 : payload + 8
        let p = UInt64(bitPattern: pts) & 0x1_FFFF_FFFF
        return [0, 0, 1, streamID, UInt8(len >> 8 & 0xFF), UInt8(len & 0xFF), 0x84, 0x80, 5,
                0x21 | UInt8(p >> 30 & 7) << 1,
                UInt8(p >> 22 & 0xFF), UInt8(p >> 15 & 0x7F) << 1 | 1,
                UInt8(p >> 7 & 0xFF), UInt8(p & 0x7F) << 1 | 1]
    }

    private func nextCC(_ pid: Int) -> UInt8 {
        let c = cc[pid, default: 0]
        cc[pid] = (c + 1) & 15
        return c
    }

    private func packetize(_ out: inout [UInt8], pid: Int, pes: [UInt8], key: Bool) {
        var pos = 0
        while pos < pes.count {
            let first = pos == 0
            var af: [UInt8]? = first && key ? [0x40] : nil   // random access indicator
            let room = 184 - (af.map { $0.count + 1 } ?? 0)
            let take = min(room, pes.count - pos)
            let pad = room - take
            if pad > 0 {
                if af != nil { af! += [UInt8](repeating: 0xFF, count: pad) }
                else if pad == 1 { af = [] }
                else { af = [0] + [UInt8](repeating: 0xFF, count: pad - 2) }
            }
            out.append(0x47)
            out.append((first ? 0x40 : 0) | UInt8(pid >> 8))
            out.append(UInt8(pid & 0xFF))
            out.append((af == nil ? 0x10 : 0x30) | nextCC(pid))
            if let af { out.append(UInt8(af.count)); out += af }
            out += pes[pos..<pos + take]
            pos += take
        }
    }

    private func appendPCR(_ out: inout [UInt8], _ pcr: Int64) {
        let b = UInt64(bitPattern: pcr) & 0x1_FFFF_FFFF
        out += [0x47, UInt8(pcrPID >> 8), UInt8(pcrPID & 0xFF), 0x20 | cc[pcrPID, default: 0], 183, 0x10,
                UInt8(b >> 25 & 0xFF), UInt8(b >> 17 & 0xFF), UInt8(b >> 9 & 0xFF), UInt8(b >> 1 & 0xFF),
                UInt8(b & 1) << 7 | 0x7E, 0]
        out += [UInt8](repeating: 0xFF, count: 176)
    }

    private func appendPSI(_ out: inout [UInt8]) {
        section(&out, pid: 0, [0x00, 0xB0, 13, 0, 1, 0xC1, 0, 0, 0, 1, 0xE0 | UInt8(pmtPID >> 8), UInt8(pmtPID & 0xFF)])
        var es: [UInt8] = [0x1B, 0xE0 | UInt8(videoPID >> 8), UInt8(videoPID & 0xFF), 0xF0, 0]
        if hasAudio { es += [0x0F, 0xE0 | UInt8(audioPID >> 8), UInt8(audioPID & 0xFF), 0xF0, 0] }
        section(&out, pid: pmtPID, [0x02, 0xB0, UInt8(9 + es.count + 4), 0, 1, 0xC1, 0, 0,
                                    0xE0 | UInt8(pcrPID >> 8), UInt8(pcrPID & 0xFF), 0xF0, 0] + es)
    }

    private func section(_ out: inout [UInt8], pid: Int, _ body: [UInt8]) {
        var crc: UInt32 = 0xFFFF_FFFF
        for b in body {
            crc ^= UInt32(b) << 24
            for _ in 0..<8 { crc = crc & 0x8000_0000 != 0 ? crc << 1 ^ 0x04C1_1DB7 : crc << 1 }
        }
        var p: [UInt8] = [0x47, 0x40 | UInt8(pid >> 8), UInt8(pid & 0xFF), 0x10 | nextCC(pid), 0] + body
        p += [UInt8(crc >> 24), UInt8(crc >> 16 & 0xFF), UInt8(crc >> 8 & 0xFF), UInt8(crc & 0xFF)]
        p += [UInt8](repeating: 0xFF, count: 188 - p.count)
        out += p
    }
}
