// FakeDash — a pretend Tripper Dash for testing DashCast on the Mac (the iPhone Simulator shares the Mac's network).
// It plays the dash's side of the login with a real RSA-1024 key, checks the session key, lists the commands it gets,
// says "showing the picture" (09 06 55) once video arrives, and saves the H.264 it receives to a file.
//
//   swiftc Tools/FakeDash/main.swift -o /tmp/fakedash && /tmp/fakedash RE_TEST_123456 out.h264 25
//   (then run the app with DASHCAST_TEST_DASH=127.0.0.1:12000:15000 and DASHCAST_TEST_SSID=RE_TEST_123456)

import Darwin
import Foundation
import Security

setvbuf(stdout, nil, _IOLBF, 0)
let args = CommandLine.arguments
let expectedSSID = args.count > 1 ? args[1] : "RE_TEST_123456"
let outPath = args.count > 2 ? args[2] : "fakedash.h264"
let seconds = args.count > 3 ? Double(args[3]) ?? 25 : 25
let commandPort: UInt16 = 12000, videoPort: UInt16 = 15000, appReplyPort: UInt16 = 2002

func udp(_ port: UInt16) -> Int32 {
    let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
    var tv = timeval(tv_sec: 0, tv_usec: 100_000)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    var a = sockaddr_in(); a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
    a.sin_port = port.bigEndian; a.sin_addr.s_addr = CommandLine.arguments.contains("lan") ? INADDR_ANY : inet_addr("127.0.0.1")
    let rc = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    precondition(rc == 0, "bind \(port) failed: \(String(cString: strerror(errno)))")
    return fd
}
func recv(_ fd: Int32) -> [UInt8]? {
    var b = [UInt8](repeating: 0, count: 65535)
    let n = b.withUnsafeMutableBytes { Darwin.recv(fd, $0.baseAddress, $0.count, 0) }
    return n > 0 ? Array(b[0..<n]) : nil
}
let cmd = udp(commandPort), vid = udp(videoPort)
if CommandLine.arguments.contains("lan") { print("open to the local network") }
var phone = inet_addr("127.0.0.1") // who sent the last command
func recvCommand() -> [UInt8]? {
    var b = [UInt8](repeating: 0, count: 65535), a = sockaddr_in(), l = socklen_t(MemoryLayout<sockaddr_in>.size)
    let n = withUnsafeMutablePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(cmd, &b, b.count, 0, $0, &l) } }
    if n > 0 { phone = a.sin_addr.s_addr }
    return n > 0 ? Array(b[0..<n]) : nil
}
func reply(_ tlvs: [(UInt8, UInt8, [UInt8])]) {
    // dash → phone: [len][segs][4 ignored][TLVs]
    var p: [UInt8] = [0, 0, UInt8(tlvs.count >> 8), UInt8(tlvs.count & 0xFF), 0, 0, 0, 0]
    for (t, s, v) in tlvs { p += [t, s, UInt8(v.count >> 8), UInt8(v.count & 0xFF)] + v }
    p[0] = UInt8(p.count >> 8); p[1] = UInt8(p.count & 0xFF)
    var a = sockaddr_in(); a.sin_len = UInt8(MemoryLayout<sockaddr_in>.size); a.sin_family = sa_family_t(AF_INET)
    a.sin_port = appReplyPort.bigEndian; a.sin_addr.s_addr = phone
    _ = p.withUnsafeBytes { b in withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        sendto(cmd, b.baseAddress, b.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } } }
}

// RSA key, split into modulus and exponent like the dash sends them
let key = SecKeyCreateRandomKey([kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 1024] as CFDictionary, nil)!
let der = [UInt8](SecKeyCopyExternalRepresentation(SecKeyCopyPublicKey(key)!, nil)! as Data)
func readInt(_ b: [UInt8], _ i: inout Int) -> [UInt8] {
    i += 1; var l = Int(b[i]); i += 1
    if l & 0x80 != 0 { let k = l & 0x7F; l = 0; for _ in 0..<k { l = l << 8 | Int(b[i]); i += 1 } }
    defer { i += l }; return Array(b[i..<(i + l)])
}
var di = 1; if der[di] & 0x80 != 0 { di += Int(der[di] & 0x7F) }; di += 1
let modulus = Array(readInt(der, &di).drop(while: { $0 == 0 })), exponent = readInt(der, &di)

var seen: [String: Int] = [:]
var loggedIn = false, sentShowing = false, lastPress = Date.distantPast, keyOffers = 0
var lastSeq: Int?, seqGaps = 0
var rtpPackets = 0, frames = 0, idrUnits = 0, h264 = [UInt8](), fu = [UInt8]()
var rtpSeqGaps = 0, lastRtpSeq: Int?
let start = Date()
// The joystick, as on the real dash: left, right and down on the map (only while the card has a symbol); the middle opens the music screen.
var symbol: UInt8 = 0xFF, song = "", volume: UInt8 = 0, acks = 0
var presses: [(UInt8, String)] = CommandLine.arguments.contains("volume") ? [(0x18, "middle"), (0x06, "volume up"), (0x07, "volume down")]
    : [(0x0B, "dash's own"), (0x14, "left"), (0x13, "right"), (0x15, "down"), (0x18, "middle → music screen"), (0x0A, "left"), (0x09, "right"), (0x06, "up"), (0x07, "down"), (0x05, "middle")]

while Date().timeIntervalSince(start) < seconds {
    while let p = recvCommand() {
        guard p.count >= 17, Array(p[12..<16]) == [0x4B, 0x31, 0x47, 0x20] else { print("bad packet \(p.count) B"); continue }
        if Int(p[0]) << 8 | Int(p[1]) != p.count { print("BAD LENGTH field") }
        let s = Int(p[16]); if let l = lastSeq, s != (l + 1) & 0xFF { seqGaps += 1 }; lastSeq = s
        var i = 17
        while i + 4 <= p.count {
            let (t, sb) = (p[i], p[i + 1]); let l = Int(p[i + 2]) << 8 | Int(p[i + 3])
            guard i + 4 + l <= p.count else { print("TLV cut short"); break }
            let v = Array(p[(i + 4)..<(i + 4 + l)]); i += 4 + l
            seen[String(format: "%02X %02X", t, sb), default: 0] += 1
            if t == 0x08 && sb == 0x04 && !loggedIn && keyOffers < 3 {   // auth request → offer the key, in two packets
                keyOffers += 1
                reply([(0x07, 0x00, modulus)]); reply([(0x07, 0x03, exponent)])
            }
            if t == 0x08 && sb == 0x00 && l == 0x80 {                     // the session key
                let plain = SecKeyCreateDecryptedData(key, .rsaEncryptionPKCS1, Data(v) as CFData, nil).map { [UInt8]($0 as Data) }
                let ok = plain.map { $0.count == expectedSSID.utf8.count + 32 && Array($0.prefix(expectedSSID.utf8.count)) == Array(expectedSSID.utf8) } ?? false
                print(ok ? "✓ session key decrypted: Wi-Fi name matches + 32-byte AES key" : "✗ session key wrong")
                reply([(0x07, 0x01, [ok ? 0x01 : 0x00])]); loggedIn = ok
            }
            if t == 0x05 && sb == 0x02 { if v[0] != symbol { print(String(format: "  card symbol %02X", v[0])) }; symbol = v[0] }
            if t == 0x05 && sb == 0x4C { if v[0] != volume { print("  phone volume level \(Int(v[0]) - 16) of 10") }; volume = v[0] }
            if t == 0x06 && sb == 0x80 && l == 1 && v[0] != 0x0B { acks += 1 }
            if t == 0x05 && sb == 0x0D { let s = String(decoding: v, as: UTF8.self).replacingOccurrences(of: "\0", with: "|"); if s != song { print("  song on the dash: \(s)") }; song = s }
            if t == 0x05 && sb == 0x19 { let s = v[0] == 0x55 ? "playing" : "paused"; if seen["song \(s)", default: 0] == 0 { print("  song \(s)") }; seen["song \(s)", default: 0] += 1 }
            if t == 0x06 && sb == 0x0B { print("✓ name on dash: \(String(decoding: v.dropLast(), as: UTF8.self))") }
        }
    }
    while let r = recv(vid) {
        rtpPackets += 1
        guard r.count > 12, r[0] == 0x80, r[1] & 0x7F == 96 else { print("bad RTP"); continue }
        let sq = Int(r[2]) << 8 | Int(r[3]); if let l = lastRtpSeq, sq != (l + 1) & 0xFFFF { rtpSeqGaps += 1 }; lastRtpSeq = sq
        if r.count > 12 + 1380 { print("RTP payload too big: \(r.count - 12)") }
        let marker = r[1] & 0x80 != 0, pl = Array(r[12...])
        var unit: [UInt8]?
        switch pl[0] & 0x1F {
        case 24: print("✗ STAP-A sent (the dash rejects it)")
        case 28:
            if pl[1] & 0x80 != 0 { fu = [(pl[0] & 0xE0) | (pl[1] & 0x1F)] }
            fu += pl[2...]
            if pl[1] & 0x40 != 0 { unit = fu }
        default: unit = pl
        }
        if let u = unit {
            if u[0] & 0x1F == 7 { idrUnits += 1 }        // SPS + PPS + IDR bundle
            if u[0] & 0x1F == 6 || u[0] & 0x1F == 9 { print("✗ SEI/AUD sent") }
            h264 += [0, 0, 0, 1] + u
        }
        if marker { frames += 1 }
        if loggedIn && !sentShowing && frames >= 6 { reply([(0x09, 0x06, [0x55])]); sentShowing = true; print("→ told the app: showing the picture (09 06 55)") }
        if sentShowing, frames >= 30, !presses.isEmpty, Date().timeIntervalSince(lastPress) > 2.5 {
            let (code, name) = presses.removeFirst(); lastPress = Date()
            if (0x13...0x15).contains(code) && symbol >= 0x5A { print("✗ \(name): no symbol on the card, the dash keeps the press to itself") }
            else { reply([(0x09, 0x00, [code])]); print(String(format: "→ pressed %02X \(name)", code)) }
        }
    }
}
try! Data(h264).write(to: URL(fileURLWithPath: outPath))
print("\n== commands received (type sub × count) ==")
for (k, n) in seen.sorted(by: { $0.key < $1.key }) { print("  \(k) × \(n)") }
print("== summary ==")
print("presses acknowledged: \(acks)")
print("logged in: \(loggedIn) · sequence gaps: \(seqGaps) · RTP packets: \(rtpPackets) (gaps \(rtpSeqGaps)) · frames: \(frames) · keyframe bundles: \(idrUnits)")
print("video saved: \(outPath) (\(h264.count) bytes)")
