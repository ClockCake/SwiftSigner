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

    enum ConnectionMode: String {
        case localDevVPN
        case direct
    }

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
    @Published private(set) var connectionMode: ConnectionMode
    @Published private(set) var discoveryState: StepState = .idle
    @Published private(set) var discoveredEndpointsText: String?

    var simulationInterrupted: Bool {
        simulatedCoordinate != nil && heartbeat == nil && !isBusy
    }

    @Published private(set) var recents: [SimulatedPlace] = []
    @Published private(set) var favorites: [SimulatedPlace] = []

    /// 地图选点坐标纠偏：中国大陆 Apple 地图使用 GCJ-02，开启后自动换算为 WGS-84 再写入系统
    static let mapCorrectionKey = "location.mapGCJCorrection"
    /// 设备回环地址（LocalDevVPN 默认 10.7.0.1）
    static let targetHostKey = "location.targetHost"
    /// 手动指定 RemotePairing 端口（留空自动发现）
    static let manualPortKey = "location.manualPort"
    static let defaultHost = "10.7.0.1"

    private var targetHost: String {
        let raw = (UserDefaults.standard.string(forKey: Self.targetHostKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return raw.isEmpty ? Self.defaultHost : raw
    }

    private var manualPort: UInt16? {
        let raw = (UserDefaults.standard.string(forKey: Self.manualPortKey) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard let port = UInt16(raw), port != 0 else { return nil }
        return port
    }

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
    private let keepAlive = LocationKeepAlive()
    private var heartbeat: Timer?
    private var heartbeatInFlight = false

    private init() {
        let savedMode = UserDefaults.standard.string(forKey: Keys.connectionMode)
        connectionMode = savedMode.flatMap(ConnectionMode.init(rawValue:)) ?? .localDevVPN
        recents = Self.loadPlaces(Keys.recents)
        favorites = Self.loadPlaces(Keys.favorites)
        refreshPairingState()
    }

    func setConnectionMode(_ mode: ConnectionMode) {
        guard mode != connectionMode, !isBusy, !OnDevicePairingManager.shared.phase.isRunning else { return }
        connectionMode = mode
        UserDefaults.standard.set(mode.rawValue, forKey: Keys.connectionMode)
        lastError = nil
        toastMessage = nil
        stopHeartbeat()
        resetConnection()
        if let coordinate = simulatedCoordinate {
            reconnectSimulation(at: coordinate)
        }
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
        guard hasPairingFile || connectionMode == .direct else {
            lastError = OnDevicePairingManager.isSupported ? "请先完成本机配对" : "请先导入设备配对文件"
            return
        }
        // 直连检测每次都重新发现并握手，避免沿用之前的连接造成误判。
        let checkedSession = connectionMode == .direct ? IdeviceDeviceSession() : session
        isBusy = true
        lastError = nil
        toastMessage = nil
        defer {
            if checkedSession !== session { queue.async { checkedSession.close() } }
            isBusy = false
            progressMessage = nil
        }
        do {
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
        if await runSafe({ deviceSession.isConnected }) {
            tunnelState = .ready
            return
        }
        if connectionMode == .direct {
            try await connectDirectly(deviceSession)
            return
        }
        progressMessage = "正在连接设备隧道…"
        tunnelState = .working
        let host = targetHost
        let manual = manualPort
        let pairingURL = LocationPairingStore.storedURL
        do {
            let endpoint = try await run { () throws -> String in
                let port: UInt16
                let source: String
                if let manual {
                    port = manual
                    source = "手动"
                } else {
                    let result = RemotePairingPortDiscovery.discover()
                    port = result.port
                    source = result.discovered ? "自动发现" : "默认"
                }
                try deviceSession.connect(pairingFileURL: pairingURL, host: host, port: port)
                return "\(host):\(port)（\(source)）"
            }
            resolvedEndpoint = endpoint
            tunnelState = .ready
        } catch {
            tunnelState = .failed(error.localizedDescription)
            throw error
        }
    }

    private func connectDirectly(_ deviceSession: IdeviceDeviceSession) async throws {
        discoveryState = .working
        discoveredEndpointsText = nil
        resolvedEndpoint = nil
        tunnelState = .idle
        imageState = .idle
        progressMessage = "正在发现本机开发者服务…"
        let endpoints: [LocalDeviceEndpoint]
        do {
            endpoints = try await LocalDeviceServiceDiscovery.discover()
        } catch {
            discoveryState = .failed(error.localizedDescription)
            throw error
        }
        discoveredEndpointsText = endpoints.map(\.displayName).joined(separator: "、")
        discoveryState = .ready
        guard hasPairingFile else {
            throw IdeviceBridgeError.plain("已发现本机服务，请先完成配对或导入本机配对文件再检测握手")
        }

        let pairingURL = LocationPairingStore.storedURL
        tunnelState = .working
        var failures: [String] = []
        for endpoint in endpoints {
            progressMessage = "正在与 \(endpoint.displayName) 握手…"
            do {
                try await run { try deviceSession.connect(pairingFileURL: pairingURL, endpoint: endpoint) }
                resolvedEndpoint = endpoint.displayName
                tunnelState = .ready
                return
            } catch {
                failures.append("\(endpoint.displayName) · \(error.localizedDescription)")
            }
        }
        let error = IdeviceBridgeError.plain("未能直连本机开发者服务", failures.joined(separator: "\n"))
        tunnelState = .failed(error.localizedDescription)
        throw error
    }

    private func resetConnection() {
        queue.async { [session] in session.close() }
        discoveryState = .idle
        discoveredEndpointsText = nil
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
        let mode = connectionMode
        heartbeatInFlight = true
        defer { heartbeatInFlight = false }
        do {
            try await run { [session] in try session.setLocation(latitude: coordinate.latitude, longitude: coordinate.longitude) }
        } catch {
            guard !isBusy, simulatedCoordinate != nil, connectionMode == mode else { return }
            resetConnection()
            reconnectSimulation(at: coordinate)
        }
    }

    /// 切换连接方式或心跳中断时，沿用当前坐标，不重复写入最近地点。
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
                if connectionMode == .direct { stopHeartbeat() }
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
