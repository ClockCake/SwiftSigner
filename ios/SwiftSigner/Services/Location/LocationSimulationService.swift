import CoreLocation
import Foundation
import SwiftUI

/// 已保存 / 最近使用的模拟地点（坐标统一以 WGS-84 存储，即实际写入系统的 GPS 坐标）
struct SimulatedPlace: Codable, Identifiable, Equatable, Hashable {
    var id = UUID()
    var name: String
    var latitude: Double
    var longitude: Double
    var updatedAt = Date()

    var coordinate: CLLocationCoordinate2D {
        CLLocationCoordinate2D(latitude: latitude, longitude: longitude)
    }

    func isNear(_ other: CLLocationCoordinate2D) -> Bool {
        abs(latitude - other.latitude) < 0.00001 && abs(longitude - other.longitude) < 0.00001
    }
}

/// 后台保活：模拟期间持续运行低功耗定位更新，防止 App 挂起导致隧道断开
final class LocationKeepAlive: NSObject, CLLocationManagerDelegate {
    private let manager = CLLocationManager()
    private(set) var isRunning = false

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyThreeKilometers
        manager.distanceFilter = CLLocationDistanceMax
        manager.pausesLocationUpdatesAutomatically = false
    }

    var authorizationStatus: CLAuthorizationStatus { manager.authorizationStatus }

    func requestAuthorization() {
        if manager.authorizationStatus == .notDetermined {
            manager.requestWhenInUseAuthorization()
        }
    }

    func start() {
        guard !isRunning else { return }
        isRunning = true
        switch manager.authorizationStatus {
        case .notDetermined:
            manager.requestAlwaysAuthorization()
        case .authorizedWhenInUse:
            manager.requestAlwaysAuthorization()
            beginUpdates()
        case .authorizedAlways:
            beginUpdates()
        default:
            break
        }
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
    }

    private func beginUpdates() {
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        manager.startUpdatingLocation()
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        guard isRunning else { return }
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            beginUpdates()
        default:
            break
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {}
    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}
}

/// 虚拟定位核心服务：配对文件 → 本机隧道 → 开发者镜像 → DVT 定位模拟
@MainActor
final class LocationSimulationService: ObservableObject {
    static let shared = LocationSimulationService()

    enum StepState: Equatable {
        case idle
        case working
        case ready
        case failed(String)

        var isReady: Bool { self == .ready }
    }

    // MARK: 状态

    @Published private(set) var hasPairingFile = false
    @Published private(set) var tunnelState: StepState = .idle
    @Published private(set) var imageState: StepState = .idle
    @Published private(set) var simulatedCoordinate: CLLocationCoordinate2D?
    @Published private(set) var simulatedName: String?
    @Published private(set) var isBusy = false
    @Published private(set) var progressMessage: String?
    @Published var lastError: String?
    @Published var toastMessage: String?
    @Published private(set) var resolvedEndpoint: String?
    @Published private(set) var connectionMode: LocationConnectionMode
    var simulationInterrupted: Bool {
        simulatedCoordinate != nil && heartbeat == nil && !isBusy
    }

    @Published private(set) var recents: [SimulatedPlace] = []
    @Published private(set) var favorites: [SimulatedPlace] = []

    /// 地图选点坐标纠偏：中国大陆 Apple 地图使用 GCJ-02，开启后自动换算为 WGS-84 再写入系统
    static let mapCorrectionKey = "location.mapGCJCorrection"
    static let targetHostKey = "location.targetHost"
    static let manualPortKey = "location.manualPort"

    /// 上次成功应用的模拟坐标（App 重启后用于快速恢复）
    var lastAppliedPlace: SimulatedPlace? {
        guard let data = UserDefaults.standard.data(forKey: Keys.lastApplied) else { return nil }
        return try? JSONDecoder().decode(SimulatedPlace.self, from: data)
    }

    // MARK: 私有

    private enum Keys {
        static let connectionMode = "location.connectionMode"
        static let recents = "location.recents"
        static let favorites = "location.favorites"
        static let lastApplied = "location.lastApplied"
    }

    private let queue = DispatchQueue(label: "com.swiftsigner.location.ffi", qos: .userInitiated)
    private let session = IdeviceDeviceSession()
    private let vpn = BuiltInVPNController.shared
    private let keepAlive = LocationKeepAlive()
    private var heartbeat: Timer?
    private var heartbeatInFlight = false

    // 外部 VPN 由用户连接，是否可用以实际的设备握手为准。
    private var canAttemptHandshake: Bool {
        connectionMode == .localDevVPN || vpn.isConnected
    }

    private init() {
        connectionMode = LocationConnectionMode(
            savedValue: UserDefaults.standard.string(forKey: Keys.connectionMode),
            hasBuiltInVPN: BuiltInVPNController.shared.isInstalled
        )
        recents = Self.loadPlaces(Keys.recents)
        favorites = Self.loadPlaces(Keys.favorites)
        refreshPairingState()
        vpn.onDisconnect = { [weak self] in
            guard let self, self.connectionMode == .builtIn else { return }
            self.stopHeartbeat()
            self.resetConnection()
        }
    }

    func setConnectionMode(_ mode: LocationConnectionMode) async {
        guard mode != connectionMode, !isBusy, !OnDevicePairingManager.shared.phase.isRunning,
              simulatedCoordinate == nil || simulationInterrupted,
              mode == .localDevVPN || vpn.isInstalled else { return }
        if connectionMode == .builtIn && vpn.isRunning {
            await setBuiltInVPN(false)
            guard lastError == nil else { return }
        }
        resetConnection()
        lastError = nil
        toastMessage = nil
        connectionMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: Keys.connectionMode)
        if mode == .builtIn { await refreshBuiltInVPN() }
    }

    func localDevEndpointChanged() {
        guard connectionMode == .localDevVPN, !isBusy, heartbeat == nil else { return }
        resetConnection()
        lastError = nil
        toastMessage = nil
    }

    func refreshBuiltInVPN() async {
        guard connectionMode == .builtIn, !isBusy else { return }
        do { try await vpn.refresh() }
        catch {
            if connectionMode == .builtIn { lastError = "无法读取翎签 VPN 配置：\(error.localizedDescription)" }
        }
    }

    func setBuiltInVPN(_ enabled: Bool, removeConfiguration: Bool = false) async {
        guard connectionMode == .builtIn, !isBusy, !OnDevicePairingManager.shared.phase.isRunning else { return }
        isBusy = true
        lastError = nil
        toastMessage = nil
        defer {
            isBusy = false
            progressMessage = nil
        }
        do {
            if enabled {
                try await startVPNIfNeeded()
            } else {
                progressMessage = "正在断开内置 VPN…"
                stopHeartbeat()
                resetConnection()
                try await vpn.disconnect(removeConfiguration: removeConfiguration)
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    // 只在用户连接、检测、应用或还原时启动。心跳不能重新打开用户已关闭的 VPN。
    private func startVPNIfNeeded() async throws {
        guard connectionMode == .builtIn, !vpn.isConnected else { return }
        progressMessage = "正在连接内置 VPN…"
        resetConnection()
        try await vpn.connect()
    }

    // MARK: - 配对文件

    func refreshPairingState() {
        hasPairingFile = LocationPairingStore.hasPairingFile
    }

    /// 本机配对完成后刷新状态并重置旧隧道
    func onPairingFileUpdated() {
        refreshPairingState()
        resetConnection()
    }

    func importPairingFile(from url: URL) {
        do {
            try LocationPairingStore.importFile(from: url)
            refreshPairingState()
            resetConnection()
            toastMessage = "配对文件导入成功"
        } catch {
            lastError = error.localizedDescription
        }
    }

    func removePairingFile() {
        LocationPairingStore.remove()
        resetConnection()
        refreshPairingState()
    }

    func requestLocationPermission() {
        keepAlive.requestAuthorization()
    }

    // MARK: - 主要操作

    /// 应用模拟定位（坐标为 WGS-84）
    func apply(_ coordinate: CLLocationCoordinate2D, name: String? = nil) async {
        guard !isBusy else { return }
        guard CLLocationCoordinate2DIsValid(coordinate) else {
            lastError = "坐标无效，请检查经纬度范围"
            return
        }
        refreshPairingState()
        guard hasPairingFile else {
            lastError = OnDevicePairingManager.isSupported ? "请先完成本机配对" : "请先导入设备配对文件"
            return
        }

        isBusy = true
        lastError = nil
        defer {
            isBusy = false
            progressMessage = nil
        }

        do {
            try await startVPNIfNeeded()
            try await prepareChannel()
            progressMessage = "正在写入模拟定位…"
            do {
                try await run { [session] in try session.setLocation(latitude: coordinate.latitude, longitude: coordinate.longitude) }
            } catch {
                // 通道可能已失效：完整重连一次
                resetConnection()
                try await prepareChannel()
                try await run { [session] in try session.setLocation(latitude: coordinate.latitude, longitude: coordinate.longitude) }
            }

            let label = (name?.isEmpty == false) ? name! : Self.format(coordinate)
            simulatedCoordinate = coordinate
            simulatedName = label
            let place = SimulatedPlace(name: label, latitude: coordinate.latitude, longitude: coordinate.longitude)
            pushRecent(place)
            if let data = try? JSONEncoder().encode(place) {
                UserDefaults.standard.set(data, forKey: Keys.lastApplied)
            }
            startHeartbeat()
            toastMessage = "已将系统定位修改为「\(label)」"
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// 一键还原真实定位
    func restore() async {
        guard !isBusy else { return }
        isBusy = true
        lastError = nil
        progressMessage = "正在还原真实定位…"
        defer {
            isBusy = false
            progressMessage = nil
        }

        stopHeartbeat()
        do {
            try await startVPNIfNeeded()
            if !(await runSafe { [session] in session.hasLocationChannel }) {
                guard hasPairingFile else {
                    throw IdeviceBridgeError.plain(OnDevicePairingManager.isSupported ? "请先完成本机配对" : "请先导入设备配对文件")
                }
                try await prepareChannel()
            }
            do {
                try await run { [session] in try session.clearLocation() }
            } catch {
                resetConnection()
                try await prepareChannel()
                try await run { [session] in try session.clearLocation() }
            }
            simulatedCoordinate = nil
            simulatedName = nil
            UserDefaults.standard.removeObject(forKey: Keys.lastApplied)
            await runSafe { [session] in session.closeLocationChannel() }
            toastMessage = "已还原为真实 GPS 定位"
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// 仅检测连接与镜像状态（不修改定位）
    func checkConnection() async {
        guard !isBusy else { return }
        guard !OnDevicePairingManager.shared.phase.isRunning else {
            lastError = "请先完成或取消正在进行的配对，再检测本机连接"
            return
        }
        refreshPairingState()
        guard hasPairingFile else {
            lastError = OnDevicePairingManager.isSupported ? "请先完成本机配对" : "请先导入设备配对文件"
            return
        }
        // 即使系统显示 VPN 已连接，也要实际完成设备握手。
        let checkedSession = IdeviceDeviceSession()
        isBusy = true
        lastError = nil
        toastMessage = nil
        defer {
            queue.async { checkedSession.close() }
            isBusy = false
            progressMessage = nil
        }
        do {
            try await startVPNIfNeeded()
            try await connectTunnelIfNeeded(checkedSession)
            progressMessage = "正在检查开发者镜像…"
            imageState = .working
            let preferCryptex = DeveloperDiskImageManager.method == .cryptex
            let mounted = try await run { try checkedSession.isDeveloperImageMounted(preferCryptex: preferCryptex) }
            imageState = mounted ? .ready : .failed("未挂载，应用定位时将自动挂载")
            toastMessage = mounted ? "连接正常，开发者镜像已挂载" : "连接正常，开发者镜像尚未挂载"
        } catch {
            if imageState == .working { imageState = .failed(error.localizedDescription) }
            lastError = error.localizedDescription
        }
    }

    // MARK: - 收藏 / 最近

    func toggleFavorite(_ place: SimulatedPlace) {
        if let idx = favorites.firstIndex(where: { $0.isNear(place.coordinate) }) {
            favorites.remove(at: idx)
        } else {
            favorites.insert(place, at: 0)
        }
        Self.savePlaces(favorites, Keys.favorites)
    }

    func isFavorite(_ coordinate: CLLocationCoordinate2D) -> Bool {
        favorites.contains { $0.isNear(coordinate) }
    }

    func renameFavorite(_ place: SimulatedPlace, to name: String) {
        guard let idx = favorites.firstIndex(where: { $0.id == place.id }) else { return }
        favorites[idx].name = name
        Self.savePlaces(favorites, Keys.favorites)
    }

    func removeRecent(_ place: SimulatedPlace) {
        recents.removeAll { $0.id == place.id }
        Self.savePlaces(recents, Keys.recents)
    }

    func clearRecents() {
        recents.removeAll()
        Self.savePlaces(recents, Keys.recents)
    }

    func clearDeveloperImageCache() {
        DeveloperDiskImageManager.removeCache()
        imageState = .idle
        toastMessage = "已清除开发者镜像缓存"
    }

    // MARK: - 内部流程

    private func prepareChannel() async throws {
        try await connectTunnelIfNeeded(session)

        progressMessage = "正在检查开发者镜像…"
        imageState = .working
        let preferCryptex = DeveloperDiskImageManager.method == .cryptex
        do {
            var mounted = try await run { [session] in try session.isDeveloperImageMounted(preferCryptex: preferCryptex) }
            if !mounted {
                try await DeveloperDiskImageManager.downloadIfNeeded { message in
                    Task { @MainActor in LocationSimulationService.shared.progressMessage = message }
                }
                progressMessage = "正在挂载开发者镜像（需联网验证签名）…"
                try await run { [session] in try DeveloperDiskImageManager.mount(on: session) }
                mounted = try await run { [session] in try session.isDeveloperImageMounted(preferCryptex: preferCryptex) }
                guard mounted else { throw IdeviceBridgeError.plain("开发者镜像挂载后仍未就绪，请确认已开启开发者模式") }
            }
            imageState = .ready
        } catch {
            imageState = .failed(error.localizedDescription)
            throw error
        }

        progressMessage = "正在打开定位模拟通道…"
        try await run { [session] in try session.openLocationChannel() }
    }

    private func connectTunnelIfNeeded(_ deviceSession: IdeviceDeviceSession) async throws {
        guard canAttemptHandshake else { throw IdeviceBridgeError.plain("内置 VPN 已断开") }
        if await runSafe({ deviceSession.isConnected }) {
            tunnelState = .ready
            return
        }
        tunnelState = .working
        imageState = .idle
        resolvedEndpoint = nil
        do {
            let defaults = UserDefaults.standard
            guard let target = connectionMode.endpoint(
                host: defaults.string(forKey: Self.targetHostKey) ?? "",
                port: defaults.string(forKey: Self.manualPortKey) ?? ""
            ) else {
                throw IdeviceBridgeError.plain("RemotePairing 端口应为 1 至 65535，留空可自动发现。")
            }
            let port: UInt16
            let source: String
            if let manualPort = target.manualPort {
                port = manualPort
                source = "手动"
            } else {
                progressMessage = "正在查找本机开发者服务…"
                let discovered = await RemotePairingPortDiscovery.discover()
                port = discovered ?? RemotePairingPortDiscovery.fallbackPort
                source = discovered == nil ? "默认" : "本机发现"
            }
            guard canAttemptHandshake else { throw IdeviceBridgeError.plain("内置 VPN 已断开") }
            let external = connectionMode == .localDevVPN
            let pairingURL = LocationPairingStore.storedURL
            progressMessage = external ? "正在通过 LocalDevVPN 与设备握手…" : "正在与本机开发者服务握手…"
            try await run {
                try deviceSession.connect(pairingFileURL: pairingURL, host: target.host, port: port, usingLocalDevVPN: external)
            }
            guard canAttemptHandshake else { throw IdeviceBridgeError.plain("内置 VPN 已断开") }
            resolvedEndpoint = "\(target.host):\(port)（\(source)）"
            tunnelState = .ready
        } catch {
            tunnelState = .failed(error.localizedDescription)
            throw error
        }
    }

    private func resetConnection() {
        queue.async { [session] in session.close() }
        resolvedEndpoint = nil
        tunnelState = .idle
        imageState = .idle
    }

    private func run<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func runSafe<T>(_ work: @escaping () -> T) async -> T {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: work()) }
        }
    }

    // MARK: - 心跳保活

    private func startHeartbeat() {
        keepAlive.start()
        heartbeat?.invalidate()
        let timer = Timer(timeInterval: 5, repeats: true) { _ in
            Task { @MainActor in await LocationSimulationService.shared.heartbeatTick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        heartbeat = timer
    }

    private func stopHeartbeat() {
        heartbeat?.invalidate()
        heartbeat = nil
        keepAlive.stop()
    }

    private func heartbeatTick() async {
        guard heartbeat != nil, let coordinate = simulatedCoordinate, !isBusy, !heartbeatInFlight else { return }
        heartbeatInFlight = true
        defer { heartbeatInFlight = false }
        do {
            try await run { [session] in try session.setLocation(latitude: coordinate.latitude, longitude: coordinate.longitude) }
        } catch {
            guard heartbeat != nil, !isBusy, simulatedCoordinate != nil, canAttemptHandshake else { return }
            resetConnection()
            reconnectSimulation(at: coordinate)
        }
    }

    /// 开发者会话中断时，沿用当前坐标，不重复写入最近地点。
    private func reconnectSimulation(at coordinate: CLLocationCoordinate2D) {
        isBusy = true
        Task {
            defer {
                isBusy = false
                progressMessage = nil
            }
            do {
                try await prepareChannel()
                try await run { [session] in try session.setLocation(latitude: coordinate.latitude, longitude: coordinate.longitude) }
                startHeartbeat()
                lastError = nil
            } catch {
                stopHeartbeat()
                lastError = error.localizedDescription
            }
        }
    }

    // MARK: - 持久化

    private func pushRecent(_ place: SimulatedPlace) {
        recents.removeAll { $0.isNear(place.coordinate) }
        recents.insert(place, at: 0)
        if recents.count > 15 { recents = Array(recents.prefix(15)) }
        Self.savePlaces(recents, Keys.recents)
    }

    private static func loadPlaces(_ key: String) -> [SimulatedPlace] {
        guard let data = UserDefaults.standard.data(forKey: key),
              let list = try? JSONDecoder().decode([SimulatedPlace].self, from: data) else { return [] }
        return list
    }

    private static func savePlaces(_ list: [SimulatedPlace], _ key: String) {
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: key)
        }
    }

    static func format(_ c: CLLocationCoordinate2D) -> String {
        String(format: "%.6f, %.6f", c.latitude, c.longitude)
    }
}
