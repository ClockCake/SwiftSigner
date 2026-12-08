import Foundation

/// 开发者镜像（DDI）下载与本地缓存管理
///
/// - iOS 26.4 及以上：Cryptex 形式（cryptexd 安装）
/// - iOS 17.4 ~ 26.3：个性化 DMG（image mounter + TSS 签名）
enum DeveloperDiskImageManager {
    enum Method: String {
        case cryptex
        case personalized
    }

    private struct Asset {
        let fileName: String
        let required: Bool
    }

    private static let baseURL = "https://github.com/doronz88/DeveloperDiskImage/raw/refs/heads/main/PersonalizedImages/"

    static var method: Method {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        return (v.majorVersion > 26 || (v.majorVersion == 26 && v.minorVersion >= 4)) ? .cryptex : .personalized
    }

    static var directory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LocationSimulator/DDI/\(method.rawValue)", isDirectory: true)
    }

    private static var remoteFolder: String {
        method == .cryptex ? "Xcode_iOS_DDI_Cryptex/" : "Xcode_iOS_DDI_Personalized/"
    }

    private static var assets: [Asset] {
        var list = [
            Asset(fileName: "BuildManifest.plist", required: true),
            Asset(fileName: "Image.dmg", required: true),
            Asset(fileName: "Image.dmg.trustcache", required: true)
        ]
        if method == .cryptex {
            list.append(Asset(fileName: "Image.dmg.cryptex_info", required: true))
            list.append(Asset(fileName: "Image.dmg.root_hash", required: true))
        }
        return list
    }

    static var isDownloaded: Bool {
        assets.allSatisfy { FileManager.default.fileExists(atPath: directory.appendingPathComponent($0.fileName).path) }
    }

    /// 下载缺失的镜像文件
    static func downloadIfNeeded(progress: @escaping @Sendable (String) -> Void) async throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)

        let pending = assets.filter { !fm.fileExists(atPath: directory.appendingPathComponent($0.fileName).path) }
        for (index, asset) in pending.enumerated() {
            progress("正在下载开发者镜像 \(index + 1)/\(pending.count)：\(asset.fileName)")
            guard let url = URL(string: baseURL + remoteFolder + asset.fileName) else { continue }
            let (tmp, response) = try await URLSession.shared.download(from: url)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                let code = (response as? HTTPURLResponse)?.statusCode ?? -1
                throw IdeviceBridgeError.plain("下载开发者镜像失败", "\(asset.fileName) HTTP \(code)")
            }
            let dest = directory.appendingPathComponent(asset.fileName)
            try? fm.removeItem(at: dest)
            try fm.moveItem(at: tmp, to: dest)
        }
    }

    static func removeCache() {
        let root = directory.deletingLastPathComponent()
        try? FileManager.default.removeItem(at: root)
    }

    /// 在会话上完成挂载（需在 FFI 串行队列中调用）
    static func mount(on session: IdeviceDeviceSession) throws {
        switch method {
        case .cryptex:
            try session.installCryptexImage(directory: directory)
        case .personalized:
            let image = try Data(contentsOf: directory.appendingPathComponent("Image.dmg"), options: .mappedIfSafe)
            let trustCache = try Data(contentsOf: directory.appendingPathComponent("Image.dmg.trustcache"))
            let manifest = try Data(contentsOf: directory.appendingPathComponent("BuildManifest.plist"))
            try session.mountPersonalizedImage(image: image, trustCache: trustCache, buildManifest: manifest)
        }
    }
}
