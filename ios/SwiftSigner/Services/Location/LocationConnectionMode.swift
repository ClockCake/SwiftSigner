import Foundation

enum LocationConnectionMode: String {
    case builtIn
    case localDevVPN

    init(savedValue: String?, hasBuiltInVPN: Bool) {
        let preference = savedValue.flatMap(Self.init(rawValue:)) ?? .builtIn
        self = hasBuiltInVPN ? preference : .localDevVPN
    }

    /// 内置扩展的地址固定。只有 LocalDevVPN 使用用户保存的回环地址和端口。
    func endpoint(host: String, port: String) -> (host: String, manualPort: UInt16?)? {
        guard self == .localDevVPN else { return (PlumeTunnelSettings.peer, nil) }
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = host.isEmpty ? PlumeTunnelSettings.peer : host
        let port = port.trimmingCharacters(in: .whitespacesAndNewlines)
        if port.isEmpty { return (address, nil) }
        guard let number = UInt16(port), number > 0 else { return nil }
        return (address, number)
    }
}
