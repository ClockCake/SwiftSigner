import Darwin
import Foundation
import UIKit
import UserNotifications
#if !targetEnvironment(simulator)
import idevice
#endif

/// iOS 27+ 本机直接配对服务（基于 idevice `pairable_host` 接口，无需电脑与 iloader）
@MainActor
final class OnDevicePairingManager: ObservableObject {
    static let shared = OnDevicePairingManager()

    /// 当前系统是否支持免电脑本机配对（iOS / iPadOS 27 及以上）
    static var isSupported: Bool {
        ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27
    }

    enum Phase: Equatable {
        case idle
        case waitingForSettings(hostName: String)
        case handshaking
        case showingPIN(String)
        case succeeded(deviceName: String)
        case failed(String)

        var isRunning: Bool {
            switch self {
            case .waitingForSettings, .handshaking, .showingPIN:
                return true
            default:
                return false
            }
        }
    }

    @Published private(set) var phase: Phase = .idle
    @Published private(set) var advertisedHostName: String = ""

    private var activeSessionID: UUID?
    private var bonjourService: NetService?
    private var cancelSocketFD: Int32 = -1
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid
    private let keepAlive = LocationKeepAlive()

    private init() {}

    /// 启动本机配对广播，等待用户在「系统设置 → 隐私与安全性 → 开发者模式」中选择本机主机
    func startPairing() {
        guard !phase.isRunning else { return }

        guard Self.isSupported else {
            phase = .failed("本机直接配对仅支持 iOS / iPadOS 27 及以上系统，当前系统请导入 iloader 配对文件。")
            return
        }

        #if targetEnvironment(simulator)
        phase = .failed("模拟器不支持本机配对，请在 iOS 27 真机上使用。")
        return
        #else
        let hostName = Self.generateHostName()
        let sessionID = UUID()
        activeSessionID = sessionID
        advertisedHostName = hostName
        phase = .waitingForSettings(hostName: hostName)

        // 请求通知权限，以便用户切到「系统设置」时在顶部横幅直接看到 6 位验证码
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }

        // 切到「系统设置」期间保持进程存活
        beginKeepAlive()

        DispatchQueue.global(qos: .userInitiated).async {
            let outcome = Self.runPairingWorker(
                hostName: hostName,
                onListenerReady: { fd, serviceID, txt in
                    DispatchQueue.main.sync {
                        guard self.activeSessionID == sessionID else { return false }
                        self.cancelSocketFD = Darwin.dup(fd)
                        self.publishBonjour(serviceID: serviceID, port: Self.socketPort(fd), txt: txt)
                        return true
                    }
                },
                onPeerConnected: {
                    DispatchQueue.main.sync {
                        guard self.activeSessionID == sessionID else { return false }
                        self.phase = .handshaking
                        return true
                    }
                },
                onPINReceived: { pin in
                    Task { @MainActor in
                        guard self.activeSessionID == sessionID else { return }
                        self.phase = .showingPIN(pin)
                        Self.postPINNotification(pin)
                    }
                },
                isCancelled: {
                    DispatchQueue.main.sync { self.activeSessionID != sessionID }
                }
            )

            Task { @MainActor in
                guard self.activeSessionID == sessionID else { return }
                self.cleanupResources()
                switch outcome {
                case .success(let deviceName):
                    LocationSimulationService.shared.onPairingFileUpdated()
                    LocationSimulationService.shared.toastMessage = "本机配对成功，配对凭证已自动保存"
                    self.phase = .succeeded(deviceName: deviceName)
                case .failure(let error):
                    self.phase = .failed(error.localizedDescription)
                }
            }
        }
        #endif
    }

    func cancel() {
        activeSessionID = nil
        cleanupResources()
        phase = .idle
    }

    func resetIfFinished() {
        if !phase.isRunning {
            phase = .idle
        }
    }

    // MARK: - 资源与保活

    private func beginKeepAlive() {
        keepAlive.start()
        endBackgroundTask()
        backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "SwiftPlume.OnDevicePairing") { [weak self] in
            Task { @MainActor in
                self?.endBackgroundTask()
            }
        }
    }

    private func cleanupResources() {
        activeSessionID = nil
        bonjourService?.stop()
        bonjourService = nil
        if cancelSocketFD >= 0 {
            Darwin.shutdown(cancelSocketFD, SHUT_RDWR)
            Darwin.close(cancelSocketFD)
            cancelSocketFD = -1
        }
        keepAlive.stop()
        endBackgroundTask()
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }

    private func publishBonjour(serviceID: String, port: UInt16, txt: [String: Data]) {
        bonjourService?.stop()
        let service = NetService(
            domain: "",
            type: "_remotepairing-pairable-host._tcp.",
            name: serviceID,
            port: Int32(port)
        )
        service.setTXTRecord(NetService.data(fromTXTRecord: txt))
        service.publish()
        bonjourService = service
    }

    private static func postPINNotification(_ pin: String) {
        let content = UNMutableNotificationContent()
        content.title = "翎签本机配对验证码"
        content.body = "请在系统设置中输入验证码：\(pin)"
        content.sound = .default
        let request = UNNotificationRequest(
            identifier: "com.swiftsigner.location.pairing-pin",
            content: content,
            trigger: nil
        )
        UNUserNotificationCenter.current().add(request)
    }

    private static func generateHostName() -> String {
        let alphabet = Array("abcdefghjkmnpqrstuvwxyz23456789")
        let suffix = (0..<4).map { _ in alphabet[Int.random(in: 0..<alphabet.count)] }
        return "SwiftPlume-\(String(suffix))"
    }
}

// MARK: - 真机 FFI 配对工作线程

#if !targetEnvironment(simulator)

private final class PairingPINRelay {
    let handler: (String) -> Void
    init(_ handler: @escaping (String) -> Void) { self.handler = handler }
}

private func swiftPlumePairingPINCallback(pin: UnsafePointer<CChar>?, context: UnsafeMutableRawPointer?) {
    guard let pin, let context else { return }
    let code = String(cString: pin)
    let relay = Unmanaged<PairingPINRelay>.fromOpaque(context).takeUnretainedValue()
    relay.handler(code)
}

private extension OnDevicePairingManager {
    nonisolated static func runPairingWorker(
        hostName: String,
        onListenerReady: (Int32, String, [String: Data]) -> Bool,
        onPeerConnected: () -> Bool,
        onPINReceived: @escaping (String) -> Void,
        isCancelled: () -> Bool
    ) -> Result<String, IdeviceBridgeError> {
        var host: OpaquePointer?
        var serviceIDPtr: UnsafeMutablePointer<CChar>?
        var txtPtr: UnsafeMutablePointer<UInt8>?
        var txtLen: UInt = 0
        var hostAltIRK = [UInt8](repeating: 0, count: 16)

        let prepErr = hostAltIRK.withUnsafeMutableBufferPointer { irkBuf in
            hostName.withCString { namePtr in
                "Mac17,7".withCString { modelPtr in
                    pairable_host_prepare(
                        namePtr,
                        modelPtr,
                        false,
                        &host,
                        &serviceIDPtr,
                        &txtPtr,
                        &txtLen,
                        irkBuf.baseAddress
                    )
                }
            }
        }
        if let prepErr {
            return .failure(IdeviceBridgeError.consume(prepErr, stage: "初始化本机配对失败"))
        }
        guard let host, let serviceIDPtr, let txtPtr else {
            pairable_host_free(host)
            idevice_string_free(serviceIDPtr)
            idevice_data_free(txtPtr, txtLen)
            return .failure(.plain("初始化本机配对失败", "未返回广播参数"))
        }
        defer {
            pairable_host_free(host)
            idevice_string_free(serviceIDPtr)
            idevice_data_free(txtPtr, txtLen)
        }

        let serviceID = String(cString: serviceIDPtr)
        let txtBytes = Data(bytes: txtPtr, count: Int(txtLen))
        guard let txtDict = parseTXTRecord(from: txtBytes) else {
            return .failure(.plain("初始化本机配对失败", "广播 TXT 记录格式无效"))
        }

        let listenerFD: Int32
        do {
            listenerFD = try openListeningSocket()
        } catch {
            return .failure(.plain("启动本地监听端口失败", error.localizedDescription))
        }
        defer { Darwin.close(listenerFD) }

        guard onListenerReady(listenerFD, serviceID, txtDict) else {
            return .failure(.plain("配对已取消"))
        }

        let clientFD = Darwin.accept(listenerFD, nil, nil)
        guard clientFD >= 0 else {
            if isCancelled() || errno == EBADF || errno == EINVAL || errno == ECONNABORTED {
                return .failure(.plain("配对已取消"))
            }
            return .failure(.plain("等待设备连接失败", String(cString: strerror(errno))))
        }
        defer { Darwin.close(clientFD) }

        guard onPeerConnected() else {
            return .failure(.plain("配对已取消"))
        }

        let relay = PairingPINRelay(onPINReceived)
        let rawRelay = Unmanaged.passRetained(relay).toOpaque()
        defer { Unmanaged<PairingPINRelay>.fromOpaque(rawRelay).release() }

        var peer: UnsafeMutablePointer<RpPairingPeerDeviceC>?
        var pairingHandle: OpaquePointer?
        if let err = pairable_host_accept_fd(
            host,
            clientFD,
            swiftPlumePairingPINCallback,
            rawRelay,
            &peer,
            &pairingHandle
        ) {
            return .failure(IdeviceBridgeError.consume(err, stage: "本机配对失败"))
        }
        guard let pairingHandle else {
            rppairing_peer_device_free(peer)
            return .failure(.plain("本机配对失败", "未生成配对凭证"))
        }
        defer {
            rp_pairing_file_free(pairingHandle)
            rppairing_peer_device_free(peer)
        }

        guard !isCancelled() else {
            return .failure(.plain("配对已取消"))
        }

        // 先写入临时文件再转入 LocationPairingStore 私有目录
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("sp-pair-\(UUID().uuidString).plist")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        if let writeErr = tempURL.path.withCString({ rp_pairing_file_write(pairingHandle, $0) }) {
            return .failure(IdeviceBridgeError.consume(writeErr, stage: "写入配对文件失败"))
        }
        do {
            let data = try Data(contentsOf: tempURL)
            try LocationPairingStore.save(data)
        } catch {
            return .failure(.plain("保存配对凭证失败", error.localizedDescription))
        }

        let deviceName = peer?.pointee.name.flatMap { String(validatingUTF8: $0) } ?? "本机设备"
        return .success(deviceName.isEmpty ? "本机设备" : deviceName)
    }

    nonisolated static func openListeningSocket() throws -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        var one: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: INADDR_ANY)

        let bindOK = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindOK == 0, Darwin.listen(fd, 1) == 0 else {
            let err = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            Darwin.close(fd)
            throw err
        }
        return fd
    }

    nonisolated static func socketPort(_ fd: Int32) -> UInt16 {
        var addr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let ok = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.getsockname(fd, $0, &len)
            }
        }
        return ok == 0 ? UInt16(bigEndian: addr.sin_port) : 0
    }

    nonisolated static func parseTXTRecord(from plistData: Data) -> [String: Data]? {
        guard let raw = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any] else {
            return nil
        }
        var result: [String: Data] = [:]
        for (key, value) in raw {
            if let s = value as? String {
                result[key] = Data(s.utf8)
            } else if let d = value as? Data {
                result[key] = d
            } else if let n = value as? NSNumber {
                result[key] = Data(n.stringValue.utf8)
            }
        }
        return result
    }
}

#endif
