import Foundation
#if canImport(Glibc)
import Glibc
#endif

/// `lenticular-server health`: the container's health check (no curl in the image).
enum Health {
    static func run() -> Int32 {
        let port = UInt16(ProcessInfo.processInfo.environment["LENTICULAR_PORT"].flatMap(Int.init) ?? 8090)
        let fd = socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        guard fd >= 0 else { return 1 }
        defer { close(fd) }
        var timeout = timeval(tv_sec: 4, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard connected == 0 else { return 1 }
        let request = "GET /api/status HTTP/1.0\r\nHost: localhost\r\n\r\n"
        guard request.withCString({ send(fd, $0, strlen($0), 0) }) > 0 else { return 1 }
        var buffer = [UInt8](repeating: 0, count: 64)
        let n = recv(fd, &buffer, buffer.count, 0)
        guard n > 12 else { return 1 }
        let head = String(decoding: buffer[0..<n], as: UTF8.self)
        return head.hasPrefix("HTTP/1.1 200") || head.hasPrefix("HTTP/1.0 200") ? 0 : 1
    }
}
