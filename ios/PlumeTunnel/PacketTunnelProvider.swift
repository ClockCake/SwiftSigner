import Darwin
import Foundation
import NetworkExtension

final class PacketTunnelProvider: NEPacketTunnelProvider {
    private let queue = DispatchQueue(label: "com.swiftsigner.tunnel.io")
    private var generation = 0

    override func startTunnel(options: [String: NSObject]?,
                              completionHandler: @escaping @Sendable (Error?) -> Void) {
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: PlumeTunnelSettings.peer)
        let ipv4 = NEIPv4Settings(addresses: [PlumeTunnelSettings.client], subnetMasks: ["255.255.255.252"])
        ipv4.includedRoutes = [
            NEIPv4Route(destinationAddress: PlumeTunnelSettings.peer, subnetMask: "255.255.255.255")
        ]
        settings.ipv4Settings = ipv4
        settings.mtu = 1500

        queue.async {
            self.generation += 1
            let token = self.generation
            self.setTunnelNetworkSettings(settings) { error in
                self.queue.async {
                    guard token == self.generation else {
                        completionHandler(CancellationError())
                        return
                    }
                    if error == nil { self.readBatch(token) }
                    completionHandler(error)
                }
            }
        }
    }

    private func readBatch(_ token: Int) {
        packetFlow.readPackets { [weak self] packets, families in
            guard let self else { return }
            self.queue.async {
                guard self.generation == token else { return }
                var replies: [Data] = []
                for (packet, family) in zip(packets, families) where family.int32Value == AF_INET {
                    if let reply = LocalTCPPacket.reflected(packet) { replies.append(reply) }
                }
                if !replies.isEmpty {
                    let protocols = Array(repeating: NSNumber(value: AF_INET), count: replies.count)
                    guard self.packetFlow.writePackets(replies, withProtocols: protocols) else {
                        self.cancelTunnelWithError(NSError(domain: "PlumeTunnel", code: 1,
                            userInfo: [NSLocalizedDescriptionKey: "本机 VPN 写入数据失败"]))
                        return
                    }
                }
                self.readBatch(token)
            }
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping @Sendable () -> Void) {
        queue.async {
            self.generation += 1
            completionHandler()
        }
    }
}
