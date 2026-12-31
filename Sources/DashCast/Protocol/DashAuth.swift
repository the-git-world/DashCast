// DashCast — the dash's login: it sends an RSA-1024 public key (modulus 07 00, exponent 07 03, maybe in separate
// packets); the phone answers with RSA-PKCS#1(Wi-Fi name ‖ random AES-256 key); the dash confirms with 07 01 01.
// Logic ported from REau (DashAuth.kt, AGPL-3.0), itself from better-dash (Apache-2.0). AGPL-3.0: see NOTICE.

import Foundation
import Security

enum AuthEvent {
    case sendKey([UInt8])
    case confirmed
    case rejected
    case none
}

final class DashAuth {
    private let ssid: String
    private var modulus: [UInt8]?
    private var exponent: [UInt8]?
    private var keySent = false
    private(set) var sessionKey: [UInt8]?

    init(ssid: String) { self.ssid = ssid }

    func ingest(_ tlv: TLV) -> AuthEvent {
        guard tlv.type == 0x07 else { return .none }
        switch tlv.sub {
        case 0x00:
            if modulus == nil { modulus = tlv.value }
            return offerKey()
        case 0x03:
            if exponent == nil { exponent = tlv.value }
            return offerKey()
        case 0x01:
            return tlv.value.first == 0x01 ? .confirmed : .rejected
        default:
            return .none
        }
    }

    func reset() {
        modulus = nil; exponent = nil; keySent = false; sessionKey = nil
    }

    private func offerKey() -> AuthEvent {
        guard !keySent, let m = modulus, let e = exponent else { return .none }
        guard let packet = buildKeyPacket(modulus: m, exponent: e) else {
            modulus = nil; exponent = nil
            return .none
        }
        keySent = true
        return .sendKey(packet)
    }

    private func buildKeyPacket(modulus: [UInt8], exponent: [UInt8]) -> [UInt8]? {
        var aes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, aes.count, &aes) == errSecSuccess else { return nil }
        let payload = Array(ssid.utf8) + aes

        let der = Self.pkcs1PublicKey(modulus: modulus, exponent: exponent)
        let attrs: [CFString: Any] = [
            kSecAttrKeyType: kSecAttrKeyTypeRSA,
            kSecAttrKeyClass: kSecAttrKeyClassPublic,
            kSecAttrKeySizeInBits: 1024,
        ]
        guard let key = SecKeyCreateWithData(Data(der) as CFData, attrs as CFDictionary, nil),
              let cipher = SecKeyCreateEncryptedData(key, .rsaEncryptionPKCS1, Data(payload) as CFData, nil) as Data?,
              cipher.count == 128
        else { return nil }

        sessionKey = aes
        return DashCommands.authSendKey([UInt8](cipher))
    }

    /// DER of PKCS#1 RSAPublicKey: SEQUENCE { INTEGER modulus, INTEGER exponent }, the form SecKeyCreateWithData takes.
    static func pkcs1PublicKey(modulus: [UInt8], exponent: [UInt8]) -> [UInt8] {
        func integer(_ raw: [UInt8]) -> [UInt8] {
            var v = Array(raw.drop(while: { $0 == 0 }))
            if v.isEmpty { v = [0] }
            if v[0] & 0x80 != 0 { v.insert(0, at: 0) }
            return [0x02] + length(v.count) + v
        }
        let body = integer(modulus) + integer(exponent)
        return [0x30] + length(body.count) + body
    }

    private static func length(_ n: Int) -> [UInt8] {
        if n < 0x80 { return [UInt8(n)] }
        var bytes: [UInt8] = []
        var x = n
        while x > 0 { bytes.insert(UInt8(x & 0xFF), at: 0); x >>= 8 }
        return [0x80 | UInt8(bytes.count)] + bytes
    }
}
