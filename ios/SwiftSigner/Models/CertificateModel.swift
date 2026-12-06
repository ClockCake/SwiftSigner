import Foundation

/// 证书有效状态枚举
enum CertificateStatus: String, Codable {
    case valid = "有效"
    case expiringSoon = "即将过期"
    case expired = "已过期"
}

/// 证书与描述文件组合模型（记录双源到期时间、预置来源标识与实时剩余有效时长）
struct CertificateProfile: Identifiable, Codable, Hashable {
    let id: UUID
    /// 证书显示名称（用户自定义备注或默认取自团队名称）
    var name: String
    /// 开发团队名称（TeamName）
    var teamName: String
    /// 苹果团队标识（TeamIdentifier）
    var teamID: String
    /// 描述文件 App ID 名称
    var appIDName: String
    /// Entitlements 中的 application-identifier（如 TEAMID.* 或 TEAMID.com.foo.bar）
    var applicationIdentifier: String
    /// X.509 证书通用名称（Common Name）
    var certCommonName: String
    /// 描述文件 UUID
    var provisionUUID: String
    /// 描述文件内包含的设备 UDID 数量（0 表示企业级或无设备列表限制）
    var provisionedDeviceCount: Int
    /// 本地保存的 .p12 文件名
    var p12FileName: String
    /// 本地保存的 .mobileprovision 文件名
    var provisionFileName: String
    /// 证书生效/创建时间
    var creationDate: Date
    /// 描述文件自身的到期时间
    var provisionExpirationDate: Date
    /// P12 X.509 证书自身的到期时间（NotAfter）
    var certificateExpirationDate: Date
    /// 最终有效到期时间（取描述文件与 P12 证书两者中较早到期者）
    var expirationDate: Date
    /// 导入时间
    var importedAt: Date
    /// 是否由网页在线重签母包时随包预置自动导入
    var isBuiltInFromWeb: Bool

    enum CodingKeys: String, CodingKey {
        case id
        case name
        case teamName
        case teamID
        case appIDName
        case applicationIdentifier
        case certCommonName
        case provisionUUID
        case provisionedDeviceCount
        case p12FileName
        case provisionFileName
        case creationDate
        case provisionExpirationDate
        case certificateExpirationDate
        case expirationDate
        case importedAt
        case isBuiltInFromWeb
    }

    init(
        id: UUID,
        name: String,
        teamName: String,
        teamID: String,
        appIDName: String,
        applicationIdentifier: String,
        certCommonName: String,
        provisionUUID: String,
        provisionedDeviceCount: Int,
        p12FileName: String,
        provisionFileName: String,
        creationDate: Date,
        provisionExpirationDate: Date,
        certificateExpirationDate: Date,
        expirationDate: Date,
        importedAt: Date,
        isBuiltInFromWeb: Bool = false
    ) {
        self.id = id
        self.name = name
        self.teamName = teamName
        self.teamID = teamID
        self.appIDName = appIDName
        self.applicationIdentifier = applicationIdentifier
        self.certCommonName = certCommonName
        self.provisionUUID = provisionUUID
        self.provisionedDeviceCount = provisionedDeviceCount
        self.p12FileName = p12FileName
        self.provisionFileName = provisionFileName
        self.creationDate = creationDate
        self.provisionExpirationDate = provisionExpirationDate
        self.certificateExpirationDate = certificateExpirationDate
        self.expirationDate = expirationDate
        self.importedAt = importedAt
        self.isBuiltInFromWeb = isBuiltInFromWeb
    }

    /// 兼容旧版持久化数据的解码器（不落地任何明文密码）
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        teamName = try container.decode(String.self, forKey: .teamName)
        teamID = try container.decodeIfPresent(String.self, forKey: .teamID) ?? ""
        appIDName = try container.decodeIfPresent(String.self, forKey: .appIDName) ?? "*"
        applicationIdentifier = try container.decodeIfPresent(String.self, forKey: .applicationIdentifier) ?? "*"
        certCommonName = try container.decodeIfPresent(String.self, forKey: .certCommonName) ?? ""
        provisionUUID = try container.decode(String.self, forKey: .provisionUUID)
        provisionedDeviceCount = try container.decodeIfPresent(Int.self, forKey: .provisionedDeviceCount) ?? 0
        p12FileName = try container.decode(String.self, forKey: .p12FileName)
        provisionFileName = try container.decode(String.self, forKey: .provisionFileName)
        creationDate = try container.decode(Date.self, forKey: .creationDate)
        let exp = try container.decode(Date.self, forKey: .expirationDate)
        provisionExpirationDate = try container.decodeIfPresent(Date.self, forKey: .provisionExpirationDate) ?? exp
        certificateExpirationDate = try container.decodeIfPresent(Date.self, forKey: .certificateExpirationDate) ?? exp
        expirationDate = exp
        importedAt = try container.decode(Date.self, forKey: .importedAt)
        isBuiltInFromWeb = try container.decodeIfPresent(Bool.self, forKey: .isBuiltInFromWeb) ?? false
    }

    /// 是否为通配符描述文件（如 TEAMID.* 或 *）
    var isWildcard: Bool {
        applicationIdentifier == "*" || applicationIdentifier.hasSuffix(".*")
    }

    /// 若为显式 App ID 描述文件，提取去掉 TeamID 前缀后的固定 Bundle ID
    var explicitBundleID: String? {
        guard !isWildcard, !applicationIdentifier.isEmpty else {
            return nil
        }
        if !teamID.isEmpty, applicationIdentifier.hasPrefix("\(teamID).") {
            return String(applicationIdentifier.dropFirst(teamID.count + 1))
        }
        if let dotIndex = applicationIdentifier.firstIndex(of: ".") {
            let suffix = applicationIdentifier[applicationIdentifier.index(after: dotIndex)...]
            return suffix.isEmpty ? nil : String(suffix)
        }
        return applicationIdentifier
    }

    /// 计算相对于指定参考时间的剩余秒数
    func remainingSeconds(at referenceDate: Date = .now) -> TimeInterval {
        expirationDate.timeIntervalSince(referenceDate)
    }

    /// 计算距离过期的剩余秒数（当前时刻）
    var remainingSeconds: TimeInterval {
        remainingSeconds(at: .now)
    }

    /// 计算剩余有效时长占总周期的比例（0.0 ~ 1.0，用于双屏仪表盘圆环展示）
    func remainingFraction(at referenceDate: Date = .now) -> Double {
        let remain = remainingSeconds(at: referenceDate)
        guard remain > 0 else { return 0.0 }
        let total = max(24 * 3600, expirationDate.timeIntervalSince(creationDate))
        return min(1.0, max(0.02, remain / total))
    }

    /// 根据参考时间判断证书状态（剩余不足 7 天标为即将过期）
    func status(at referenceDate: Date = .now) -> CertificateStatus {
        let remain = remainingSeconds(at: referenceDate)
        if remain <= 0 {
            return .expired
        } else if remain < 7 * 24 * 3600 {
            return .expiringSoon
        } else {
            return .valid
        }
    }

    /// 当前时刻证书有效状态
    var status: CertificateStatus {
        status(at: .now)
    }

    /// 格式化展示剩余有效时长（精确到天/小时/分钟，配合 TimelineView 实时刷新）
    func remainingTimeText(at referenceDate: Date = .now) -> String {
        let remain = remainingSeconds(at: referenceDate)
        guard remain > 0 else {
            return "已过期"
        }
        let totalMinutes = Int(remain / 60)
        let days = totalMinutes / (60 * 24)
        let hours = (totalMinutes % (60 * 24)) / 60
        let minutes = totalMinutes % 60

        if days > 0 {
            return "剩余 \(days) 天 \(hours) 小时 \(minutes) 分"
        } else if hours > 0 {
            return "剩余 \(hours) 小时 \(minutes) 分钟"
        } else {
            return "剩余 \(max(1, minutes)) 分钟"
        }
    }

    /// 当前时刻格式化剩余时长文本
    var remainingTimeText: String {
        remainingTimeText(at: .now)
    }
}

/// 导入到签名工具内的源 IPA 记录模型（支持安装完成后自动删除包体并置灰保留记录）
struct ImportedIPARecord: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    /// 原始导入时的文件名
    var originalFileName: String
    /// 沙盒 ImportedIPAs 目录下保存的本地文件名
    var localFileName: String
    /// 解析出的应用名称
    var appName: String
    /// 原包 Bundle ID
    var bundleID: String
    /// 原包短版本号（CFBundleShortVersionString）
    var version: String
    /// 原包构建号（CFBundleVersion）
    var buildVersion: String
    /// 是否包含 Watch 组件
    var hasWatchApp: Bool
    /// 是否包含 PlugIns / Extensions 扩展组件
    var hasPlugIns: Bool
    /// 原包文件体积（字节）
    var fileSize: Int64
    /// 导入时间
    var importedAt: Date
    /// 包体文件是否已在安装成功后自动清理（记录仍保留并置灰显示）
    var isFileCleaned: Bool
    /// 包体自动清理时间
    var cleanedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id
        case originalFileName
        case localFileName
        case appName
        case bundleID
        case version
        case buildVersion
        case hasWatchApp
        case hasPlugIns
        case fileSize
        case importedAt
        case isFileCleaned
        case cleanedAt
    }

    init(
        id: UUID = UUID(),
        originalFileName: String,
        localFileName: String,
        appName: String,
        bundleID: String,
        version: String,
        buildVersion: String,
        hasWatchApp: Bool,
        hasPlugIns: Bool,
        fileSize: Int64,
        importedAt: Date = Date(),
        isFileCleaned: Bool = false,
        cleanedAt: Date? = nil
    ) {
        self.id = id
        self.originalFileName = originalFileName
        self.localFileName = localFileName
        self.appName = appName
        self.bundleID = bundleID
        self.version = version
        self.buildVersion = buildVersion
        self.hasWatchApp = hasWatchApp
        self.hasPlugIns = hasPlugIns
        self.fileSize = fileSize
        self.importedAt = importedAt
        self.isFileCleaned = isFileCleaned
        self.cleanedAt = cleanedAt
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        originalFileName = try container.decode(String.self, forKey: .originalFileName)
        localFileName = try container.decode(String.self, forKey: .localFileName)
        appName = try container.decode(String.self, forKey: .appName)
        bundleID = try container.decode(String.self, forKey: .bundleID)
        version = try container.decode(String.self, forKey: .version)
        buildVersion = try container.decodeIfPresent(String.self, forKey: .buildVersion) ?? version
        hasWatchApp = try container.decodeIfPresent(Bool.self, forKey: .hasWatchApp) ?? false
        hasPlugIns = try container.decodeIfPresent(Bool.self, forKey: .hasPlugIns) ?? false
        fileSize = try container.decode(Int64.self, forKey: .fileSize)
        importedAt = try container.decode(Date.self, forKey: .importedAt)
        isFileCleaned = try container.decodeIfPresent(Bool.self, forKey: .isFileCleaned) ?? false
        cleanedAt = try container.decodeIfPresent(Date.self, forKey: .cleanedAt)
    }

    /// 格式化展示文件体积（如 64.2 MB）
    var formattedFileSize: String {
        ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }
}

/// 已签名 IPA 记录模型
struct SignedIPARecord: Identifiable, Codable, Hashable, Sendable {
    let id: UUID
    /// 应用显示名称
    var appName: String
    /// 重签后的 Bundle ID
    var bundleID: String
    /// 版本号
    var version: String
    /// 本地签名后的 IPA 文件名
    var ipaFileName: String
    /// IPA 文件大小（字节）
    var fileSize: Int64
    /// 使用的证书名称
    var certificateName: String
    /// 签名完成时间
    var signedAt: Date
    /// 关联的导入源 IPA 记录 ID（用于安装完成后联动清理源包并置灰）
    var sourceImportedID: UUID?
    /// 本地重签包体是否已在安装完成后自动清理
    var isFileCleaned: Bool
    /// 自动清理时间
    var cleanedAt: Date?

    enum CodingKeys: String, CodingKey {
        case id
        case appName
        case bundleID
        case version
        case ipaFileName
        case fileSize
        case certificateName
        case signedAt
        case sourceImportedID
        case isFileCleaned
        case cleanedAt
    }

    init(
        id: UUID,
        appName: String,
        bundleID: String,
        version: String,
        ipaFileName: String,
        fileSize: Int64,
        certificateName: String,
        signedAt: Date,
        sourceImportedID: UUID? = nil,
        isFileCleaned: Bool = false,
        cleanedAt: Date? = nil
    ) {
        self.id = id
        self.appName = appName
        self.bundleID = bundleID
        self.version = version
        self.ipaFileName = ipaFileName
        self.fileSize = fileSize
        self.certificateName = certificateName
        self.signedAt = signedAt
        self.sourceImportedID = sourceImportedID
        self.isFileCleaned = isFileCleaned
        self.cleanedAt = cleanedAt
    }

    /// 兼容旧版 signed_records.json 的解码器
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        appName = try container.decode(String.self, forKey: .appName)
        bundleID = try container.decode(String.self, forKey: .bundleID)
        version = try container.decode(String.self, forKey: .version)
        ipaFileName = try container.decode(String.self, forKey: .ipaFileName)
        fileSize = try container.decode(Int64.self, forKey: .fileSize)
        certificateName = try container.decode(String.self, forKey: .certificateName)
        signedAt = try container.decode(Date.self, forKey: .signedAt)
        sourceImportedID = try container.decodeIfPresent(UUID.self, forKey: .sourceImportedID)
        isFileCleaned = try container.decodeIfPresent(Bool.self, forKey: .isFileCleaned) ?? false
        cleanedAt = try container.decodeIfPresent(Date.self, forKey: .cleanedAt)
    }

    /// 格式化展示文件体积（如 38.4 MB）
    var formattedFileSize: String {
        ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
    }
}
