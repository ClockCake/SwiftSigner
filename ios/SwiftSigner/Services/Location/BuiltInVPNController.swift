import Combine
import Foundation
import NetworkExtension

/// 只管理当前签名包名下的 PlumeTunnel，外部 VPN 由用户自行管理。
@MainActor
final class BuiltInVPNController: ObservableObject {
    static let shared = BuiltInVPNController()

    @Published private(set) var status: NEVPNStatus = .invalid
    @Published private(set) var hasConfiguration = false
    var onDisconnect: (() -> Void)?

    private let providerID = (Bundle.main.bundleIdentifier ?? "") + ".PlumeTunnel"
    private var manager: NETunnelProviderManager?
    private var observation: AnyCancellable?

    var isInstalled: Bool {
        guard let url = Bundle.main.builtInPlugInsURL?.appendingPathComponent("PlumeTunnel.appex") else {
            return false
        }
        return Bundle(url: url)?.bundleIdentifier == providerID
    }

    var isConnected: Bool { manager?.connection.status == .connected }

    var isRunning: Bool {
        status == .connected || status == .connecting || status == .reasserting
    }

    var statusLabel: String {
        switch status {
        case .invalid: return hasConfiguration ? "配置不可用" : "未添加配置"
        case .disconnected: return "已断开"
        case .connecting: return "正在连接"
        case .connected: return "已连接"
        case .reasserting: return "正在重连"
        case .disconnecting: return "正在断开"
        @unknown default: return "状态未知"
        }
    }

    private init() {}

    private func updateStatus() {
        let previous = status
        status = manager?.connection.status ?? .invalid
        if previous == .connected && status != .connected { onDisconnect?() }
    }

    private func observe(_ current: NETunnelProviderManager?) {
        observation = nil
        manager = current
        hasConfiguration = current != nil
        if let current {
            observation = NotificationCenter.default.publisher(for: .NEVPNStatusDidChange, object: current.connection)
                .receive(on: DispatchQueue.main)
                .sink { [weak self] _ in self?.updateStatus() }
        }
        updateStatus()
    }

    func refresh() async throws {
        guard isInstalled else { return }
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        observe(managers.first {
            ($0.protocolConfiguration as? NETunnelProviderProtocol)?.providerBundleIdentifier == providerID
        })
    }

    /// 仅由用户操作触发。首次保存时系统会要求用户批准添加 VPN 配置。
    func connect() async throws {
        guard isInstalled else {
            throw IdeviceBridgeError.plain("当前安装包未包含内置 VPN。可使用 LocalDevVPN，或在安装网页用带有 Packet Tunnel 权限的通配符描述文件重新签名并覆盖安装。")
        }
        try await refresh()
        let current = manager ?? NETunnelProviderManager()
        if manager == nil || !current.isEnabled || status == .invalid {
            let configuration = NETunnelProviderProtocol()
            configuration.providerBundleIdentifier = providerID
            configuration.serverAddress = "SwiftPlume"
            current.protocolConfiguration = configuration
            current.localizedDescription = "翎签本机 VPN"
            current.isEnabled = true
            try await current.saveToPreferences()
            try await current.loadFromPreferences()
            observe(current)
        }
        if isConnected { return }
        if status == .disconnecting {
            throw IdeviceBridgeError.plain("内置 VPN 正在断开，请稍后重试")
        }
        let connection = current.connection
        if !isRunning { try connection.startVPNTunnel() }
        // startVPNTunnel 返回只表示系统已接受启动请求，握手必须等到路由实际生效。
        for tick in 0..<80 {
            try await Task.sleep(for: .milliseconds(150))
            updateStatus()
            if isConnected { return }
            if status == .invalid || (status == .disconnected && tick >= 5) {
                try await connection.fetchLastDisconnectError()
                throw IdeviceBridgeError.plain("内置 VPN 启动失败，请检查 VPN 配置及主应用和扩展的 Packet Tunnel 权限。")
            }
        }
        connection.stopVPNTunnel()
        throw IdeviceBridgeError.plain("内置 VPN 连接超时，请先断开其他 VPN 后重试。")
    }

    func disconnect(removeConfiguration: Bool = false) async throws {
        try await refresh()
        guard let manager else { return }
        if isRunning { manager.connection.stopVPNTunnel() }
        for _ in 0..<40 {
            updateStatus()
            if status == .disconnected || status == .invalid { break }
            try await Task.sleep(for: .milliseconds(125))
        }
        guard status == .disconnected || status == .invalid else {
            throw IdeviceBridgeError.plain("内置 VPN 尚未断开，请检查系统 VPN 状态。")
        }
        if removeConfiguration {
            try await manager.removeFromPreferences()
            observe(nil)
        }
    }
}
