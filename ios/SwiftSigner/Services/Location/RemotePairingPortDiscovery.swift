import Foundation
import Network

/// 通过 Bonjour 发现本机 RemotePairing 服务端口（`_remotepairing._tcp`），优先选择回环接口上的服务
final class RemotePairingPortDiscovery {
    static let fallbackPort: UInt16 = 49152

    private let queue = DispatchQueue(label: "com.swiftsigner.location.rp-discovery")
    private let done = DispatchSemaphore(value: 0)
    private var browser: NWBrowser?
    private var probe: NWConnection?
    private var probingLoopback = false
    private var port: UInt16?
    private var finished = false

    /// 同步发现端口（阻塞调用线程，请勿在主线程调用）
    static func discover(timeout: TimeInterval = 5) -> (port: UInt16, discovered: Bool) {
        let worker = RemotePairingPortDiscovery()
        worker.queue.async { worker.start() }
        _ = worker.done.wait(timeout: .now() + timeout)
        return worker.queue.sync {
            worker.finish()
            if let port = worker.port {
                return (port, true)
            }
            return (fallbackPort, false)
        }
    }

    private func start() {
        let params = NWParameters.tcp
        params.includePeerToPeer = true
        let browser = NWBrowser(for: .bonjour(type: "_remotepairing._tcp", domain: "local."), using: params)
        self.browser = browser

        browser.browseResultsChangedHandler = { [weak self] results, _ in
            guard let self, !self.finished else { return }
            let services = results.filter {
                if case .service = $0.endpoint { return true }
                return false
            }
            let loopback = services.first { $0.interfaces.contains { $0.type == .loopback || $0.name.hasPrefix("lo") } }
            guard let chosen = loopback ?? services.first else { return }
            let isLoopback = loopback != nil
            // 已在探测回环服务时不再切换；已探测非回环服务时，若发现回环服务则切换
            if self.probe != nil && (self.probingLoopback || !isLoopback) { return }
            self.probeService(chosen.endpoint, params: params, isLoopback: isLoopback)
        }
        browser.stateUpdateHandler = { [weak self] state in
            if case .failed = state { self?.finish() }
        }
        browser.start(queue: queue)
    }

    private func probeService(_ endpoint: NWEndpoint, params: NWParameters, isLoopback: Bool) {
        probe?.cancel()
        probingLoopback = isLoopback
        let connection = NWConnection(to: endpoint, using: params)
        probe = connection

        let capture: () -> Void = { [weak self, weak connection] in
            guard let self, let connection, self.probe === connection, !self.finished else { return }
            if case .hostPort(_, let p) = connection.currentPath?.remoteEndpoint, p.rawValue != 0 {
                self.port = p.rawValue
                self.finish()
            }
        }
        connection.pathUpdateHandler = { path in
            if path.status == .satisfied { capture() }
        }
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready, .waiting:
                capture()
            case .failed:
                self?.finish()
            default:
                break
            }
        }
        connection.start(queue: queue)
    }

    private func finish() {
        guard !finished else { return }
        finished = true
        browser?.cancel()
        probe?.cancel()
        done.signal()
    }
}
