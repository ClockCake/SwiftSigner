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

    var errorDescription: String? {
        switch self {
        case .certificateExpired:
            return "当前所选证书或描述文件已过期，请更换有效证书后再执行签名。"
        case .missingCredentialFiles:
            return "本地证书或描述文件缺失，请重新导入证书。"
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
            let originalMeta = try packager.inspectAppBundle(at: appBundleURL)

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
                weakInject: true
            )

            // 重新读取签名后的 Info.plist，确保记录与 manifest.plist 完全对齐
            let finalMeta = (try? packager.inspectAppBundle(at: appBundleURL)) ?? originalMeta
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
                ipaFileName: outputFileName,
                fileSize: fileSize,
                certificateName: options.certificate.name,
                signedAt: Date(),
                sourceImportedID: options.sourceImportedID
            )
        }.value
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
