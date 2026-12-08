import Foundation
import UniformTypeIdentifiers

/// RemotePairing 配对文件存储（保存在 Application Support，避免随文件共享暴露）
///
/// 同时兼容：通过「文件」App / Finder 文件共享把 `pairingFile.plist` 放入本应用 Documents 目录后自动导入。
enum LocationPairingStore {
    static let supportedTypes: [UTType] = [
        UTType(filenameExtension: "mobiledevicepairing", conformingTo: .data) ?? .data,
        UTType(filenameExtension: "mobiledevicepair", conformingTo: .data) ?? .data,
        .propertyList,
        .xml,
        .data
    ]

    private static let fileName = "rpPairingFile.plist"
    private static let documentDropNames = ["pairingFile.plist", "rpPairingFile.plist", "ALTPairingFile.mobiledevicepairing"]

    static var storedURL: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LocationSimulator/Pairing", isDirectory: true)
            .appendingPathComponent(fileName)
    }

    static var hasPairingFile: Bool {
        absorbDocumentDropIfNeeded()
        return FileManager.default.fileExists(atPath: storedURL.path)
    }

    /// 从文件选择器导入
    static func importFile(from url: URL) throws {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: url)
        try save(data)
    }

    static func save(_ data: Data) throws {
        try RemotePairingFileValidator.validate(data)
        let fm = FileManager.default
        try fm.createDirectory(at: storedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: storedURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        var target = storedURL
        try? target.setResourceValues(values)
    }

    static func remove() {
        try? FileManager.default.removeItem(at: storedURL)
    }

    /// 若 Documents 中存在第三方工具放置的配对文件，则校验后迁移到私有目录
    private static func absorbDocumentDropIfNeeded() {
        let fm = FileManager.default
        let docs = URL.documentsDirectory
        for name in documentDropNames {
            let candidate = docs.appendingPathComponent(name)
            guard fm.fileExists(atPath: candidate.path),
                  let data = try? Data(contentsOf: candidate) else { continue }
            if (try? save(data)) != nil {
                try? fm.removeItem(at: candidate)
                return
            }
        }
    }
}
