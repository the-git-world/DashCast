// DashCast — the K1G commands the prototype needs.
// Packet layouts ported from REau (https://github.com/murkiriel/reau, AGPL-3.0, DashCommands.kt), which took them from
// better-dash (Apache-2.0) and from traffic seen on the dash. AGPL-3.0: see NOTICE.

import Foundation

enum DashCommands {
    // MARK: Login (RSA-1024 + AES-256)

    /// "Send me your RSA public key".
    static let authRequest = [UInt8](hex: "0016000200000000020100054b314720000804000101")

    /// The session key: RSA-encrypted (Wi-Fi name ‖ AES-256 key). The ciphertext is 128 bytes.
    static func authSendKey(_ ciphertext: [UInt8]) -> [UInt8] {
        [UInt8](hex: "0095000200000000020100054B3147200008000080") + ciphertext
    }

    // MARK: Opening burst (the dash answers with its key only after this)

    static func initialBurst(hostname: String) -> [[UInt8]] {
        [
            authRequest,
            hostnameAnnounce(hostname),
            timeSync(),
            [UInt8](hex: "0016000200000000020100054b314720030557000155"),
            [UInt8](hex: "0016000200000000020100054b3147200405560001aa"),
            [UInt8](hex: "0016000200000000020100054b3147200506050001aa"),
            [UInt8](hex: "0016000200000000020100054b3147200605170001aa"),
            [UInt8](hex: "001d000200000000020100054b314720080a020008aa55000000000000"),
            [UInt8](hex: "0044000a00000000020100054b3147200906080001ff060300015506040001a2060f0001aa" +
                         "0601000101054c000113052d00020000051b0001190521000132054d000132"),
        ]
    }

    /// 06 06: the time of day. The dash has no clock of its own.
    static func timeSync(_ date: Date = Date()) -> [UInt8] {
        let c = Calendar.current.dateComponents([.hour, .minute, .second], from: date)
        return K1G.build(K1G.tlv(0x06, 0x06, UInt8(c.hour ?? 0), UInt8(c.minute ?? 0), UInt8(c.second ?? 0)))
    }

    /// The name on the dash's "Connected to …" screen.
    static func hostnameAnnounce(_ name: String) -> [UInt8] {
        let raw = latin1(name, max: 200)
        var out = [UInt8](hex: "0021000200000000020100054b314720")
        out += [0x01, 0x06, 0x0B, 0x00, UInt8(raw.count + 1)] + raw + [0x00]
        K1G.setLength(&out)
        return out
    }

    // MARK: Navigation / projection

    static let navContext = [UInt8](hex: "0016000200000000020100054B31472000052E00011E")
    static let emptyLists = [UInt8](hex: "002A000600000000020100054B31472000052F0001000530000100053100010005320001000533000100")
    static let navStart = [UInt8](hex: "0016000200000000020100054B31472000068000010B")
    static let navPlaceholder = K1G.build(K1G.tlv(0x06, 0x0A, 0x00, 0x00))
    static let projectionFrame = [UInt8](hex: "0016000200000000020100054B314720000556000155")
    static let projectionOn = [UInt8](hex: "0016000200000000020100054B314720000605000155")
    static let projectionStop = [UInt8](hex: "0016000200000000020100054B3147200005560001AA")
    static let projectionOff = [UInt8](hex: "0016000200000000020100054B3147200006050001AA")

    /// Reply to the dash's 09 06 55.
    static let frameDecodedIdr = [UInt8](hex: "0016000200000000020100054B314720000611000155")
    /// Reply to the dash's 09 04 55.
    static let frameDecodedP = [UInt8](hex: "0016000200000000020100054B314720000612000155")

    /// Echo of a joystick code (09 00) in 06 80.
    static func buttonAck(_ code: UInt8) -> [UInt8] { K1G.build(K1G.tlv(0x06, 0x80, code)) }

    // MARK: 1 Hz heartbeat

    private static let heartbeatTemplate = [UInt8](hex:
        "0049000b00000000020100054b3147200006080001050610000139060300015506040001a2060f0001aa" +
        "0601000101054c000113052d00020000051b0001190521000132054d000132")

    // MARK: Music: the dash's own song screen

    /// The song for the dash's music screen (its joystick then sends the song and volume buttons). Nil: no song.
    static func music(title: String, artist: String, playing: Bool) -> [[UInt8]] {
        let words = latin1(title, max: 19) + [0, 0] + latin1(artist, max: 19) // title, album (left empty), artist
        return [K1G.build(K1G.tlv(0x05, 0x17, 0x55)), K1G.build([TLV(type: 0x05, sub: 0x0D, value: words)]),
                K1G.build(K1G.tlv(0x05, 0x58, 0xAA)), K1G.build(K1G.tlv(0x05, 0x19, playing ? 0x55 : 0xAA))]
    }
    static let musicOff = K1G.build(K1G.tlv(0x05, 0x17, 0xAA))

    /// The heartbeat with no weather (icon "no data", no temperature), no call, the phone's battery and its volume (0 to 1).
    static func heartbeat(batteryPercent: Int?, volume: Float? = nil) -> [UInt8] {
        var p = heartbeatTemplate
        patch1(&p, 0x06, 0x08, 0xFF)          // weather: no data
        patch1(&p, 0x05, 0x21, 0x32)          // call: none
        if let b = batteryPercent { patch1(&p, 0x06, 0x04, UInt8(min(max(b, 0), 100) + 100)) }
        if let v = volume { patch1(&p, 0x05, 0x4C, 0x10 + UInt8((min(max(v, 0), 1) * 10).rounded())) }
        return withoutTLV(p, 0x06, 0x10, 1)   // no temperature
    }

    // MARK: Route card (0x007E). The dash needs it before navStart and about once a second after, or it closes the video.

    private static let navTemplate = [UInt8](hex:
        "007e001100000000020100054b314720250501001444657374696e6f20646520746573746520303100" +
        "050200013c050300013405050002000a05060001300507000130050800043033303305540001300509" +
        "0002004f0546000110050a000155050c000104050b0006303031303030055500012006050001aa060d0001aa")

    /// A route card with [title], the projection flag on or off, and a pin with [clock] (four digits: the time, or the arrival).
    /// While the map is up, the dash passes its joystick on only when the card has a symbol, so [pin] false also means no joystick there.
    static func standbyRouteCard(title: String, projectionOn: Bool, pin: Bool, clock: String) -> [UInt8] {
        let t = navTemplate
        let seqOff = K1G.indexOf(t, K1G.magic)! + 4
        let titleLen = Int(t[seqOff + 3]) << 8 | Int(t[seqOff + 4])
        let prefix = Array(t[0..<seqOff])
        let suffix = Array(t[(seqOff + 5 + titleLen)...])
        let rt = latin1(title, max: 19) + [0x00]

        var b = prefix + [0x00, 0x05, 0x01, UInt8((rt.count >> 8) & 0xFF), UInt8(rt.count & 0xFF)] + rt + suffix
        patch1(&b, 0x06, 0x05, projectionOn ? 0x55 : 0xAA, fromEnd: true)
        patch1(&b, 0x05, 0x0A, 0x55, fromEnd: true)       // decimal point
        patch1(&b, 0x05, 0x02, pin ? 0x3C : 0xFF, fromEnd: true)
        let digits = Array(clock.utf8)
        if digits.count == 4, let i = K1G.indexOf(b, [0x05, 0x08, 0x00, 0x04], fromEnd: true), i + 8 <= b.count { b.replaceSubrange((i + 4)..<(i + 8), with: digits) }
        K1G.setLength(&b)
        var card = withoutTLV(b, 0x05, 0x05, 2)           // no secondary distance
        card = withoutTLV(withoutTLV(card, 0x05, 0x09, 2), 0x05, 0x46, 1) // no total distance
        return card
    }

    // MARK: Helpers

    static func latin1(_ text: String, max: Int) -> [UInt8] {
        // Tamil, Hindi and other scripts in Latin letters: the dash has no others.
        var text = text
        if text.unicodeScalars.contains(where: { $0.value > 255 }) { text = text.applyingTransform(.toLatin, reverse: false)?.applyingTransform(.stripDiacritics, reverse: false) ?? text }
        let chars = text.unicodeScalars.map { $0.value < 256 ? UInt8($0.value) : UInt8(ascii: "?") }
        return Array(chars.prefix(max))
    }

    private static func patch1(_ p: inout [UInt8], _ t: UInt8, _ s: UInt8, _ v: UInt8, fromEnd: Bool = false) {
        if let i = K1G.indexOf(p, [t, s, 0x00, 0x01], fromEnd: fromEnd), i + 4 < p.count { p[i + 4] = v }
    }

    /// Removes one TLV (and lowers the segment count).
    private static func withoutTLV(_ p: [UInt8], _ t: UInt8, _ s: UInt8, _ len: Int) -> [UInt8] {
        guard let at = K1G.indexOf(p, [t, s, 0x00, UInt8(len)], fromEnd: true) else { return p }
        var out = Array(p[0..<at]) + Array(p[(at + 4 + len)...])
        let segs = (Int(out[2]) << 8 | Int(out[3])) - 1
        out[2] = UInt8((segs >> 8) & 0xFF)
        out[3] = UInt8(segs & 0xFF)
        K1G.setLength(&out)
        return out
    }
}
