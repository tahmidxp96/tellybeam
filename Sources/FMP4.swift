import Foundation

/// Minimal fragmented-MP4 writer (H.264 + AAC-LC 48 kHz stereo) for browsers' Media Source Extensions.
struct FMP4 {
    private var seq: UInt32 = 0

    private static func be32(_ v: Int) -> [UInt8] { [UInt8(v >> 24 & 255), UInt8(v >> 16 & 255), UInt8(v >> 8 & 255), UInt8(v & 255)] }
    private static func be16(_ v: Int) -> [UInt8] { [UInt8(v >> 8 & 255), UInt8(v & 255)] }
    private static func box(_ t: String, _ parts: [UInt8]...) -> [UInt8] {
        let n = parts.reduce(8) { $0 + $1.count }
        return be32(n) + Array(t.utf8) + parts.flatMap { $0 }
    }
    private static let matrix = [0x10000, 0, 0, 0, 0x10000, 0, 0, 0, 0x4000_0000].flatMap(be32)
    private static func zeros(_ n: Int) -> [UInt8] { [UInt8](repeating: 0, count: n) }

    static func codecs(sps: [UInt8], audio: Bool) -> String {
        String(format: "avc1.%02x%02x%02x", sps[1], sps[2], sps[3]) + (audio ? ", mp4a.40.2" : "")
    }

    static func initSegment(sps: [UInt8], pps: [UInt8], width: Int, height: Int, video: Bool = true, audio: Bool) -> [UInt8] {
        var avcC: [UInt8] = [1, sps[1], sps[2], sps[3], 0xFF, 0xE1] + be16(sps.count) + sps + [1] + be16(pps.count) + pps
        if sps[1] >= 100 { avcC += [0xFD, 0xF8, 0xF8, 0] }
        let avc1 = box("avc1", zeros(6) + be16(1) + zeros(16) + be16(width) + be16(height) + be32(0x48_0000) + be32(0x48_0000)
                       + be32(0) + be16(1) + zeros(32) + be16(24) + [0xFF, 0xFF], box("avcC", avcC))
        let dec: [UInt8] = [4, 17, 0x40, 0x15, 0, 0, 0] + be32(192_000) + be32(192_000) + [5, 2, 0x11, 0x90]
        let es: [UInt8] = [3, UInt8(3 + dec.count + 3), 0, 2, 0] + dec + [6, 1, 2]
        let mp4a = box("mp4a", zeros(6) + be16(1) + zeros(8) + be16(2) + be16(16) + be32(0) + be32(48000 << 16), box("esds", zeros(4) + es))

        func trak(_ id: Int, _ scale: Int, _ handler: String, _ header: [UInt8], _ entry: [UInt8], _ w: Int, _ h: Int) -> [UInt8] {
            let stbl = box("stbl", box("stsd", zeros(4) + be32(1) + entry), box("stts", zeros(8)), box("stsc", zeros(8)),
                           box("stsz", zeros(12)), box("stco", zeros(8)))
            let dinf = box("dinf", box("dref", zeros(4) + be32(1), box("url ", [0, 0, 0, 1])))
            return box("trak",
                box("tkhd", [0, 0, 0, 7] + zeros(8) + be32(id) + zeros(8) + zeros(8) + zeros(4) + be16(w == 0 ? 0x100 : 0) + zeros(2) + matrix + be32(w << 16) + be32(h << 16)),
                box("mdia", box("mdhd", zeros(12) + be32(scale) + be32(0) + [0x55, 0xC4, 0, 0]),
                    box("hdlr", zeros(8) + Array(handler.utf8) + zeros(12) + [0]),
                    box("minf", header, dinf, stbl)))
        }
        var traks: [UInt8] = [], mvex: [UInt8] = []
        func trex(_ id: Int) -> [UInt8] { box("trex", zeros(4) + be32(id) + be32(1) + zeros(12)) }
        if video { traks += trak(1, 90000, "vide", box("vmhd", [0, 0, 0, 1] + zeros(8)), avc1, width, height); mvex += trex(1) }
        if audio { traks += trak(2, 48000, "soun", box("smhd", zeros(8)), mp4a, 0, 0); mvex += trex(2) }
        let mvhd = box("mvhd", zeros(12) + be32(1000) + be32(0) + be32(0x10000) + be16(0x100) + zeros(10) + matrix + zeros(24) + be32(3))
        return box("ftyp", Array("iso5".utf8) + be32(512) + Array("iso5iso6mp41".utf8)) + box("moov", mvhd, traks, box("mvex", mvex))
    }

    struct Sample { let data: [UInt8], duration: Int, key: Bool }
    struct Run { let track: Int, time: Int64, samples: [Sample] }

    /// One moof + mdat for everything given: some TV players only read the first moof of each append.
    mutating func fragment(_ runs: [Run]) -> [UInt8] {
        seq &+= 1
        func moof(_ base: Int) -> [UInt8] {
            var offset = base, trafs: [UInt8] = []
            for r in runs {
                var table: [UInt8] = []
                for x in r.samples { table += Self.be32(x.duration) + Self.be32(x.data.count) + Self.be32(x.key ? 0x0200_0000 : 0x0101_0000) }
                trafs += Self.box("traf", Self.box("tfhd", [0, 2, 0, 0] + Self.be32(r.track)),
                    Self.box("tfdt", [1, 0, 0, 0] + Self.be32(Int(r.time >> 32)) + Self.be32(Int(r.time & 0xFFFF_FFFF))),
                    Self.box("trun", [0, 0, 7, 1] + Self.be32(r.samples.count) + Self.be32(offset) + table))
                offset += r.samples.reduce(0) { $0 + $1.data.count }
            }
            return Self.box("moof", Self.box("mfhd", Self.zeros(4) + Self.be32(Int(seq))), trafs)
        }
        let size = runs.reduce(8) { $0 + $1.samples.reduce(0) { $0 + $1.data.count } }
        var out = moof(moof(0).count + 8) + Self.be32(size) + Array("mdat".utf8)
        out.reserveCapacity(out.count + size)
        for r in runs { for x in r.samples { out += x.data } }
        return out
    }
}
