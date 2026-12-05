// SPDX-License-Identifier: GPL-2.0-or-later
import Darwin
import Foundation

/// Sends the helper's progress lines to Henge, which listens on 127.0.0.1 (HelperLogListener)
/// and writes them into henge.log. The helper runs in its own process and container, so its
/// NSLog lines otherwise only reach the system log. One UDP datagram per line; a lost line
/// costs nothing.
final class HelperLogSender {
    private let socketFD: Int32
    private var address = sockaddr_in()

    init?(port: UInt16?) {
        guard let port, port != 0 else { return nil }
        let fd = socket(AF_INET, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return nil }
        socketFD = fd
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = port.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
    }

    deinit { close(socketFD) }

    func send(_ line: String) {
        let data = Array(line.utf8.prefix(1400))
        _ = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                data.withUnsafeBytes { bytes in
                    sendto(socketFD, bytes.baseAddress, bytes.count, 0, sa,
                           socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
    }
}
