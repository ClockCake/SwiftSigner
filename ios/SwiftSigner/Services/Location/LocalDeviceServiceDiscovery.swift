import Darwin
import dnssd
import Foundation

struct LocalDeviceEndpoint {
    let address: Data
    let displayName: String
    private let host: String
    private let scope: UInt32

    // DNS-SD supplies the port in network byte order and the IPv6 zone separately.
    fileprivate init?(_ socket: UnsafePointer<sockaddr>, port: UInt16, interface: UInt32) {
        let family = Int32(socket.pointee.sa_family)
        var buffer = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        let portNumber = UInt16(bigEndian: port)
        switch family {
        case AF_INET:
            var value = UnsafeRawPointer(socket).load(as: sockaddr_in.self)
            value.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            value.sin_port = port
            guard inet_ntop(family, &value.sin_addr, &buffer, socklen_t(buffer.count)) != nil else { return nil }
            host = String(cString: buffer)
            scope = 0
            displayName = "\(host):\(portNumber)"
            address = withUnsafeBytes(of: &value) { Data($0) }
        case AF_INET6:
            var value = UnsafeRawPointer(socket).load(as: sockaddr_in6.self)
            value.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
            value.sin6_port = port
            let linkLocal = withUnsafeBytes(of: value.sin6_addr) { $0[0] == 0xfe && $0[1] & 0xc0 == 0x80 }
            if linkLocal {
                // Darwin 有时将接口编号嵌在 link-local 地址的第二个 16 位字段。
                let embedded = withUnsafeMutableBytes(of: &value.sin6_addr) { bytes -> UInt32 in
                    let index = UInt32(bytes[2]) << 8 | UInt32(bytes[3])
                    bytes[2] = 0
                    bytes[3] = 0
                    return index
                }
                // DNS-SD 的 LocalOnly 等保留值不是物理接口编号。
                let indices = [interface, value.sin6_scope_id, embedded].filter { $0 > 0 && $0 < UInt32.max - 4 }
                guard Set(indices).count <= 1 else { return nil }
                scope = indices.first ?? 0
            } else {
                scope = 0
            }
            value.sin6_scope_id = scope
            guard inet_ntop(family, &value.sin6_addr, &buffer, socklen_t(buffer.count)) != nil else { return nil }
            host = String(cString: buffer)
            let zone = scope == 0 ? "" : "%\(scope)"
            displayName = "[\(host)\(zone)]:\(portNumber)"
            address = withUnsafeBytes(of: &value) { Data($0) }
        default:
            return nil
        }
    }

    /// 连接前重新读取接口，避免使用网络切换前的地址或通过 VPN 获得的地址。
    var isLocal: Bool { matchingInterface(port: 0) != nil }

    fileprivate func matchingInterface(port: UInt16) -> Self? {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return nil }
        defer { freeifaddrs(first) }
        var next: UnsafeMutablePointer<ifaddrs>? = first
        var match: Self?
        while let entry = next {
            let item = entry.pointee
            next = item.ifa_next
            guard item.ifa_flags & UInt32(IFF_UP) != 0,
                  item.ifa_flags & UInt32(IFF_POINTOPOINT) == 0,
                  !String(cString: item.ifa_name).hasPrefix("utun"),
                  let socket = item.ifa_addr else { continue }
            let index = if_nametoindex(item.ifa_name)
            guard index != 0, let local = Self(socket, port: port, interface: index),
                  local.host == host, scope == 0 || local.scope == scope else { continue }
            // 未指定 zone 的同一 link-local 地址若出现在多个接口上，无法确定目的地。
            if let match, match.scope != local.scope { return nil }
            match = local
        }
        return match
    }
}

/// 仅查询本机 mDNSResponder 注册的服务，再核对地址。整个发现阶段不建立 TCP 连接。
final class LocalDeviceServiceDiscovery {
    private final class Service {
        var resolver: DNSServiceRef?
        var lookup: DNSServiceRef?
        var port: UInt16 = 0
        var endpoints: [String: LocalDeviceEndpoint] = [:]

        func stopLookup() {
            if let lookup { DNSServiceRefDeallocate(lookup) }
            lookup = nil
            endpoints.removeAll()
        }

        func stop() {
            stopLookup()
            if let resolver { DNSServiceRefDeallocate(resolver) }
            resolver = nil
        }
    }

    // kDNSServiceInterfaceIndexLocalOnly includes records registered on this host.
    private static let localOnly = UInt32.max
    private let queue = DispatchQueue(label: "com.swiftsigner.location.direct-discovery")
    private var browser: DNSServiceRef?
    private var services: [String: Service] = [:]
    private var resolutionError: String?
    private var continuation: CheckedContinuation<[LocalDeviceEndpoint], Error>?
    private var context: UnsafeMutableRawPointer { Unmanaged.passUnretained(self).toOpaque() }

    static func discover() async throws -> [LocalDeviceEndpoint] {
        let worker = LocalDeviceServiceDiscovery()
        return try await withCheckedThrowingContinuation { continuation in
            worker.queue.async {
                worker.continuation = continuation
                worker.start()
            }
        }
    }

    private func start() {
        let status = DNSServiceBrowse(&browser, 0, Self.localOnly, "_remotepairing._tcp", "local.", {
            _, flags, _, error, name, type, domain, context in
            guard let context else { return }
            let worker = Unmanaged<LocalDeviceServiceDiscovery>.fromOpaque(context).takeUnretainedValue()
            guard error == 0 else { worker.finish(error: worker.message(for: error)); return }
            guard let name, let type, let domain else { return }
            let key = String(cString: name)
            if flags & UInt32(kDNSServiceFlagsAdd) == 0 {
                worker.services.removeValue(forKey: key)?.stop()
            } else if worker.services[key] == nil {
                worker.resolve(name: key, type: String(cString: type), domain: String(cString: domain))
            }
        }, context)
        guard status == 0, let browser else { finish(error: message(for: status)); return }
        let scheduled = DNSServiceSetDispatchQueue(browser, queue)
        guard scheduled == 0 else { finish(error: message(for: scheduled)); return }

        // Keep the callback context alive while collecting all IPv4 and IPv6 answers.
        queue.asyncAfter(deadline: .now() + 5) { self.finish() }
    }

    private func resolve(name: String, type: String, domain: String) {
        let service = Service()
        services[name] = service
        let status = DNSServiceResolve(&service.resolver, 0, Self.localOnly, name, type, domain, {
            ref, _, _, error, _, host, port, _, _, context in
            guard let context, let ref else { return }
            let worker = Unmanaged<LocalDeviceServiceDiscovery>.fromOpaque(context).takeUnretainedValue()
            guard let service = worker.services.values.first(where: { $0.resolver == ref }) else { return }
            service.stopLookup()
            guard worker.accept(error), let host, port != 0 else { return }
            service.port = port
            worker.lookup(host: String(cString: host), service: service)
        }, context)
        if accept(status), let resolver = service.resolver {
            _ = accept(DNSServiceSetDispatchQueue(resolver, queue))
        }
    }

    private func lookup(host: String, service: Service) {
        let protocols = UInt32(kDNSServiceProtocol_IPv4) | UInt32(kDNSServiceProtocol_IPv6)
        let status = DNSServiceGetAddrInfo(&service.lookup, 0, Self.localOnly, protocols, host, {
            ref, flags, interface, error, _, socket, _, context in
            guard let context, let ref else { return }
            let worker = Unmanaged<LocalDeviceServiceDiscovery>.fromOpaque(context).takeUnretainedValue()
            // One address family can be absent while the other has a usable answer.
            guard error != kDNSServiceErr_NoSuchRecord, worker.accept(error), let socket,
                  let service = worker.services.values.first(where: { $0.lookup == ref }),
                  let advertised = LocalDeviceEndpoint(socket, port: service.port, interface: interface),
                  let endpoint = advertised.matchingInterface(port: service.port) else { return }
            if flags & UInt32(kDNSServiceFlagsAdd) == 0 {
                service.endpoints.removeValue(forKey: endpoint.displayName)
            } else {
                service.endpoints[endpoint.displayName] = endpoint
            }
        }, context)
        if accept(status), let lookup = service.lookup {
            _ = accept(DNSServiceSetDispatchQueue(lookup, queue))
        }
    }

    private func message(for error: DNSServiceErrorType) -> String {
        if error == kDNSServiceErr_PolicyDenied || error == kDNSServiceErr_NoAuth {
            return "系统拒绝 Bonjour 查询，请在「设置 → 隐私与安全性 → 本地网络」允许翎签访问后重试。"
        }
        return "Bonjour 查询失败（DNS-SD \(error)）。"
    }

    private func accept(_ error: DNSServiceErrorType) -> Bool {
        if error == 0 { return true }
        resolutionError = message(for: error)
        return false
    }

    private func finish(error: String? = nil) {
        guard let continuation else { return }
        self.continuation = nil
        var endpoints: [String: LocalDeviceEndpoint] = [:]
        for service in services.values {
            endpoints.merge(service.endpoints) { first, _ in first }
            service.stop()
        }
        if let browser { DNSServiceRefDeallocate(browser) }
        browser = nil
        let local = endpoints.values.filter(\.isLocal).sorted { $0.displayName < $1.displayName }
        if error == nil, !local.isEmpty {
            continuation.resume(returning: local)
        } else {
            let reason = services.isEmpty
                ? "5 秒内未发现本机公布的 RemotePairing 服务。请确认开发者模式与本地网络权限，然后重试。"
                : "发现了服务，但 5 秒内没有解析到属于本机的活动接口地址。"
            continuation.resume(throwing: IdeviceBridgeError.plain(error ?? resolutionError ?? reason))
        }
    }
}
