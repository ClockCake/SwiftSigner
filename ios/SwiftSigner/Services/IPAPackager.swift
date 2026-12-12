import Foundation
import ZIPFoundation

/// 解包后的 .app Bundle 元数据信息
struct AppBundleMetadata {
    let appBundleURL: URL
    let appName: String
    let bundleID: String
    let shortVersion: String
    let buildVersion: String
    let hasWatchApp: Bool
    let hasPlugIns: Bool
}

/// IPA 解压与打包异常定义
enum IPAPackagerError: LocalizedError {
    case fileNotFound
    case missingPayloadOrApp
    case invalidInfoPlist
    case packageFailed(String)

    var errorDescription: String? {
        switch self {
        case .fileNotFound:
            return "未找到待处理的 IPA 安装包文件。"
        case .missingPayloadOrApp:
            return "IPA 结构不合法：未找到 Payload/*.app 应用目录。"
        case .invalidInfoPlist:
            return "无法解析应用内部的 Info.plist 元数据。"
        case .packageFailed(let detail):
            return "IPA 压缩打包失败：\(detail)"
        }
    }
}

/// 基于 ZIPFoundation 的流式 IPA 解压、应用预检与重打包服务（避免大体积 IPA 引发内存峰值）
final class IPAPackager {
    private let fileManager = FileManager.default

    /// 流式解压 IPA 至工作目录，并定位其中的 Payload/*.app 路径
    func extractIPA(at ipaURL: URL, to workDirectory: URL) throws -> URL {
        guard fileManager.fileExists(atPath: ipaURL.path) else {
            throw IPAPackagerError.fileNotFound
        }

        if fileManager.fileExists(atPath: workDirectory.path) {
            try? fileManager.removeItem(at: workDirectory)
        }
        try fileManager.createDirectory(at: workDirectory, withIntermediateDirectories: true)

        try fileManager.unzipItem(at: ipaURL, to: workDirectory)

        let payloadURL = workDirectory.appendingPathComponent("Payload", isDirectory: true)
        guard fileManager.fileExists(atPath: payloadURL.path) else {
            throw IPAPackagerError.missingPayloadOrApp
        }

        let contents = try fileManager.contentsOfDirectory(
            at: payloadURL,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        )

        guard let appURL = contents.first(where: { $0.pathExtension.lowercased() == "app" }) else {
            throw IPAPackagerError.missingPayloadOrApp
        }

        return appURL
    }

    /// 读取 .app 目录中的 Info.plist 与子组件状态
    func inspectAppBundle(at appBundleURL: URL, requireVersionInfo: Bool = false) throws -> AppBundleMetadata {
        let infoPlistURL = appBundleURL.appendingPathComponent("Info.plist")
        let plistData = try Data(contentsOf: infoPlistURL)

        guard
            let dict = try PropertyListSerialization.propertyList(
                from: plistData,
                options: [],
                format: nil
            ) as? [String: Any]
        else {
            throw IPAPackagerError.invalidInfoPlist
        }

        let displayName = (dict["CFBundleDisplayName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let bundleName = (dict["CFBundleName"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName: String
        if let displayName, !displayName.isEmpty {
            resolvedName = displayName
        } else if let bundleName, !bundleName.isEmpty {
            resolvedName = bundleName
        } else {
            resolvedName = appBundleURL.deletingPathExtension().lastPathComponent
        }

        let bundleID = dict["CFBundleIdentifier"] as? String
        let shortVersion = dict["CFBundleShortVersionString"] as? String
        let buildVersion = dict["CFBundleVersion"] as? String
        if requireVersionInfo, [bundleID, shortVersion, buildVersion].contains(where: { $0?.isEmpty != false }) {
            throw IPAPackagerError.invalidInfoPlist
        }

        let watchDir = appBundleURL.appendingPathComponent("Watch", isDirectory: true)
        let plugInsDir = appBundleURL.appendingPathComponent("PlugIns", isDirectory: true)
        let extensionsDir = appBundleURL.appendingPathComponent("Extensions", isDirectory: true)

        let hasWatch = fileManager.fileExists(atPath: watchDir.path)
        let hasPlugIns = fileManager.fileExists(atPath: plugInsDir.path) || fileManager.fileExists(atPath: extensionsDir.path)

        return AppBundleMetadata(
            appBundleURL: appBundleURL,
            appName: resolvedName,
            bundleID: bundleID ?? "com.unknown.app",
            shortVersion: shortVersion ?? buildVersion ?? "1.0.0",
            buildVersion: buildVersion ?? shortVersion ?? "1.0.0",
            hasWatchApp: hasWatch,
            hasPlugIns: hasPlugIns
        )
    }

    /// 快速预检原始 IPA 的应用名、Bundle ID、版本号与扩展信息（用于选包后自动回填表单）
    func peekIPAMetadata(at ipaURL: URL) throws -> AppBundleMetadata {
        let tempDir = fileManager.temporaryDirectory.appendingPathComponent("peek_\(UUID().uuidString)", isDirectory: true)
        defer {
            try? fileManager.removeItem(at: tempDir)
        }
        let appURL = try extractIPA(at: ipaURL, to: tempDir)
        return try inspectAppBundle(at: appURL)
    }

    /// 将工作目录下的 Payload/ 流式压缩打包为标准 .ipa 文件
    func packagePayload(in workDirectory: URL, to outputIPAURL: URL) throws {
        let payloadURL = workDirectory.appendingPathComponent("Payload", isDirectory: true)
        guard fileManager.fileExists(atPath: payloadURL.path) else {
            throw IPAPackagerError.missingPayloadOrApp
        }

        if fileManager.fileExists(atPath: outputIPAURL.path) {
            try fileManager.removeItem(at: outputIPAURL)
        }

        do {
            try fileManager.zipItem(
                at: payloadURL,
                to: outputIPAURL,
                shouldKeepParent: true,
                compressionMethod: .deflate
            )
        } catch {
            throw IPAPackagerError.packageFailed(error.localizedDescription)
        }
    }
}
