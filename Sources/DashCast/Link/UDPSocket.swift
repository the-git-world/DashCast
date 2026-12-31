// DashCast — a small BSD UDP socket. BSD sockets give the exact control the dash needs: a fixed local port (2000 for
// commands, 2002 for the dash's replies), SO_BROADCAST, and a receive timeout.

import Darwin
import Foundation

enum UDPError: Error, CustomStringConvertible {
    case system(String, Int32)
    var description: String {
        switch self {
        case let .system(what, code): return "\(what) failed: \(String(cString: strerror(code))) (errno \(code))"
        }
    }
}

final class UDPSocket: @unchecked Sendable {
    let fd: Int32

    /// A socket bound to [port] on every address (0 = any free port).
    init(bindPort port: UInt16, broadcast: Bool = false, receiveTimeoutMs: Int = 500) throws {
        fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { throw UDPError.system("socket", errno) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &on, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEPORT, &on, socklen_t(MemoryLayout<Int32>.size))
        if broadcast {
            guard setsockopt(fd, SOL_SOCKET, SO_BROADCAST, &on, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
                let e = errno; close(fd); throw UDPError.system("SO_BROADCAST", e)
            }
        }
        var tv = timeval(tv_sec: receiveTimeoutMs / 1000, tv_usec: Int32((receiveTimeoutMs % 1000) * 1000))
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: INADDR_ANY)
        let rc = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard rc == 0 else { let e = errno; close(fd); throw UDPError.system("bind :\(port)", e) }
    }

    deinit { close(fd) }

    /// Sends [data] to [host]:[port]. Throws with the system's reason (for the on-screen log).
    func send(_ data: [UInt8], to host: String, port: UInt16) throws {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        inet_pton(AF_INET, host, &addr.sin_addr)
        let sent = data.withUnsafeBytes { buf in
            withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(fd, buf.baseAddress, buf.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        if sent < 0 { throw UDPError.system("send to \(host):\(port)", errno) }
    }

    /// One datagram and who sent it, or nil on timeout.
    func receive() -> (data: [UInt8], from: String)? {
        var buf = [UInt8](repeating: 0, count: 65_535)
        var from = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let n = buf.withUnsafeMutableBytes { b in
            withUnsafeMutablePointer(to: &from) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, b.baseAddress, b.count, 0, $0, &len) }
            }
        }
        guard n > 0 else { return nil }
        var ip = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        inet_ntop(AF_INET, &from.sin_addr, &ip, socklen_t(INET_ADDRSTRLEN))
        return (Array(buf[0..<n]), String(cString: ip))
    }
}
