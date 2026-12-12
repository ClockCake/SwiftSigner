import Darwin
import Foundation

/// 仅处理由本机虚拟接口发往固定对端的 IPv4 TCP 包。RemotePairing 会再协商一个动态端口。
enum LocalTCPPacket {
    private static let client = inet_addr(PlumeTunnelSettings.client)
    private static let peer = inet_addr(PlumeTunnelSettings.peer)

    static func reflected(_ packet: Data) -> Data? {
        var reply = packet
        let valid = reply.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) -> Bool in
            guard bytes.count >= 20, bytes[0] >> 4 == 4, bytes[9] == UInt8(IPPROTO_TCP) else { return false }
            let headerSize = Int(bytes[0] & 0x0f) * 4
            let totalSize = (Int(bytes[2]) << 8) | Int(bytes[3])
            guard headerSize >= 20, headerSize + 20 <= totalSize, totalSize == bytes.count,
                  bytes.loadUnaligned(fromByteOffset: 12, as: UInt32.self) == client,
                  bytes.loadUnaligned(fromByteOffset: 16, as: UInt32.self) == peer else { return false }

            // 仅互换 IP，端口和负载不变。IPv4 和 TCP 伪首部中参与校验的字之和不变。
            bytes.storeBytes(of: peer, toByteOffset: 12, as: UInt32.self)
            bytes.storeBytes(of: client, toByteOffset: 16, as: UInt32.self)
            return true
        }
        return valid ? reply : nil
    }
}
