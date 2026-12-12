import dnssd
import Foundation

/// 只读取本机注册的 RemotePairing SRV 端口，不连接 Bonjour 返回的地址。
final class RemotePairingPortDiscovery {
    static let fallbackPort: UInt16 = 49152
    private static let localOnly = UInt32.max // kDNSServiceInterfaceIndexLocalOnly
    private let queue = DispatchQueue(label: "com.swiftsigner.location.rp-discovery")
    private var browser: DNSServiceRef?
    private var resolver: DNSServiceRef?
    private var completion: CheckedContinuation<UInt16?, Never>?

    static func discover() async -> UInt16? {
        let worker = RemotePairingPortDiscovery()
        return await withCheckedContinuation { continuation in
            worker.queue.async {
                worker.completion = continuation
                worker.start()
            }
        }
    }

    private func start() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        let status = DNSServiceBrowse(&browser, 0, Self.localOnly, "_remotepairing._tcp", "local.", {
            _, flags, _, error, name, type, domain, context in
            guard let context else { return }
            let worker = Unmanaged<RemotePairingPortDiscovery>.fromOpaque(context).takeUnretainedValue()
            guard error == 0 else { worker.finish(nil); return }
            guard flags & UInt32(kDNSServiceFlagsAdd) != 0, worker.resolver == nil,
                  let name, let type, let domain else { return }
            worker.resolve(name: name, type: type, domain: domain)
        }, context)
        guard status == 0, let browser, DNSServiceSetDispatchQueue(browser, queue) == 0 else {
            finish(nil)
            return
        }
        // 保持回调上下文存活；服务未公布时用系统常用端口。
        queue.asyncAfter(deadline: .now() + 2) { self.finish(nil) }
    }

    private func resolve(name: UnsafePointer<CChar>, type: UnsafePointer<CChar>, domain: UnsafePointer<CChar>) {
        let context = Unmanaged.passUnretained(self).toOpaque()
        let status = DNSServiceResolve(&resolver, 0, Self.localOnly, name, type, domain, {
            _, _, _, error, _, _, port, _, _, context in
            guard let context else { return }
            let worker = Unmanaged<RemotePairingPortDiscovery>.fromOpaque(context).takeUnretainedValue()
            worker.finish(error == 0 && port != 0 ? UInt16(bigEndian: port) : nil)
        }, context)
        guard status == 0, let resolver, DNSServiceSetDispatchQueue(resolver, queue) == 0 else {
            finish(nil)
            return
        }
    }

    private func finish(_ port: UInt16?) {
        guard let completion else { return }
        self.completion = nil
        if let resolver { DNSServiceRefDeallocate(resolver) }
        if let browser { DNSServiceRefDeallocate(browser) }
        completion.resume(returning: port)
    }
}
