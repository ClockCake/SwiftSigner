import Foundation

/// 签名流水线阶段状态
enum SigningStage: String, Sendable {
    case preparing = "准备签名工作区..."
    case extracting = "正在解压 IPA 安装包..."
    case customizing = "正在预检并定制应用配置..."
    case signing = "正在执行 zsign 核心重签名..."
    case packaging = "正在重新压缩生成 IPA..."
    case completed = "签名已完成"
}

/// 签名任务参数配置
struct SignJobOptions {
    /// 待签名的 IPA 文件本地路径
    let inputIPAURL: URL
    /// 使用的证书配置
    let certificate: CertificateProfile
    /// 从 Keychain 读取的 P12 密码
    let p12Password: String
    /// 可选：自定义修改后的应用名称
    let customAppName: String?
    /// 可选：自定义修改后的 Bundle ID
    let customBundleID: String?
    /// 可选：自定义修改后的版本号（CFBundleShortVersionString / CFBundleVersion）
    let customVersion: String?
    /// 可选：注入的 .dylib 本地路径
    let injectDylibURL: URL?
    /// 是否移除 Watch 应用目录（避免个人/企业描述文件 Entitlements 冲突）
    let removeWatchApp: Bool
    /// 是否移除 PlugIns / App Extensions 插件目录
    let removeExtensions: Bool
    /// 是否强制开启应用文件共享（UIFileSharingEnabled）
    let enableFileSharing: Bool
    /// 关联的源导入 IPA 记录 ID（可选）
    let sourceImportedID: UUID?
}

/// 签名业务错误定义
enum SigningServiceError: LocalizedError {
    case certificateExpired
    case missingCredentialFiles
    case incompatibleUpdateProfile
    case unexpectedUpdateVersion(expected: String, actual: String)
    case changedUpdateMetadata
    case missingTunnelProvision
    case invalidTunnelPackage

    var errorDescription: String? {
        switch self {
        case .certificateExpired:
            return "当前所选证书或描述文件已过期，请更换有效证书后再执行签名。"
        case .missingCredentialFiles:
            return "本地证书或描述文件缺失，请重新导入证书。"
        case .incompatibleUpdateProfile:
            return "当前证书的描述文件与已安装的翎签不匹配。请切换到原签名团队、App ID 前缀和包名匹配的证书。"
        case .unexpectedUpdateVersion(let expected, let actual):
            return "更新包版本不符。目标为 v\(expected)，下载的 IPA 为 v\(actual)，已停止安装。"
        case .changedUpdateMetadata:
            return "重签后的包名、版本号或构建号与更新目标不符，已停止安装。"
        case .missingTunnelProvision:
            return "无法读取已安装的内置 VPN 描述文件。请在安装网页使用主包和扩展的描述文件覆盖安装。"
        case .invalidTunnelPackage:
            return "更新包缺少匹配的内置 VPN 扩展或签名不符，已停止更新以保留现有 VPN。"
        }
    }
}

/// IPA 完整重签名流水线服务：解压 -> 预检定制 -> zsign 重签 -> 流式打包
final class SigningService {
    private let packager = IPAPackager()

    /// 执行 IPA 重签名并实时回调阶段进度
    func signIPA(
        options: SignJobOptions,
        p12URL: URL,
        provisionURL: URL,
        outputDirectory: URL,
        selfUpdateVersion: String? = nil,
        progressHandler: (@Sendable (SigningStage, Double) -> Void)? = nil
    ) async throws -> SignedIPARecord {
        guard options.certificate.status != .expired else {
            throw SigningServiceError.certificateExpired
        }
        guard
            FileManager.default.fileExists(atPath: p12URL.path),
            FileManager.default.fileExists(atPath: provisionURL.path)
        else {
            throw SigningServiceError.missingCredentialFiles
        }

        // 将耗时的磁盘 I/O 与 C++ 密码学运算放到后台线程执行，避免阻塞主线程 UI
        return try await Task.detached(priority: .userInitiated) { [packager] in
            let fileManager = FileManager.default
            let jobID = UUID().uuidString
            let workDir = fileManager.temporaryDirectory.appendingPathComponent("sign_\(jobID)", isDirectory: true)
            defer {
                try? fileManager.removeItem(at: workDir)
            }

            progressHandler?(.preparing, 0.05)

            // 若指定了注入 dylib，先拷贝至工作目录以确保沙盒可读
            var stagedDylibPath: String?
            if let dylibURL = options.injectDylibURL {
                let dylibStageDir = workDir.appendingPathComponent("dylib_stage", isDirectory: true)
                try fileManager.createDirectory(at: dylibStageDir, withIntermediateDirectories: true)
                let targetDylibURL = dylibStageDir.appendingPathComponent(dylibURL.lastPathComponent)
                try fileManager.copyItem(at: dylibURL, to: targetDylibURL)
                stagedDylibPath = targetDylibURL.path
            }

            // 1. 解压 IPA
            progressHandler?(.extracting, 0.20)
            let appBundleURL = try packager.extractIPA(at: options.inputIPAURL, to: workDir)

            // 2. 预检原始 Info.plist 并计算生效配置
            progressHandler?(.customizing, 0.40)
            let originalMeta = try packager.inspectAppBundle(at: appBundleURL, requireVersionInfo: selfUpdateVersion != nil)
            var entitlementsPath: String?
            var tunnel: TunnelUpdateSigning?
            if let selfUpdateVersion {
                guard originalMeta.shortVersion == selfUpdateVersion else {
                    throw SigningServiceError.unexpectedUpdateVersion(expected: selfUpdateVersion, actual: originalMeta.shortVersion)
                }
                guard let bundleID = options.customBundleID, !bundleID.isEmpty else {
                    throw SigningServiceError.changedUpdateMetadata
                }
                let profile = try ProvisionParser.parse(data: Data(contentsOf: provisionURL))
                entitlementsPath = try Self.prepareUpdateEntitlements(profile: profile, bundleID: bundleID, workDir: workDir)
                tunnel = try TunnelUpdateSigning.prepareIfInstalled(
                    update: originalMeta, workDir: workDir, bundleID: bundleID,
                    profile: profile, p12URL: p12URL, password: options.p12Password
                )
            }

            let trimmedName = options.customAppName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedBundleID = options.customBundleID?.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedVersion = options.customVersion?.trimmingCharacters(in: .whitespacesAndNewlines)

            // 若描述文件为显式 App ID（非通配符）且用户未手动指定 Bundle ID，自动对齐至描述文件显式 Bundle ID
            let effectiveBundleID: String?
            if let trimmedBundleID, !trimmedBundleID.isEmpty {
                effectiveBundleID = trimmedBundleID
            } else if let explicitID = options.certificate.explicitBundleID, !explicitID.isEmpty {
                effectiveBundleID = explicitID
            } else {
                effectiveBundleID = nil
            }

            let effectiveName = (trimmedName?.isEmpty == false) ? trimmedName : nil
            let effectiveVersion = (trimmedVersion?.isEmpty == false) ? trimmedVersion : nil

            // 若用户自定义了 CFBundleShortVersionString，同步写入 Info.plist 确保内外版本号一致
            if let effectiveVersion {
                Self.updateShortVersionString(effectiveVersion, in: appBundleURL)
            }

            // 3. 调用 ZSignBridge 执行全量 Mach-O / Framework / Extension 重签名
            progressHandler?(.signing, 0.65)
            try ZSignBridge.signApp(
                atPath: appBundleURL.path,
                p12Path: p12URL.path,
                p12Password: options.p12Password,
                provisionPath: provisionURL.path,
                bundleID: effectiveBundleID,
                bundleName: effectiveName,
                bundleVersion: effectiveVersion,
                dylibPath: stagedDylibPath,
                removeWatchApp: options.removeWatchApp,
                removeExtensions: options.removeExtensions,
                enableFileSharing: options.enableFileSharing,
                weakInject: true,
                entitlementsPath: entitlementsPath,
                extensionProvisionPath: tunnel?.provisionURL.path
            )

            // 重新读取签名后的 Info.plist，确保记录与 manifest.plist 完全对齐
            let finalMeta = try packager.inspectAppBundle(at: appBundleURL, requireVersionInfo: selfUpdateVersion != nil)
            if let selfUpdateVersion {
                guard finalMeta.bundleID == options.customBundleID,
                      finalMeta.shortVersion == selfUpdateVersion,
                      finalMeta.buildVersion == originalMeta.buildVersion else {
                    throw SigningServiceError.changedUpdateMetadata
                }
                try tunnel?.validateSignedUpdate(finalMeta, mainProvisionURL: provisionURL)
            }
            let resolvedAppName = effectiveName ?? finalMeta.appName
            let resolvedBundleID = effectiveBundleID ?? finalMeta.bundleID
            let resolvedVersion = effectiveVersion ?? finalMeta.shortVersion

            // 4. 重新压缩打包为新的 .ipa
            progressHandler?(.packaging, 0.85)
            try fileManager.createDirectory(at: outputDirectory, withIntermediateDirectories: true)
            let safeBundle = resolvedBundleID.replacingOccurrences(of: "[^A-Za-z0-9._-]", with: "_", options: .regularExpression)
            let outputFileName = "signed_\(safeBundle)_\(Int(Date().timeIntervalSince1970)).ipa"
            let outputURL = outputDirectory.appendingPathComponent(outputFileName)

            try packager.packagePayload(in: workDir, to: outputURL)

            let attrs = try? fileManager.attributesOfItem(atPath: outputURL.path)
            let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0

            progressHandler?(.completed, 1.0)

            return SignedIPARecord(
                id: UUID(),
                appName: resolvedAppName,
                bundleID: resolvedBundleID,
                version: resolvedVersion,
                buildVersion: finalMeta.buildVersion,
                ipaFileName: outputFileName,
                fileSize: fileSize,
                certificateName: options.certificate.name,
                signedAt: Date(),
                sourceImportedID: options.sourceImportedID
            )
        }.value
    }

    /// 与 Web 首装保持一致，通配符描述文件要展开成当前应用的具体 App ID。
    private static func prepareUpdateEntitlements(profile: ProvisionInfo, bundleID: String, workDir: URL) throws -> String? {
        if let embedded = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision") {
            let installed = try ProvisionParser.parse(data: Data(contentsOf: embedded))
            guard installed.teamID == profile.teamID, installed.appIDPrefix == profile.appIDPrefix else {
                throw SigningServiceError.incompatibleUpdateProfile
            }
        }
        let appID = "\(profile.appIDPrefix).\(bundleID)"
        if !profile.isWildcard {
            guard profile.applicationIdentifier == appID else {
                throw SigningServiceError.incompatibleUpdateProfile
            }
            return nil
        }
        guard !profile.appIDPrefix.isEmpty, profile.entitlements["application-identifier"] != nil,
              appID.hasPrefix(profile.applicationIdentifier.dropLast()) else {
            throw SigningServiceError.incompatibleUpdateProfile
        }
        var entitlements = profile.entitlements
        entitlements["application-identifier"] = appID
        if let groups = entitlements["keychain-access-groups"] as? [String] {
            var resolved: [String] = []
            for group in groups {
                let identifier: String
                if group.hasSuffix("*") {
                    guard appID.hasPrefix(group.dropLast()) else { continue }
                    identifier = appID
                } else {
                    identifier = group
                }
                if !resolved.contains(identifier) { resolved.append(identifier) }
            }
            entitlements["keychain-access-groups"] = resolved
        }
        let url = workDir.appendingPathComponent("update-entitlements.plist")
        let data = try PropertyListSerialization.data(fromPropertyList: entitlements, format: .xml, options: 0)
        try data.write(to: url)
        return url.path
    }

    /// 同步更新 Info.plist 中的 CFBundleShortVersionString
    private static func updateShortVersionString(_ version: String, in appBundleURL: URL) {
        let infoURL = appBundleURL.appendingPathComponent("Info.plist")
        guard
            let data = try? Data(contentsOf: infoURL),
            var plist = (try? PropertyListSerialization.propertyList(from: data, options: [.mutableContainersAndLeaves], format: nil)) as? [String: Any]
        else {
            return
        }
        plist["CFBundleShortVersionString"] = version
        plist["CFBundleVersion"] = version
        if let outData = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
            try? outData.write(to: infoURL)
        }
    }
}
