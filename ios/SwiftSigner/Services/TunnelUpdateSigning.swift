import Foundation
import ZIPFoundation

/// 母包把 VPN 放在 Payload 外。只为已安装该扩展的用户恢复并重签，普通更新依旧仅打包 Payload。
struct TunnelUpdateSigning {
    let provisionURL: URL
    private let extensionURL: URL

    static func prepareIfInstalled(
        update: AppBundleMetadata, workDir: URL, bundleID: String,
        profile: ProvisionInfo, mainProvisionURL: URL, p12URL: URL, password: String
    ) throws -> TunnelUpdateSigning? {
        let files = FileManager.default
        let name = "PlumeTunnel.appex"
        let plugins = update.appBundleURL.appendingPathComponent("PlugIns", isDirectory: true)
        let destination = plugins.appendingPathComponent(name, isDirectory: true)
        guard !files.fileExists(atPath: destination.path) else { throw SigningServiceError.invalidTunnelPackage }
        guard let installed = Bundle.main.builtInPlugInsURL?.appendingPathComponent(name),
              files.fileExists(atPath: installed.path) else { return nil }

        // 通配符模式始终复用本次选中的原始描述文件，允许续期后替换旧授权。
        let provisionURL: URL
        let extensionProfile: ProvisionInfo?
        if profile.isWildcard {
            provisionURL = mainProvisionURL
            extensionProfile = nil
        } else {
            provisionURL = installed.appendingPathComponent("embedded.mobileprovision")
            guard let embedded = try? ProvisionParser.parse(data: Data(contentsOf: provisionURL)) else {
                throw SigningServiceError.missingTunnelProvision
            }
            extensionProfile = embedded
        }
        let signer = try ZSignBridge.inspectP12Data(Data(contentsOf: p12URL), password: password)
        let now = Date()
        guard signer.notBefore <= now, now < signer.notAfter else { throw SigningServiceError.certificateExpired }
        try profile.validateTunnelUpdate(
            extensionProfile: extensionProfile, bundleID: bundleID, certificateDER: signer.certificateDER, now: now
        )

        // 在 Payload 外解压，只移动匹配的扩展目录。zsign 会同步替换主包和扩展的 Bundle ID。
        let staging = workDir.appendingPathComponent("TunnelStage", isDirectory: true)
        let unpacked = staging.appendingPathComponent(name, isDirectory: true)
        do {
            try files.unzipItem(at: workDir.appendingPathComponent("PlumeTunnel.zip"), to: staging)
            try validateExtension(at: unpacked, matching: update)
            try files.createDirectory(at: plugins, withIntermediateDirectories: true)
            try files.moveItem(at: unpacked, to: destination)
        } catch {
            throw SigningServiceError.invalidTunnelPackage
        }
        return TunnelUpdateSigning(provisionURL: provisionURL, extensionURL: destination)
    }

    func validateSignedUpdate(_ update: AppBundleMetadata, mainProvisionURL: URL) throws {
        try Self.validateExtension(at: extensionURL, matching: update)
        // 两个 Bundle 均须嵌入对应的原始描述文件，通配符模式下两者内容相同。
        for (bundle, profile) in [(update.appBundleURL, mainProvisionURL), (extensionURL, provisionURL)] {
            let embedded = bundle.appendingPathComponent("embedded.mobileprovision")
            guard FileManager.default.contentsEqual(atPath: embedded.path, andPath: profile.path) else {
                throw SigningServiceError.invalidTunnelPackage
            }
        }
    }

    private static func validateExtension(at url: URL, matching app: AppBundleMetadata) throws {
        let data = try Data(contentsOf: url.appendingPathComponent("Info.plist"))
        guard let info = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              info["CFBundleIdentifier"] as? String == app.bundleID + ".PlumeTunnel",
              info["CFBundleShortVersionString"] as? String == app.shortVersion,
              info["CFBundleVersion"] as? String == app.buildVersion,
              info["CFBundleExecutable"] as? String == "PlumeTunnel",
              let settings = info["NSExtension"] as? [String: Any],
              settings["NSExtensionPointIdentifier"] as? String == "com.apple.networkextension.packet-tunnel" else {
            throw SigningServiceError.invalidTunnelPackage
        }
    }
}
