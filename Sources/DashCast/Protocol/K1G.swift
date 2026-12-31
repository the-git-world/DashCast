// DashCast — K1G packet format of the Royal Enfield Tripper Dash.
// Ported to Swift from REau (https://github.com/murkiriel/reau, AGPL-3.0), which cross-checked it
// against better-dash (Apache-2.0). This file is AGPL-3.0, like the rest of DashCast: see NOTICE.
//
// OUTGOING (phone → dash), big-endian:
//   [0:2] total length  [2:4] segment count (1 header + N TLVs)  [4:8] zeros
//   [8:10] 02 01  [10:12] 00 05  [12:16] "K1G "  [16] rolling seq  [17+] TLVs (type, sub, len:2, value)
// INCOMING (dash → phone): [0:2] length  [2:4] segment count  [4:8] ignored  [8+] TLVs

import Foundation

struct TLV: Equatable {
    var type: UInt8
    var sub: UInt8
    var value: [UInt8] = []
}

enum K1G {
    static let magic: [UInt8] = [0x4B, 0x31, 0x47, 0x20] // "K1G "

    /// Builds an outgoing packet; the seq byte stays 0 and is set at send time by `patchSeq`.
    static func build(_ tlvs: TLV...) -> [UInt8] { build(tlvs) }

    static func build(_ tlvs: [TLV]) -> [UInt8] {
        let segCount = 1 + tlvs.count
        var out: [UInt8] = [0, 0, UInt8((segCount >> 8) & 0xFF), UInt8(segCount & 0xFF)]
        out += [0, 0, 0, 0, 0x02, 0x01, 0x00, 0x05] + magic
        out.append(0) // seq
        for t in tlvs {
            out += [t.type, t.sub, UInt8((t.value.count >> 8) & 0xFF), UInt8(t.value.count & 0xFF)]
            out += t.value
        }
        setLength(&out)
        return out
    }

    static func tlv(_ type: UInt8, _ sub: UInt8, _ values: UInt8...) -> TLV { TLV(type: type, sub: sub, value: values) }

    static func setLength(_ p: inout [UInt8]) {
        p[0] = UInt8((p.count >> 8) & 0xFF)
        p[1] = UInt8(p.count & 0xFF)
    }

    /// The rolling seq byte (right after "K1G "), and the length fixed.
    static func patchSeq(_ pkt: [UInt8], seq: UInt8) -> [UInt8] {
        var out = pkt
        if let k = indexOf(out, magic), k + 4 < out.count { out[k + 4] = seq }
        setLength(&out)
        return out
    }

    /// Parses a dash → phone packet. Never throws; a TLV cut short is left out.
    static func parse(_ data: [UInt8]) -> [TLV] {
        guard data.count >= 8 else { return [] }
        let segCount = Int(data[2]) << 8 | Int(data[3])
        var tlvs: [TLV] = []
        var i = 8
        while tlvs.count < segCount, i + 4 <= data.count {
            let len = Int(data[i + 2]) << 8 | Int(data[i + 3])
            guard i + 4 + len <= data.count else { break }
            tlvs.append(TLV(type: data[i], sub: data[i + 1], value: Array(data[(i + 4)..<(i + 4 + len)])))
            i += 4 + len
        }
        return tlvs
    }

    static func indexOf(_ hay: [UInt8], _ needle: [UInt8], fromEnd: Bool = false) -> Int? {
        guard hay.count >= needle.count else { return nil }
        let range = Array(0...(hay.count - needle.count))
        for i in (fromEnd ? range.reversed() : range) where Array(hay[i..<(i + needle.count)]) == needle {
            return i
        }
        return nil
    }
}

extension Array where Element == UInt8 {
    init(hex: String) {
        let clean = hex.replacingOccurrences(of: " ", with: "")
        var bytes: [UInt8] = []
        bytes.reserveCapacity(clean.count / 2)
        var idx = clean.startIndex
        while idx < clean.endIndex {
            let next = clean.index(idx, offsetBy: 2)
            bytes.append(UInt8(clean[idx..<next], radix: 16) ?? 0)
            idx = next
        }
        self = bytes
    }

    var hex: String { map { String(format: "%02X", $0) }.joined(separator: " ") }
}
