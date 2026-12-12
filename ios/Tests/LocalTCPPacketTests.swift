import Foundation

// 与 TunnelShared/PlumeTunnelSettings.swift、PlumeTunnel/LocalTCPPacket.swift 一起编译。
@main
enum LocalTCPPacketTests {
    static func main() {
        let client: [UInt8] = [10, 7, 0, 2]
        let peer: [UInt8] = [10, 7, 0, 1]
        var packet = Data([
            0x45, 0, 0, 43, 0, 1, 0x40, 0, 64, 6, 0, 0,
            10, 7, 0, 2, 10, 7, 0, 1,
            0xc8, 0x01, 0xc0, 0, 0, 0, 0, 1, 0, 0, 0, 0,
            0x50, 0x10, 0x20, 0, 0, 0, 0, 0, 1, 2, 3
        ])
        var expected = packet
        expected.replaceSubrange(12..<20, with: peer + client)
        precondition(LocalTCPPacket.reflected(packet) == expected)
        precondition(LocalTCPPacket.reflected(expected) == nil)
        // 反向 TCP 流量使用相同的出站 IP 方向，端口由系统分配。
        packet.replaceSubrange(20..<24, with: [0xc1, 0x02, 0xc8, 0x01])
        precondition(LocalTCPPacket.reflected(packet)?.suffix(from: 20) == packet.suffix(from: 20))
        for (offset, value) in [(0, 0x65), (0, 0x4f), (3, 42), (9, 17), (15, 3), (19, 8)] {
            var other = packet
            other[offset] = UInt8(value)
            precondition(LocalTCPPacket.reflected(other) == nil)
        }
        precondition(LocalTCPPacket.reflected(Data()) == nil)
    }
}
