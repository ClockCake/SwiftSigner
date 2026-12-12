import Foundation
import Darwin
#if !targetEnvironment(simulator)
import idevice
#endif

/// idevice FFI 调用错误
struct IdeviceBridgeError: LocalizedError {
    let stage: String
    let detail: String
    let code: Int32

    var errorDescription: String? {
        detail.isEmpty ? stage : "\(stage)：\(detail)"
    }

    #if !targetEnvironment(simulator)
    /// 消费并释放 FFI 返回的错误对象
    static func consume(_ ffiError: UnsafeMutablePointer<IdeviceFfiError>, stage: String) -> IdeviceBridgeError {
        let code = ffiError.pointee.code
        let message = ffiError.pointee.message.flatMap { String(validatingUTF8: $0) } ?? ""
        idevice_error_free(ffiError)
        return IdeviceBridgeError(stage: stage, detail: message.isEmpty ? "错误码 \(code)" : message, code: code)
    }
    #endif

    static func plain(_ stage: String, _ detail: String = "") -> IdeviceBridgeError {
        IdeviceBridgeError(stage: stage, detail: detail, code: -1)
    }
}

#if !targetEnvironment(simulator)

/// 与已配对的 RemotePairing 服务建立 CoreDevice 会话。
///
/// 注意：该类型不是线程安全的，所有方法都必须在同一个串行队列中调用。
final class IdeviceDeviceSession: @unchecked Sendable {
    private var adapter: OpaquePointer?
    private var handshake: OpaquePointer?
    /// LocationSimulation 客户端内部借用 RemoteServer，必须保证其生命周期覆盖 locationHandle
    private var remoteServer: OpaquePointer?
    private var locationHandle: OpaquePointer?

    var isConnected: Bool { adapter != nil && handshake != nil }
    var hasLocationChannel: Bool { locationHandle != nil }

    deinit {
        close()
    }

    // MARK: - 隧道

    /// 建立 RemotePairing 隧道 + RSD 握手
    func connect(pairingFileURL: URL, host: String, port: UInt16, hostname: String = "SwiftPlumeLocation") throws {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        guard host.withCString({ inet_pton(AF_INET, $0, &addr.sin_addr) }) == 1 else {
            throw IdeviceBridgeError.plain("目标地址无效", host)
        }

        try withUnsafePointer(to: &addr) { ptr in
            try ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                try openTunnel(pairingFileURL, address: address, hostname: hostname,
                               failureStage: "建立设备隧道失败（请确认 LocalDevVPN 已开启并连接 Wi-Fi）")
            }
        }
    }

    func connect(pairingFileURL: URL, endpoint: LocalDeviceEndpoint) throws {
        guard endpoint.isLocal else {
            throw IdeviceBridgeError.plain("本机网络地址已变化，请重新检测")
        }
        var storage = sockaddr_storage()
        _ = withUnsafeMutableBytes(of: &storage) { endpoint.address.copyBytes(to: $0) }
        try withUnsafePointer(to: &storage) { ptr in
            try ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                try openTunnel(pairingFileURL, address: address, hostname: "SwiftPlumeLocation",
                               failureStage: "本机开发者服务握手失败")
            }
        }
    }

    private func openTunnel(_ pairingFileURL: URL, address: UnsafePointer<sockaddr>,
                            hostname: String, failureStage: String) throws {
        close()
        var pairing: OpaquePointer?
        if let err = pairingFileURL.path.withCString({ rp_pairing_file_read($0, &pairing) }) {
            throw IdeviceBridgeError.consume(err, stage: "读取配对文件失败")
        }
        guard let pairing else { throw IdeviceBridgeError.plain("读取配对文件失败") }
        defer { rp_pairing_file_free(pairing) }

        var newAdapter: OpaquePointer?
        var newHandshake: OpaquePointer?
        let err = hostname.withCString { name in
            tunnel_create_rppairing(address, socklen_t(address.pointee.sa_len), name, pairing,
                                    nil, nil, &newAdapter, &newHandshake)
        }
        if let err {
            if let newHandshake { rsd_handshake_free(newHandshake) }
            if let newAdapter { adapter_free(newAdapter) }
            throw IdeviceBridgeError.consume(err, stage: failureStage)
        }
        guard let newAdapter, let newHandshake else {
            if let newHandshake { rsd_handshake_free(newHandshake) }
            if let newAdapter { adapter_free(newAdapter) }
            throw IdeviceBridgeError.plain("建立设备隧道失败", "未返回有效句柄")
        }
        adapter = newAdapter
        handshake = newHandshake
    }

    func close() {
        closeLocationChannel()
        if let handshake {
            rsd_handshake_free(handshake)
            self.handshake = nil
        }
        if let adapter {
            adapter_free(adapter)
            self.adapter = nil
        }
    }

    private func requireTunnel() throws -> (OpaquePointer, OpaquePointer) {
        guard let adapter, let handshake else {
            throw IdeviceBridgeError.plain("设备隧道未连接")
        }
        return (adapter, handshake)
    }

    // MARK: - 开发者镜像

    /// 查询开发者镜像（DDI）是否已挂载
    func isDeveloperImageMounted(preferCryptex: Bool) throws -> Bool {
        let (adapter, handshake) = try requireTunnel()

        if preferCryptex {
            var installed: UnsafeMutablePointer<InstalledCryptexC>?
            if cryptexd_installed_ddi(adapter, handshake, &installed) == nil {
                defer { cryptexd_free_installed_cryptex(installed) }
                if installed != nil { return true }
            }
            // cryptex 查询失败时继续用 image mounter 兜底
        }

        var mounter: OpaquePointer?
        if let err = image_mounter_connect_rsd(adapter, handshake, &mounter) {
            throw IdeviceBridgeError.consume(err, stage: "连接镜像挂载服务失败")
        }
        guard let mounter else { throw IdeviceBridgeError.plain("连接镜像挂载服务失败") }
        defer { image_mounter_free(mounter) }

        var devices: UnsafeMutablePointer<plist_t?>?
        var count: Int = 0
        if let err = image_mounter_copy_devices(mounter, &devices, &count) {
            throw IdeviceBridgeError.consume(err, stage: "查询已挂载镜像失败")
        }
        if let devices {
            for index in 0..<count {
                plist_free(devices[index])
            }
            idevice_data_free(
                UnsafeMutableRawPointer(devices).assumingMemoryBound(to: UInt8.self),
                UInt(count * MemoryLayout<plist_t?>.stride)
            )
        }
        return count > 0
    }

    /// iOS 26.4+：以 Cryptex 形式安装开发者镜像
    func installCryptexImage(directory: URL) throws {
        let (adapter, handshake) = try requireTunnel()

        var assets: OpaquePointer?
        if let err = directory.path.withCString({ cryptex1_assets_load($0, &assets) }) {
            throw IdeviceBridgeError.consume(err, stage: "加载开发者镜像文件失败")
        }
        guard let assets else { throw IdeviceBridgeError.plain("加载开发者镜像文件失败") }
        defer { cryptex1_assets_free(assets) }

        if let err = cryptexd_install_ddi(adapter, handshake, assets, nil) {
            throw IdeviceBridgeError.consume(err, stage: "安装开发者镜像失败")
        }
    }

    /// iOS 17.4 ~ 26.3：个性化挂载开发者镜像（需联网向 Apple TSS 获取签名）
    func mountPersonalizedImage(image: Data, trustCache: Data, buildManifest: Data) throws {
        let (adapter, handshake) = try requireTunnel()

        let chipID = try queryUniqueChipID()

        var mounter: OpaquePointer?
        if let err = image_mounter_connect_rsd(adapter, handshake, &mounter) {
            throw IdeviceBridgeError.consume(err, stage: "连接镜像挂载服务失败")
        }
        guard let mounter else { throw IdeviceBridgeError.plain("连接镜像挂载服务失败") }
        defer { image_mounter_free(mounter) }

        let err = image.withUnsafeBytes { imageBuf in
            trustCache.withUnsafeBytes { tcBuf in
                buildManifest.withUnsafeBytes { bmBuf in
                    image_mounter_mount_personalized_rsd(
                        mounter,
                        adapter,
                        handshake,
                        imageBuf.bindMemory(to: UInt8.self).baseAddress,
                        image.count,
                        tcBuf.bindMemory(to: UInt8.self).baseAddress,
                        trustCache.count,
                        bmBuf.bindMemory(to: UInt8.self).baseAddress,
                        buildManifest.count,
                        nil,
                        chipID
                    )
                }
            }
        }
        if let err {
            throw IdeviceBridgeError.consume(err, stage: "挂载开发者镜像失败")
        }
    }

    private func queryUniqueChipID() throws -> UInt64 {
        let (adapter, handshake) = try requireTunnel()

        var lockdown: OpaquePointer?
        if let err = lockdownd_connect_rsd(adapter, handshake, &lockdown) {
            throw IdeviceBridgeError.consume(err, stage: "连接 lockdownd 失败")
        }
        guard let lockdown else { throw IdeviceBridgeError.plain("连接 lockdownd 失败") }
        defer { lockdownd_client_free(lockdown) }

        var value: plist_t?
        if let err = lockdownd_get_value(lockdown, "UniqueChipID", nil, &value) {
            throw IdeviceBridgeError.consume(err, stage: "读取设备 ECID 失败")
        }
        defer { plist_free(value) }

        var chipID: UInt64 = 0
        plist_get_uint_val(value, &chipID)
        guard chipID != 0 else { throw IdeviceBridgeError.plain("读取设备 ECID 失败", "返回值为空") }
        return chipID
    }

    // MARK: - 定位模拟

    /// 打开 DVT LocationSimulation 通道（需开发者镜像已挂载）
    func openLocationChannel() throws {
        if locationHandle != nil { return }
        let (adapter, handshake) = try requireTunnel()

        var server: OpaquePointer?
        if let err = remote_server_connect_rsd(adapter, handshake, &server) {
            throw IdeviceBridgeError.consume(err, stage: "连接开发者服务失败")
        }
        guard let server else { throw IdeviceBridgeError.plain("连接开发者服务失败") }

        var handle: OpaquePointer?
        if let err = location_simulation_new(server, &handle) {
            remote_server_free(server)
            throw IdeviceBridgeError.consume(err, stage: "打开定位模拟通道失败")
        }
        guard let handle else {
            remote_server_free(server)
            throw IdeviceBridgeError.plain("打开定位模拟通道失败")
        }
        remoteServer = server
        locationHandle = handle
    }

    func setLocation(latitude: Double, longitude: Double) throws {
        guard let locationHandle else { throw IdeviceBridgeError.plain("定位模拟通道未打开") }
        if let err = location_simulation_set(locationHandle, latitude, longitude) {
            throw IdeviceBridgeError.consume(err, stage: "设置模拟定位失败")
        }
    }

    func clearLocation() throws {
        guard let locationHandle else { throw IdeviceBridgeError.plain("定位模拟通道未打开") }
        if let err = location_simulation_clear(locationHandle) {
            throw IdeviceBridgeError.consume(err, stage: "还原真实定位失败")
        }
    }

    /// 释放定位通道（保留隧道）
    func closeLocationChannel() {
        if let locationHandle {
            location_simulation_free(locationHandle)
            self.locationHandle = nil
        }
        if let remoteServer {
            remote_server_free(remoteServer)
            self.remoteServer = nil
        }
    }
}

/// 配对文件格式校验
enum RemotePairingFileValidator {
    static func validate(_ data: Data) throws {
        var handle: OpaquePointer?
        let err = data.withUnsafeBytes { buf in
            rp_pairing_file_from_bytes(buf.bindMemory(to: UInt8.self).baseAddress, UInt(data.count), &handle)
        }
        if let err {
            throw IdeviceBridgeError.consume(err, stage: "配对文件格式无效（需要 iloader 生成的 RemotePairing 配对文件）")
        }
        if let handle { rp_pairing_file_free(handle) }
    }
}

#else

/// 模拟器桩实现：idevice 预编译库仅提供真机 arm64，模拟器下仅用于调试界面
final class IdeviceDeviceSession: @unchecked Sendable {
    private static let unsupported = IdeviceBridgeError.plain("模拟器不支持虚拟定位", "请在 iPhone 真机上运行")

    var isConnected: Bool { false }
    var hasLocationChannel: Bool { false }

    func connect(pairingFileURL: URL, host: String, port: UInt16, hostname: String = "SwiftPlumeLocation") throws { throw Self.unsupported }
    func connect(pairingFileURL: URL, endpoint: LocalDeviceEndpoint) throws { throw Self.unsupported }
    func close() {}
    func isDeveloperImageMounted(preferCryptex: Bool) throws -> Bool { throw Self.unsupported }
    func installCryptexImage(directory: URL) throws { throw Self.unsupported }
    func mountPersonalizedImage(image: Data, trustCache: Data, buildManifest: Data) throws { throw Self.unsupported }
    func openLocationChannel() throws { throw Self.unsupported }
    func setLocation(latitude: Double, longitude: Double) throws { throw Self.unsupported }
    func clearLocation() throws { throw Self.unsupported }
    func closeLocationChannel() {}
}

enum RemotePairingFileValidator {
    /// 模拟器下仅做基础 plist 字段校验
    static func validate(_ data: Data) throws {
        guard let dict = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              dict["public_key"] is Data, dict["private_key"] is Data, dict["identifier"] is String else {
            throw IdeviceBridgeError.plain("配对文件格式无效（需要 iloader 生成的 RemotePairing 配对文件）")
        }
    }
}

#endif
