import Foundation
import SwiftUI
import UserNotifications

/// 全局状态管理：负责证书导入（双源有效期比对 + Keychain 存密 + 到期通知）、IPA 签名流水线、OTA 中转与本地缓存管理
@MainActor
final class SignerStore: ObservableObject {
    @Published var certificates: [CertificateProfile] = []
    @Published var signedRecords: [SignedIPARecord] = []
    @Published var selectedCertificateID: UUID?

    /// 自有 HTTPS 后端地址（用于 App 内一键 OTA 安装）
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

    private static let relayServerURLKey = "com.swiftsigner.settings.relayServerURL"
    private static let relayAppSecretKey = "com.swiftsigner.settings.relayAppSecret"
    private static let expiryNotifyKey = "com.swiftsigner.settings.enableExpiryNotifications"

    /// 默认占位域名，部署后可替换为正式自有域名，用户也可在设置页随时覆盖
    static let defaultRelayServerURL = "https://sign.yourdomain.com"

    private let fileManager = FileManager.default
    private let signingService = SigningService()
    private let packager = IPAPackager()
    private let relayClient = OTARelayClient()

    init() {
        self.relayServerURL = UserDefaults.standard.string(forKey: Self.relayServerURLKey) ?? Self.defaultRelayServerURL
        self.relayAppSecret = UserDefaults.standard.string(forKey: Self.relayAppSecretKey) ?? ""
        if UserDefaults.standard.object(forKey: Self.expiryNotifyKey) == nil {
            self.enableExpiryNotifications = true
        } else {
            self.enableExpiryNotifications = UserDefaults.standard.bool(forKey: Self.expiryNotifyKey)
        }

        createDirectoriesIfNeeded()
        loadAll()
    }

    // MARK: - 存储目录路径

    var baseDirectory: URL {
        fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    var certsDirectory: URL {
        baseDirectory.appendingPathComponent("Certificates", isDirectory: true)
    }

    var signedIPAsDirectory: URL {
        baseDirectory.appendingPathComponent("SignedIPAs", isDirectory: true)
    }

    private var certsIndexURL: URL {
        baseDirectory.appendingPathComponent("certificates.json")
    }

    private var recordsIndexURL: URL {
        baseDirectory.appendingPathComponent("signed_records.json")
    }

    // MARK: - 证书管理与双源有效期校验

    /// 导入证书与描述文件，对比 X.509 NotAfter 与描述文件 ExpirationDate 取较早者，并将密码存入 Keychain
    func importCertificate(
        p12URL: URL,
        provisionURL: URL,
        password: String,
        customName: String? = nil
    ) throws {
        let p12Access = p12URL.startAccessingSecurityScopedResource()
        let provAccess = provisionURL.startAccessingSecurityScopedResource()
        defer {
            if p12Access { p12URL.stopAccessingSecurityScopedResource() }
            if provAccess { provisionURL.stopAccessingSecurityScopedResource() }
        }

        let p12Data = try Data(contentsOf: p12URL)
        let provData = try Data(contentsOf: provisionURL)

        // 1. 通过 OpenSSL 解析 P12 密码与 X.509 证书有效期（NotBefore / NotAfter）
        let p12Info = try PKCS12Inspector.inspect(p12Data: p12Data, password: password)

        // 2. 解析描述文件获取到期时间、团队信息与 Entitlements.application-identifier
        let provInfo = try ProvisionParser.parse(data: provData)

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
            importedAt: Date()
        )

        certificates.insert(profile, at: 0)
        if selectedCertificateID == nil {
            selectedCertificateID = profile.id
        }
        saveAll()

        if enableExpiryNotifications {
            scheduleExpirationNotifications(for: profile)
        }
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

    // MARK: - IPA 预检与重签名

    /// 预读取用户选择的 IPA 元数据（用于在签名页面展示原包名、原 Bundle ID、是否存在 Watch/PlugIns）
    func inspectIPA(at ipaURL: URL) async throws -> AppBundleMetadata {
        let access = ipaURL.startAccessingSecurityScopedResource()
        defer {
            if access { ipaURL.stopAccessingSecurityScopedResource() }
        }

        // 先拷入临时沙盒路径避免跨线程失去安全作用域访问权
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
        progressHandler: (@Sendable (SigningStage, Double) -> Void)? = nil
    ) async throws -> SignedIPARecord {
        let ipaAccess = ipaURL.startAccessingSecurityScopedResource()
        let dylibAccess = dylibURL?.startAccessingSecurityScopedResource() ?? false
        defer {
            if ipaAccess { ipaURL.stopAccessingSecurityScopedResource() }
            if dylibAccess { dylibURL?.stopAccessingSecurityScopedResource() }
        }

        // 将用户从文档选择器导入的文件复制到临时目录，保证后台线程安全读取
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
            enableFileSharing: enableFileSharing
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

    // MARK: - 已签名应用管理与一键 OTA 安装

    /// 获取已签名记录对应的本地 .ipa 文件路径
    func localIPAURL(for record: SignedIPARecord) -> URL {
        signedIPAsDirectory.appendingPathComponent(record.ipaFileName)
    }

    /// 上传已签名的 IPA 至自有 HTTPS 后端并生成 itms-services:// 安装地址
    func requestOTAInstallURL(for record: SignedIPARecord) async throws -> URL {
        let fileURL = localIPAURL(for: record)
        return try await relayClient.createInstallURL(
            ipaFileURL: fileURL,
            record: record,
            serverBaseURL: relayServerURL,
            appSecret: relayAppSecret
        )
    }

    /// 删除单条已签名记录及对应 IPA 文件
    func deleteSignedRecord(_ record: SignedIPARecord) {
        try? fileManager.removeItem(at: localIPAURL(for: record))
        signedRecords.removeAll { $0.id == record.id }
        saveAll()
    }

    /// 清空所有已签名 IPA 与临时目录缓存
    func clearAllSignedIPAsAndTempCache() {
        for record in signedRecords {
            try? fileManager.removeItem(at: localIPAURL(for: record))
        }
        signedRecords.removeAll()
        saveAll()
        cleanTemporaryDirectory()
    }

    /// 仅清理系统 tmp 下的临时解压残余缓存
    func cleanTemporaryDirectory() {
        let tmp = fileManager.temporaryDirectory
        if let items = try? fileManager.contentsOfDirectory(at: tmp, includingPropertiesForKeys: nil) {
            for item in items {
                try? fileManager.removeItem(at: item)
            }
        }
    }

    /// 计算已签名应用目录与临时目录占用的总空间文本
    func calculateStorageUsageText() -> String {
        let signedBytes = directorySize(at: signedIPAsDirectory)
        let tempBytes = directorySize(at: fileManager.temporaryDirectory)
        return ByteCountFormatter.string(fromByteCount: signedBytes + tempBytes, countStyle: .file)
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
        try? fileManager.createDirectory(at: signedIPAsDirectory, withIntermediateDirectories: true)
    }

    private func loadAll() {
        let decoder = JSONDecoder()
        if let data = try? Data(contentsOf: certsIndexURL),
           let items = try? decoder.decode([CertificateProfile].self, from: data) {
            certificates = items
            selectedCertificateID = items.first?.id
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
