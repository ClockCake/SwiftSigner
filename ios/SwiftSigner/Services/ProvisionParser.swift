import Foundation

/// 描述文件（.mobileprovision）解析结果
struct ProvisionInfo {
    let name: String
    let teamName: String
    let teamID: String
    let appIDName: String
    let applicationIdentifier: String
    let appIDPrefix: String
    let uuid: String
    let creationDate: Date
    let expirationDate: Date
    let provisionedDevices: [String]
    let entitlements: [String: Any]

    /// 是否为通配符描述文件（以 .* 结尾或为 *）
    var isWildcard: Bool {
        applicationIdentifier == "*" || applicationIdentifier.hasSuffix(".*")
    }

    /// 若为显式 App ID，返回去除 TeamID 前缀后的固定 Bundle ID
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
}

/// 描述文件解析错误
enum ProvisionParseError: LocalizedError {
    case invalidFormat
    case plistDecodeFailed

    var errorDescription: String? {
        switch self {
        case .invalidFormat:
            return "无法从描述文件中识别有效的 Plist 数据，请确认 .mobileprovision 文件未损坏。"
        case .plistDecodeFailed:
            return "描述文件内部 Plist 结构解析失败。"
        }
    }
}

/// .mobileprovision 解析服务
/// 描述文件本质是 CMS/PKCS7 签名包裹的 XML Plist，提取 <plist>...</plist> 即可读取有效期、团队与 Entitlements
final class ProvisionParser {
    static func parse(data: Data) throws -> ProvisionInfo {
        guard
            let startTag = "<plist".data(using: .utf8),
            let endTag = "</plist>".data(using: .utf8),
            let startRange = data.range(of: startTag),
            let endRange = data.range(of: endTag, in: startRange.lowerBound..<data.endIndex)
        else {
            throw ProvisionParseError.invalidFormat
        }

        let plistData = data.subdata(in: startRange.lowerBound..<endRange.upperBound)
        guard
            let dict = try PropertyListSerialization.propertyList(
                from: plistData,
                options: [],
                format: nil
            ) as? [String: Any]
        else {
            throw ProvisionParseError.plistDecodeFailed
        }

        let name = dict["Name"] as? String ?? "未命名描述文件"
        let teamName = dict["TeamName"] as? String ?? "未知团队"
        let teamIDs = dict["TeamIdentifier"] as? [String] ?? []
        let teamID = teamIDs.first ?? (dict["ApplicationIdentifierPrefix"] as? [String])?.first ?? ""
        let appIDName = dict["AppIDName"] as? String ?? "*"
        let uuid = dict["UUID"] as? String ?? UUID().uuidString
        let creationDate = dict["CreationDate"] as? Date ?? Date()
        let expirationDate = dict["ExpirationDate"] as? Date ?? Date()
        let devices = dict["ProvisionedDevices"] as? [String] ?? []
        let entitlements = dict["Entitlements"] as? [String: Any] ?? [:]
        let applicationIdentifier = entitlements["application-identifier"] as? String ?? "*"
        let appIDPrefix = applicationIdentifier.firstIndex(of: ".").map { String(applicationIdentifier[..<$0]) }
            ?? (dict["ApplicationIdentifierPrefix"] as? [String])?.first ?? teamID

        return ProvisionInfo(
            name: name,
            teamName: teamName,
            teamID: teamID,
            appIDName: appIDName,
            applicationIdentifier: applicationIdentifier,
            appIDPrefix: appIDPrefix,
            uuid: uuid,
            creationDate: creationDate,
            expirationDate: expirationDate,
            provisionedDevices: devices,
            entitlements: entitlements
        )
    }
}
