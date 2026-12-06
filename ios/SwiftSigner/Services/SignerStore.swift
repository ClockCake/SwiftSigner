import Foundation
import SwiftUI
import UserNotifications

/// 全局状态管理：负责证书导入（含网页预置证书自动免导入挂载、双源有效期比对、Keychain 存密）、外观主题、IPA 签名与 OTA 中转
@MainActor
final class SignerStore: ObservableObject {
    @Published var certificates: [CertificateProfile] = []
    @Published var importedRecords: [ImportedIPARecord] = []
    @Published var signedRecords: [SignedIPARecord] = []
    @Published var selectedCertificateID: UUID? {
        didSet {
            if let id = selectedCertificateID {
                UserDefaults.standard.set(id.uuidString, forKey: Self.selectedCertificateIDKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.selectedCertificateIDKey)
            }
        }
    }
    @Published var selectedImportedIPAID: UUID?

    /// 应用浅色 / 深色 / 跟随系统外观偏好
    @Published var appearanceMode: AppearanceMode {
        didSet {
            UserDefaults.standard.set(appearanceMode.rawValue, forKey: Self.appearanceModeKey)
        }
    }

    /// 自有 HTTPS 后端地址（用于 App 内一键 OTA 安装，若有网页预置包会自动同步填入）
    @Published var relayServerURL: String {
        didSet {
            UserDefaults.standard.set(relayServerURL, forKey: Self.relayServerURLKey)
        }
    }

    /// 自有 HTTPS 后端中转鉴权密钥（对应请求头 X-App-Secret）
    @Published var relayAppSecret: String {
        didSet {
            UserDefaults.standard.set(relayAppSecret, forKey: Self.relayAppSecretKey)
        }
    }

    /// 是否启用证书到期前本地通知预警（7天 / 3天 / 1天）
    @Published var enableExpiryNotifications: Bool {
        didSet {
            UserDefaults.standard.set(enableExpiryNotifications, forKey: Self.expiryNotifyKey)
            if enableExpiryNotifications {
                rescheduleAllNotifications()
            } else {
                UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
            }
        }
    }

    /// 安装后自动清理 IPA：应用安装完成后自动删除导入的原包及对应重签临时包，并在列表中保留历史记录且置灰显示
    @Published var autoCleanIPAAfterInstall: Bool {
        didSet {
            UserDefaults.standard.set(autoCleanIPAAfterInstall, forKey: Self.autoCleanAfterInstallKey)
            if autoCleanIPAAfterInstall {
                resumePendingInstallMonitors()
            }
        }
    }

    /// 当前安装包是否携带网页在线重签时注入的预置证书
    var hasEmbeddedWebCertificate: Bool {
        BootstrapCertLoader.hasEmbeddedBundle
    }

    /// 仍保留本地安装包、可随时一键安装的已签应用数量（供导航栏角标使用）
    var availableSignedPackageCount: Int {
        signedRecords.filter { !isSignedIPACleaned($0) }.count
    }

    private struct PendingOTAInstallMonitor: Codable, Sendable {
        let token: String
        let signedRecordID: UUID
        let sourceImportedID: UUID?
        let createdAt: Date
    }

    private static let appearanceModeKey = "com.swiftsigner.settings.appearanceMode"
    private static let selectedCertificateIDKey = "com.swiftsigner.settings.selectedCertificateID"
    private static let relayServerURLKey = "com.swiftsigner.settings.relayServerURL"
    private static let relayAppSecretKey = "com.swiftsigner.settings.relayAppSecret"
    private static let expiryNotifyKey = "com.swiftsigner.settings.enableExpiryNotifications"
    private static let autoCleanAfterInstallKey = "com.swiftsigner.settings.autoCleanIPAAfterInstall"
    private static let pendingInstallMonitorsKey = "com.swiftsigner.ota.pendingInstallMonitors"
    private static let bootstrappedFingerprintKey = "com.swiftsigner.bootstrap.importedFingerprint"
    private static let monitorRetentionSeconds: TimeInterval = 3600

    /// 默认占位域名，若通过网页端重签安装，启动时会自动替换为实际网页 HTTPS 域名
    static let defaultRelayServerURL = "https://sign.yourdomain.com"

    private let fileManager = FileManager.default
    private let signingService = SigningService()
    private let packager = IPAPackager()
    private let relayClient = OTARelayClient()
    private let remoteDownloader = IPARemoteDownloader()
    private var activeMonitorTasks: [String: Task<Void, Never>] = [:]

    init() {
        let savedAppearance = UserDefaults.standard.string(forKey: Self.appearanceModeKey) ?? AppearanceMode.system.rawValue
        self.appearanceMode = AppearanceMode(rawValue: savedAppearance) ?? .system
        self.relayServerURL = UserDefaults.standard.string(forKey: Self.relayServerURLKey) ?? Self.defaultRelayServerURL
        self.relayAppSecret = UserDefaults.standard.string(forKey: Self.relayAppSecretKey) ?? ""
        if UserDefaults.standard.object(forKey: Self.expiryNotifyKey) == nil {
            self.enableExpiryNotifications = true
        } else {
            self.enableExpiryNotifications = UserDefaults.standard.bool(forKey: Self.expiryNotifyKey)
        }
        self.autoCleanIPAAfterInstall = UserDefaults.standard.bool(forKey: Self.autoCleanAfterInstallKey)

        createDirectoriesIfNeeded()
        loadAll()
        autoImportEmbeddedBootstrapIfNeeded()
        resumePendingInstallMonitors()
    }

    // MARK: - 存储目录路径

    var baseDirectory: URL {
        fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    var certsDirectory: URL {
        baseDirectory.appendingPathComponent("Certificates", isDirectory: true)
    }

    var importedIPAsDirectory: URL {
        baseDirectory.appendingPathComponent("ImportedIPAs", isDirectory: true)
    }

    var signedIPAsDirectory: URL {
        baseDirectory.appendingPathComponent("SignedIPAs", isDirectory: true)
    }

    private var certsIndexURL: URL {
        baseDirectory.appendingPathComponent("certificates.json")
    }

    private var importedRecordsIndexURL: URL {
        baseDirectory.appendingPathComponent("imported_records.json")
    }

    private var recordsIndexURL: URL {
        baseDirectory.appendingPathComponent("signed_records.json")
    }

    // MARK: - 网页预置证书自动免导入挂载

    /// 首次启动时自动解密并导入网页端上传的那本签名证书，同时同步自有 HTTPS 域名与密钥
    private func autoImportEmbeddedBootstrapIfNeeded() {
        guard let pkg = try? BootstrapCertLoader.loadEmbeddedPackage() else {
            return
        }

        // 自动同步网页端的真实 HTTPS 域名与中转密钥（若用户尚未手动修改过）
        if let webURL = pkg.relayServerURL?.trimmingCharacters(in: .whitespacesAndNewlines),
           !webURL.isEmpty,
           relayServerURL == Self.defaultRelayServerURL || relayServerURL.isEmpty {
            relayServerURL = webURL
        }
        if let secret = pkg.relayAppSecret?.trimmingCharacters(in: .whitespacesAndNewlines),
           !secret.isEmpty,
           relayAppSecret.isEmpty {
            relayAppSecret = secret
        }

        let importedFingerprint = UserDefaults.standard.string(forKey: Self.bootstrappedFingerprintKey)
        guard importedFingerprint != pkg.fingerprint else {
            return
        }

        do {
            _ = try importCertificateFromRawData(
                p12Data: pkg.p12Data,
                provData: pkg.provisionData,
                password: pkg.password,
                customName: pkg.customName,
                isBuiltInFromWeb: true,
                skipIfDuplicateUUID: true
            )
            UserDefaults.standard.set(pkg.fingerprint, forKey: Self.bootstrappedFingerprintKey)
        } catch {
            // 若预置包异常，静默跳过不阻塞主界面启动
        }
    }

    /// 手动恢复网页随包预置证书（供用户在误删默认证书后一键找回）
    @discardableResult
    func restoreEmbeddedBootstrapCertificate() throws -> CertificateProfile? {
        guard let pkg = try BootstrapCertLoader.loadEmbeddedPackage() else {
            return nil
        }
        let profile = try importCertificateFromRawData(
            p12Data: pkg.p12Data,
            provData: pkg.provisionData,
            password: pkg.password,
            customName: pkg.customName,
            isBuiltInFromWeb: true,
            skipIfDuplicateUUID: true
        )
        UserDefaults.standard.set(pkg.fingerprint, forKey: Self.bootstrappedFingerprintKey)
        return profile
    }

    // MARK: - 外部安全作用域文件暂存（兼容文件 App / iCloud Drive / 第三方 FileProvider）

    /// 安全访问外部文件并通过 NSFileCoordinator 协调拷贝至沙盒临时目录，防止选择器关闭后权限失效或云端文件未拉取
    func stageSecurityScopedFile(_ sourceURL: URL, prefix: String = "staged") throws -> URL {
        let access = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if access { sourceURL.stopAccessingSecurityScopedResource() }
        }

        let ext = sourceURL.pathExtension
        let safeFileName = ext.isEmpty
            ? "\(prefix)_\(UUID().uuidString)"
            : "\(prefix)_\(UUID().uuidString).\(ext)"
        let destURL = fileManager.temporaryDirectory.appendingPathComponent(safeFileName)
        if fileManager.fileExists(atPath: destURL.path) {
            try? fileManager.removeItem(at: destURL)
        }

        var coordinatorError: NSError?
        var copyError: Error?
        let coordinator = NSFileCoordinator(filePresenter: nil)
        coordinator.coordinate(readingItemAt: sourceURL, options: [], error: &coordinatorError) { coordinatedURL in
            do {
                try fileManager.copyItem(at: coordinatedURL, to: destURL)
            } catch {
                copyError = error
            }
        }

        if fileManager.fileExists(atPath: destURL.path) {
            return destURL
        }

        // 若 FileCoordinator 未成功拷贝，回退直接拷贝并抛出精确错误
        do {
            try fileManager.copyItem(at: sourceURL, to: destURL)
            return destURL
        } catch {
            throw copyError ?? coordinatorError ?? error
        }
    }

    // MARK: - 证书管理与双源有效期校验

    /// 从用户选择的文件导入新证书与描述文件，并自动切换为当前激活证书
    @discardableResult
    func importCertificate(
        p12URL: URL,
        provisionURL: URL,
        password: String,
        customName: String? = nil
    ) throws -> CertificateProfile {
        let stagedP12 = try stageSecurityScopedFile(p12URL, prefix: "cert_p12")
        let stagedProv = try stageSecurityScopedFile(provisionURL, prefix: "cert_prov")
        defer {
            try? fileManager.removeItem(at: stagedP12)
            try? fileManager.removeItem(at: stagedProv)
        }

        let p12Data = try Data(contentsOf: stagedP12)
        let provData = try Data(contentsOf: stagedProv)

        return try importCertificateFromRawData(
            p12Data: p12Data,
            provData: provData,
            password: password,
            customName: customName,
            isBuiltInFromWeb: false,
            skipIfDuplicateUUID: false
        )
    }

    /// 用一套新的 .p12 与 .mobileprovision 替换指定证书（先校验新证书合法性，成功后再移除旧证书并选中新证书）
    @discardableResult
    func replaceCertificate(
        _ target: CertificateProfile,
        p12URL: URL,
        provisionURL: URL,
        password: String,
        customName: String? = nil
    ) throws -> CertificateProfile {
        let newProfile = try importCertificate(
            p12URL: p12URL,
            provisionURL: provisionURL,
            password: password,
            customName: customName
        )
        if target.id != newProfile.id {
            deleteCertificate(target)
        }
        selectedCertificateID = newProfile.id
        saveAll()
        return newProfile
    }

    /// 保留现有 .p12 证书与钥匙串密码，仅更换/更新 .mobileprovision 描述文件（适用于新增设备 UDID 后更新描述文件）
    @discardableResult
    func updateProvisioningProfile(
        for target: CertificateProfile,
        provisionURL: URL,
        customName: String? = nil
    ) throws -> CertificateProfile {
        let stagedProv = try stageSecurityScopedFile(provisionURL, prefix: "update_prov")
        defer {
            try? fileManager.removeItem(at: stagedProv)
        }

        let provData = try Data(contentsOf: stagedProv)
        let provInfo = try ProvisionParser.parse(data: provData)

        guard let index = certificates.firstIndex(where: { $0.id == target.id }) else {
            throw ProvisionParseError.invalidFormat
        }

        let newProvFileName = "\(target.id.uuidString)_\(Int(Date().timeIntervalSince1970)).mobileprovision"
        let newProvDestURL = certsDirectory.appendingPathComponent(newProvFileName)
        try provData.write(to: newProvDestURL, options: .atomic)

        let oldProvURL = certsDirectory.appendingPathComponent(target.provisionFileName)
        if oldProvURL.path != newProvDestURL.path {
            try? fileManager.removeItem(at: oldProvURL)
        }

        let effectiveExpiration = min(provInfo.expirationDate, target.certificateExpirationDate)
        let effectiveCreation = max(provInfo.creationDate, target.creationDate)
        let trimmedCustom = customName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName: String
        if let trimmedCustom, !trimmedCustom.isEmpty {
            resolvedName = trimmedCustom
        } else if target.name != target.teamName && !target.name.isEmpty {
            resolvedName = target.name
        } else {
            resolvedName = provInfo.teamName
        }

        var updated = certificates[index]
        updated.name = resolvedName
        updated.teamName = provInfo.teamName
        updated.teamID = provInfo.teamID
        updated.appIDName = provInfo.appIDName
        updated.applicationIdentifier = provInfo.applicationIdentifier
        updated.provisionUUID = provInfo.uuid
        updated.provisionedDeviceCount = provInfo.provisionedDevices.count
        updated.provisionFileName = newProvFileName
        updated.creationDate = effectiveCreation
        updated.provisionExpirationDate = provInfo.expirationDate
        updated.expirationDate = effectiveExpiration
        updated.importedAt = Date()
        updated.isBuiltInFromWeb = false

        certificates[index] = updated
        selectedCertificateID = updated.id
        saveAll()

        cancelExpirationNotifications(for: updated.id)
        if enableExpiryNotifications {
            scheduleExpirationNotifications(for: updated)
        }

        return updated
    }

    /// 内部通用导入核心：执行 OpenSSL X.509 与描述文件双源有效期比对、Keychain 密码隔离与持久化
    private func importCertificateFromRawData(
        p12Data: Data,
        provData: Data,
        password: String,
        customName: String?,
        isBuiltInFromWeb: Bool,
        skipIfDuplicateUUID: Bool
    ) throws -> CertificateProfile {
        // 1. 通过 OpenSSL 解析 P12 密码与 X.509 证书有效期（NotBefore / NotAfter）
        let p12Info = try PKCS12Inspector.inspect(p12Data: p12Data, password: password)

        // 2. 解析描述文件获取到期时间、团队信息与 Entitlements.application-identifier
        let provInfo = try ProvisionParser.parse(data: provData)

        if skipIfDuplicateUUID, let existing = certificates.first(where: { $0.provisionUUID == provInfo.uuid }) {
            selectedCertificateID = existing.id
            return existing
        }

        // 3. 取 .mobileprovision 到期时间与 .p12 X.509 NotAfter 的较早者作为最终有效到期时间
        let effectiveExpiration = min(provInfo.expirationDate, p12Info.notAfter)
        let effectiveCreation = max(provInfo.creationDate, p12Info.notBefore)

        let id = UUID()
        let p12Name = "\(id.uuidString).p12"
        let provName = "\(id.uuidString).mobileprovision"

        // 4. 将密码安全存入系统 Keychain（不在 JSON 中保存明文密码）
        try KeychainHelper.savePassword(password, for: id)

        do {
            try p12Data.write(to: certsDirectory.appendingPathComponent(p12Name), options: .atomic)
            try provData.write(to: certsDirectory.appendingPathComponent(provName), options: .atomic)
        } catch {
            KeychainHelper.deletePassword(for: id)
            throw error
        }

        let trimmedCustom = customName?.trimmingCharacters(in: .whitespacesAndNewlines)
        let displayName = (trimmedCustom?.isEmpty == false) ? trimmedCustom! : provInfo.teamName

        let profile = CertificateProfile(
            id: id,
            name: displayName,
            teamName: provInfo.teamName,
            teamID: provInfo.teamID,
            appIDName: provInfo.appIDName,
            applicationIdentifier: provInfo.applicationIdentifier,
            certCommonName: p12Info.subjectCN.isEmpty ? provInfo.teamName : p12Info.subjectCN,
            provisionUUID: provInfo.uuid,
            provisionedDeviceCount: provInfo.provisionedDevices.count,
            p12FileName: p12Name,
            provisionFileName: provName,
            creationDate: effectiveCreation,
            provisionExpirationDate: provInfo.expirationDate,
            certificateExpirationDate: p12Info.notAfter,
            expirationDate: effectiveExpiration,
            importedAt: Date(),
            isBuiltInFromWeb: isBuiltInFromWeb
        )

        certificates.insert(profile, at: 0)
        // 用户手动导入证书时立即切换为当前选中证书；网页预置证书仅在尚未选择其他有效证书时自动选中
        if !isBuiltInFromWeb || selectedCertificateID == nil {
            selectedCertificateID = profile.id
        }
        saveAll()

        if enableExpiryNotifications {
            scheduleExpirationNotifications(for: profile)
        }

        return profile
    }

    /// 删除证书，同步清理本地文件、Keychain 密码与待触发通知
    func deleteCertificate(_ cert: CertificateProfile) {
        try? fileManager.removeItem(at: certsDirectory.appendingPathComponent(cert.p12FileName))
        try? fileManager.removeItem(at: certsDirectory.appendingPathComponent(cert.provisionFileName))
        KeychainHelper.deletePassword(for: cert.id)
        cancelExpirationNotifications(for: cert.id)

        certificates.removeAll { $0.id == cert.id }
        if selectedCertificateID == cert.id {
            selectedCertificateID = certificates.first?.id
        }
        saveAll()
    }

    // MARK: - 源 IPA 导入库管理（支持左滑删除与安装后自动清理置灰）

    func localImportedIPAURL(for record: ImportedIPARecord) -> URL {
        importedIPAsDirectory.appendingPathComponent(record.localFileName)
    }

    /// 判断某条导入的源 IPA 是否已清理包体（UI 置灰显示，仅保留记录）
    func isImportedIPACleaned(_ record: ImportedIPARecord) -> Bool {
        record.isFileCleaned || !fileManager.fileExists(atPath: localImportedIPAURL(for: record).path)
    }

    /// 判断某条已签名 IPA 是否已清理包体
    func isSignedIPACleaned(_ record: SignedIPARecord) -> Bool {
        record.isFileCleaned || !fileManager.fileExists(atPath: localIPAURL(for: record).path)
    }

    /// 将外部选择、拖拽或系统“用其他应用打开”传入的 .ipa 落盘导入至源 IPA 列表
    @discardableResult
    func importSourceIPA(from ipaURL: URL) async throws -> ImportedIPARecord {
        let originalName = ipaURL.lastPathComponent
        let tempIPAURL = try stageSecurityScopedFile(ipaURL, prefix: "import_stage")
        defer {
            try? fileManager.removeItem(at: tempIPAURL)
        }

        // 若文件来自系统分享写入沙盒 Documents/Inbox 目录，拷贝完成后顺手移除 Inbox 副本避免双份占用
        let inboxDirPath = baseDirectory.appendingPathComponent("Inbox", isDirectory: true).standardizedFileURL.path
        if ipaURL.standardizedFileURL.path.hasPrefix(inboxDirPath + "/") {
            try? fileManager.removeItem(at: ipaURL)
        }

        return try await ingestStagedIPAFile(at: tempIPAURL, originalFileName: originalName)
    }

    /// 从远程 HTTP/HTTPS 直链流式下载 .ipa 安装包，校验解包后导入至源 IPA 列表并自动选中
    @discardableResult
    func downloadAndImportRemoteIPA(
        from urlString: String,
        progressHandler: (@Sendable (IPADownloadProgress) -> Void)? = nil
    ) async throws -> ImportedIPARecord {
        let downloadResult = try await remoteDownloader.downloadIPA(
            from: urlString,
            progressHandler: progressHandler
        )
        defer {
            try? fileManager.removeItem(at: downloadResult.localTempFileURL)
        }

        return try await ingestStagedIPAFile(
            at: downloadResult.localTempFileURL,
            originalFileName: downloadResult.suggestedFileName
        )
    }

    /// 内部公共流水线：解析已落盘临时 IPA 的 Payload/*.app 元数据并归档入库
    private func ingestStagedIPAFile(
        at tempIPAURL: URL,
        originalFileName: String
    ) async throws -> ImportedIPARecord {
        let attrs = try? fileManager.attributesOfItem(atPath: tempIPAURL.path)
        let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let originalName = originalFileName.isEmpty ? tempIPAURL.lastPathComponent : originalFileName

        let packagerRef = self.packager
        let meta = try await Task.detached(priority: .userInitiated) {
            try packagerRef.peekIPAMetadata(at: tempIPAURL)
        }.value

        try fileManager.createDirectory(at: importedIPAsDirectory, withIntermediateDirectories: true)

        // 若已存在同包名、同版本、同文件名的记录：
        // - 文件仍在磁盘：更新最新包体并置顶选中，避免重复堆积记录
        // - 之前已被自动清理置灰：直接将新文件补回原记录并恢复高亮可用状态
        if let existingIndex = importedRecords.firstIndex(where: {
            $0.bundleID == meta.bundleID
                && $0.version == meta.shortVersion
                && $0.originalFileName == originalName
        }) {
            var existing = importedRecords[existingIndex]
            let restoredName = "imported_\(existing.id.uuidString).ipa"
            let destinationURL = importedIPAsDirectory.appendingPathComponent(restoredName)
            if fileManager.fileExists(atPath: destinationURL.path) {
                try? fileManager.removeItem(at: destinationURL)
            }
            try fileManager.moveItem(at: tempIPAURL, to: destinationURL)
            existing.localFileName = restoredName
            existing.fileSize = fileSize
            existing.isFileCleaned = false
            existing.cleanedAt = nil
            existing.appName = meta.appName
            existing.buildVersion = meta.buildVersion
            existing.hasWatchApp = meta.hasWatchApp
            existing.hasPlugIns = meta.hasPlugIns
            existing.importedAt = Date()

            importedRecords.remove(at: existingIndex)
            importedRecords.insert(existing, at: 0)
            selectedImportedIPAID = existing.id
            saveAll()
            return existing
        }

        let recordID = UUID()
        let localName = "imported_\(recordID.uuidString).ipa"
        let destinationURL = importedIPAsDirectory.appendingPathComponent(localName)
        try fileManager.moveItem(at: tempIPAURL, to: destinationURL)

        let record = ImportedIPARecord(
            id: recordID,
            originalFileName: originalName,
            localFileName: localName,
            appName: meta.appName,
            bundleID: meta.bundleID,
            version: meta.shortVersion,
            buildVersion: meta.buildVersion,
            hasWatchApp: meta.hasWatchApp,
            hasPlugIns: meta.hasPlugIns,
            fileSize: fileSize,
            importedAt: Date(),
            isFileCleaned: false,
            cleanedAt: nil
        )

        importedRecords.insert(record, at: 0)
        selectedImportedIPAID = record.id
        saveAll()
        return record
    }

    /// 手动删除导入记录（左滑删除时同时移除本地源包文件与列表记录）
    func deleteImportedRecord(_ record: ImportedIPARecord) {
        try? fileManager.removeItem(at: localImportedIPAURL(for: record))
        importedRecords.removeAll { $0.id == record.id }
        if selectedImportedIPAID == record.id {
            selectedImportedIPAID = importedRecords.first(where: { !isImportedIPACleaned($0) })?.id
        }
        saveAll()
    }

    // MARK: - IPA 预检与重签名

    /// 预读取用户选择的 IPA 元数据
    func inspectIPA(at ipaURL: URL) async throws -> AppBundleMetadata {
        let access = ipaURL.startAccessingSecurityScopedResource()
        defer {
            if access { ipaURL.stopAccessingSecurityScopedResource() }
        }

        let tempIPAURL = fileManager.temporaryDirectory.appendingPathComponent("inspect_\(UUID().uuidString).ipa")
        defer {
            try? fileManager.removeItem(at: tempIPAURL)
        }
        try fileManager.copyItem(at: ipaURL, to: tempIPAURL)

        let packagerRef = self.packager
        return try await Task.detached(priority: .userInitiated) {
            try packagerRef.peekIPAMetadata(at: tempIPAURL)
        }.value
    }

    /// 对 IPA 执行完整重签名流水线
    func signIPA(
        ipaURL: URL,
        certificate: CertificateProfile,
        customAppName: String?,
        customBundleID: String?,
        customVersion: String? = nil,
        dylibURL: URL? = nil,
        removeWatchApp: Bool = true,
        removeExtensions: Bool = false,
        enableFileSharing: Bool = false,
        sourceImportedID: UUID? = nil,
        progressHandler: (@Sendable (SigningStage, Double) -> Void)? = nil
    ) async throws -> SignedIPARecord {
        let ipaAccess = ipaURL.startAccessingSecurityScopedResource()
        let dylibAccess = dylibURL?.startAccessingSecurityScopedResource() ?? false
        defer {
            if ipaAccess { ipaURL.stopAccessingSecurityScopedResource() }
            if dylibAccess { dylibURL?.stopAccessingSecurityScopedResource() }
        }

        let stageDir = fileManager.temporaryDirectory.appendingPathComponent("input_\(UUID().uuidString)", isDirectory: true)
        try fileManager.createDirectory(at: stageDir, withIntermediateDirectories: true)
        defer {
            try? fileManager.removeItem(at: stageDir)
        }

        let stagedIPAURL = stageDir.appendingPathComponent(ipaURL.lastPathComponent)
        try fileManager.copyItem(at: ipaURL, to: stagedIPAURL)

        var stagedDylibURL: URL?
        if let dylibURL {
            let target = stageDir.appendingPathComponent(dylibURL.lastPathComponent)
            try fileManager.copyItem(at: dylibURL, to: target)
            stagedDylibURL = target
        }

        let password = try KeychainHelper.readPassword(for: certificate.id)
        let p12URL = certsDirectory.appendingPathComponent(certificate.p12FileName)
        let provURL = certsDirectory.appendingPathComponent(certificate.provisionFileName)

        let options = SignJobOptions(
            inputIPAURL: stagedIPAURL,
            certificate: certificate,
            p12Password: password,
            customAppName: customAppName,
            customBundleID: customBundleID,
            customVersion: customVersion,
            injectDylibURL: stagedDylibURL,
            removeWatchApp: removeWatchApp,
            removeExtensions: removeExtensions,
            enableFileSharing: enableFileSharing,
            sourceImportedID: sourceImportedID
        )

        let record = try await signingService.signIPA(
            options: options,
            p12URL: p12URL,
            provisionURL: provURL,
            outputDirectory: signedIPAsDirectory,
            progressHandler: progressHandler
        )
        signedRecords.insert(record, at: 0)
        saveAll()
        return record
    }

    // MARK: - 已签名应用管理、一键 OTA 安装与安装完成自动清理

    func localIPAURL(for record: SignedIPARecord) -> URL {
        signedIPAsDirectory.appendingPathComponent(record.ipaFileName)
    }

    func prepareOTAInstallSession(for record: SignedIPARecord) async throws -> OTARelaySession {
        let fileURL = localIPAURL(for: record)
        return try await relayClient.createInstallSession(
            ipaFileURL: fileURL,
            record: record,
            serverBaseURL: relayServerURL,
            appSecret: relayAppSecret
        )
    }

    func requestOTAInstallURL(for record: SignedIPARecord) async throws -> URL {
        let session = try await prepareOTAInstallSession(for: record)
        return session.installURL
    }

    /// 在系统成功唤起 itms-services:// 安装弹窗后注册安装状态监听，待包体下发完成后按开关自动清理本地 IPA 并置灰记录
    func trackOTAInstallSession(_ session: OTARelaySession, for record: SignedIPARecord) {
        guard let token = session.token, !token.isEmpty else {
            return
        }
        var monitors = loadPendingInstallMonitors()
        monitors.removeAll { $0.token == token }
        let monitor = PendingOTAInstallMonitor(
            token: token,
            signedRecordID: record.id,
            sourceImportedID: record.sourceImportedID,
            createdAt: Date()
        )
        monitors.append(monitor)
        savePendingInstallMonitors(monitors)
        startPollingInstallMonitor(monitor)
    }

    /// 启动或切回前台时立即检查所有在途 OTA 安装任务是否已完成
    func resumePendingInstallMonitors() {
        let monitors = loadPendingInstallMonitors()
        guard !monitors.isEmpty else { return }
        for monitor in monitors {
            Task {
                await checkSingleInstallMonitorOnce(monitor)
            }
            startPollingInstallMonitor(monitor)
        }
    }

    private func startPollingInstallMonitor(_ monitor: PendingOTAInstallMonitor) {
        guard activeMonitorTasks[monitor.token] == nil else { return }

        let task = Task { [weak self] in
            guard let self else { return }
            defer {
                self.activeMonitorTasks[monitor.token] = nil
            }

            // 最长轮询约 10 分钟；当用户在系统弹窗点“安装”且 iOS 下载完 IPA 后立即响应
            for attempt in 0..<180 {
                if Task.isCancelled { return }
                let delaySeconds: UInt64 = attempt < 48 ? 2_500_000_000 : 5_000_000_000
                try? await Task.sleep(nanoseconds: delaySeconds)
                if Task.isCancelled { return }

                let stillPending = self.loadPendingInstallMonitors().contains { $0.token == monitor.token }
                guard stillPending else { return }

                let finished = await self.checkSingleInstallMonitorOnce(monitor)
                if finished {
                    return
                }
            }
        }
        activeMonitorTasks[monitor.token] = task
    }

    @discardableResult
    private func checkSingleInstallMonitorOnce(_ monitor: PendingOTAInstallMonitor) async -> Bool {
        guard
            let status = try? await relayClient.fetchInstallStatus(
                token: monitor.token,
                serverBaseURL: relayServerURL,
                appSecret: relayAppSecret
            )
        else {
            return false
        }

        if status.ipaDownloaded == true {
            removePendingInstallMonitor(token: monitor.token)
            // 预留短暂缓冲以确保系统桌面完成最终安装收尾
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            if autoCleanIPAAfterInstall {
                performPostInstallAutoClean(
                    signedRecordID: monitor.signedRecordID,
                    sourceImportedID: monitor.sourceImportedID
                )
            }
            return true
        }

        // 若服务端明确反馈该 Token 已过期销毁且从未下载完成（例如用户在安装弹窗点了“取消”），结束监听且绝不误删本地包
        if status.found == false {
            removePendingInstallMonitor(token: monitor.token)
            return true
        }

        return false
    }

    /// 执行安装完成后的本地包体自动删除，同时保留列表记录并将其置灰
    private func performPostInstallAutoClean(signedRecordID: UUID, sourceImportedID: UUID?) {
        let now = Date()
        var mutated = false

        withAnimation(.snappy(duration: 0.28)) {
            if let sourceID = sourceImportedID,
               let impIdx = importedRecords.firstIndex(where: { $0.id == sourceID }) {
                try? fileManager.removeItem(at: localImportedIPAURL(for: importedRecords[impIdx]))
                if !importedRecords[impIdx].isFileCleaned {
                    importedRecords[impIdx].isFileCleaned = true
                    importedRecords[impIdx].cleanedAt = now
                    mutated = true
                }
                if selectedImportedIPAID == sourceID {
                    selectedImportedIPAID = importedRecords.first(where: { !isImportedIPACleaned($0) })?.id
                }
            }

            if let signIdx = signedRecords.firstIndex(where: { $0.id == signedRecordID }) {
                try? fileManager.removeItem(at: localIPAURL(for: signedRecords[signIdx]))
                if !signedRecords[signIdx].isFileCleaned {
                    signedRecords[signIdx].isFileCleaned = true
                    signedRecords[signIdx].cleanedAt = now
                    mutated = true
                }
            }
        }

        if mutated {
            saveAll()
        }
    }

    private func loadPendingInstallMonitors() -> [PendingOTAInstallMonitor] {
        guard
            let data = UserDefaults.standard.data(forKey: Self.pendingInstallMonitorsKey),
            let items = try? JSONDecoder().decode([PendingOTAInstallMonitor].self, from: data)
        else {
            return []
        }
        let now = Date()
        let valid = items.filter { now.timeIntervalSince($0.createdAt) < Self.monitorRetentionSeconds }
        if valid.count != items.count {
            savePendingInstallMonitors(valid)
        }
        return valid
    }

    private func savePendingInstallMonitors(_ items: [PendingOTAInstallMonitor]) {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: Self.pendingInstallMonitorsKey)
        }
    }

    private func removePendingInstallMonitor(token: String) {
        var items = loadPendingInstallMonitors()
        items.removeAll { $0.token == token }
        savePendingInstallMonitors(items)
        activeMonitorTasks[token]?.cancel()
        activeMonitorTasks[token] = nil
    }

    func deleteSignedRecord(_ record: SignedIPARecord) {
        try? fileManager.removeItem(at: localIPAURL(for: record))
        signedRecords.removeAll { $0.id == record.id }
        saveAll()
    }

    func clearAllSignedIPAsAndTempCache() {
        for record in signedRecords {
            try? fileManager.removeItem(at: localIPAURL(for: record))
        }
        signedRecords.removeAll()
        saveAll()
        cleanTemporaryDirectory()
    }

    func cleanTemporaryDirectory() {
        let tmp = fileManager.temporaryDirectory
        if let items = try? fileManager.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) {
            for item in items {
                try? fileManager.removeItem(at: item)
            }
        }
    }

    func calculateStorageUsageText() -> String {
        let importedBytes = directorySize(at: importedIPAsDirectory)
        let signedBytes = directorySize(at: signedIPAsDirectory)
        let tempBytes = directorySize(at: fileManager.temporaryDirectory)
        return ByteCountFormatter.string(fromByteCount: importedBytes + signedBytes + tempBytes, countStyle: .file)
    }

    // MARK: - 本地到期通知预警（7天 / 3天 / 1天）

    func scheduleExpirationNotifications(for cert: CertificateProfile) {
        let center = UNUserNotificationCenter.current()
        center.requestAuthorization(options: [.alert, .sound, .badge]) { granted, _ in
            guard granted else { return }

            let warningDays = [7, 3, 1]
            let now = Date()

            for days in warningDays {
                let fireDate = cert.expirationDate.addingTimeInterval(TimeInterval(-days * 24 * 3600))
                guard fireDate > now else { continue }

                let content = UNMutableNotificationContent()
                content.title = "证书即将过期提醒"
                content.body = "您的签名证书「\(cert.name)」将在 \(days) 天后到期，请及时续期并重签应用。"
                content.sound = .default

                let comps = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute], from: fireDate)
                let trigger = UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)
                let identifier = Self.notificationIdentifier(for: cert.id, daysBefore: days)
                let req = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)
                center.add(req)
            }
        }
    }

    private func cancelExpirationNotifications(for certID: UUID) {
        let ids = [7, 3, 1].map { Self.notificationIdentifier(for: certID, daysBefore: $0) }
        UNUserNotificationCenter.current().removePendingNotificationRequests(withIdentifiers: ids)
    }

    private func rescheduleAllNotifications() {
        UNUserNotificationCenter.current().removeAllPendingNotificationRequests()
        for cert in certificates where cert.status != .expired {
            scheduleExpirationNotifications(for: cert)
        }
    }

    private static func notificationIdentifier(for certID: UUID, daysBefore: Int) -> String {
        "cert_expiry_\(certID.uuidString)_\(daysBefore)d"
    }

    // MARK: - 本地索引持久化

    private func createDirectoriesIfNeeded() {
        try? fileManager.createDirectory(at: certsDirectory, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: importedIPAsDirectory, withIntermediateDirectories: true)
        try? fileManager.createDirectory(at: signedIPAsDirectory, withIntermediateDirectories: true)
    }

    private func loadAll() {
        let decoder = JSONDecoder()
        if let data = try? Data(contentsOf: certsIndexURL),
           let items = try? decoder.decode([CertificateProfile].self, from: data) {
            certificates = items
            if let savedIDString = UserDefaults.standard.string(forKey: Self.selectedCertificateIDKey),
               let savedID = UUID(uuidString: savedIDString),
               items.contains(where: { $0.id == savedID }) {
                selectedCertificateID = savedID
            } else {
                selectedCertificateID = items.first?.id
            }
        }
        if let data = try? Data(contentsOf: importedRecordsIndexURL),
           let items = try? decoder.decode([ImportedIPARecord].self, from: data) {
            importedRecords = items
            selectedImportedIPAID = items.first(where: { !isImportedIPACleaned($0) })?.id
        }
        if let data = try? Data(contentsOf: recordsIndexURL),
           let items = try? decoder.decode([SignedIPARecord].self, from: data) {
            signedRecords = items
        }
    }

    private func saveAll() {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .prettyPrinted
        if let data = try? encoder.encode(certificates) {
            try? data.write(to: certsIndexURL, options: .atomic)
        }
        if let data = try? encoder.encode(importedRecords) {
            try? data.write(to: importedRecordsIndexURL, options: .atomic)
        }
        if let data = try? encoder.encode(signedRecords) {
            try? data.write(to: recordsIndexURL, options: .atomic)
        }
    }

    private func directorySize(at directoryURL: URL) -> Int64 {
        guard let enumerator = fileManager.enumerator(
            at: directoryURL,
            includingPropertiesForKeys: [.fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: Int64 = 0
        for case let fileURL as URL in enumerator {
            if let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
               values.isRegularFile == true,
               let size = values.fileSize {
                total += Int64(size)
            }
        }
        return total
    }
}
