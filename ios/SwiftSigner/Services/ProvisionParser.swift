import Foundation

private let networkExtensionKey = "com.apple.developer.networking.networkextension"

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
    let developerCertificates: [Data]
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

    func allows(bundleID: String) -> Bool {
        guard !appIDPrefix.isEmpty, !bundleID.isEmpty, !bundleID.contains("*"),
              let pattern = entitlements["application-identifier"] as? String else { return false }
        let appID = "\(appIDPrefix).\(bundleID)"
        return isWildcard ? appID.hasPrefix(pattern.dropLast()) : appID == pattern
    }

    enum WildcardTarget {
        case app, vpnApp, vpnExtension
    }

    /// 同一份通配符授权可分别生成两个具体签名，扩展只请求自身所需的权限。
    func wildcardEntitlements(bundleID: String, target: WildcardTarget) throws -> [String: Any] {
        guard isWildcard, allows(bundleID: bundleID) else { throw TunnelProvisionError.identity }
        let appID = "\(appIDPrefix).\(bundleID)"
        var result = entitlements
        if target == .vpnExtension {
            result = [:]
            result["com.apple.developer.team-identifier"] = entitlements["com.apple.developer.team-identifier"]
        }
        result["application-identifier"] = appID
        if target != .app {
            guard (entitlements[networkExtensionKey] as? [String])?.contains("packet-tunnel-provider") == true else {
                throw TunnelProvisionError.entitlement
            }
            result[networkExtensionKey] = ["packet-tunnel-provider"]
        }
        if let groups = entitlements["keychain-access-groups"] as? [String] {
            var resolved: [String] = []
            for group in groups {
                let identifier: String
                if group.hasSuffix("*") {
                    guard appID.hasPrefix(group.dropLast()) else { continue }
                    identifier = appID
                } else {
                    guard target != .vpnExtension || group == appID else { continue }
                    identifier = group
                }
                if !resolved.contains(identifier) { resolved.append(identifier) }
            }
            if target != .vpnExtension || !resolved.isEmpty { result["keychain-access-groups"] = resolved }
        }
        return result
    }

    /// 传入独立扩展描述文件时使用双显式 ID，通配符模式则由主描述文件授权两个目标。
    func validateTunnelUpdate(
        extensionProfile: ProvisionInfo?, bundleID: String, certificateDER: Data, now: Date = Date()
    ) throws {
        let tunnel = extensionProfile ?? self
        guard !teamID.isEmpty, teamID == tunnel.teamID, appIDPrefix == tunnel.appIDPrefix,
              isWildcard == (extensionProfile == nil), isWildcard == tunnel.isWildcard,
              allows(bundleID: bundleID), tunnel.allows(bundleID: bundleID + ".PlumeTunnel") else {
            throw TunnelProvisionError.identity
        }
        for profile in [self, extensionProfile].compactMap({ $0 }) {
            guard profile.creationDate <= now, now < profile.expirationDate else {
                throw TunnelProvisionError.validity
            }
            let permissions = profile.entitlements[networkExtensionKey] as? [String]
            guard permissions?.contains("packet-tunnel-provider") == true else {
                throw TunnelProvisionError.entitlement
            }
            guard profile.developerCertificates.contains(certificateDER) else {
                throw TunnelProvisionError.certificate
            }
        }
    }
}

enum TunnelProvisionError: LocalizedError {
    case identity, validity, entitlement, certificate

    var errorDescription: String? {
        switch self {
        case .identity:
            return "内置 VPN 需要覆盖主包和 .PlumeTunnel 扩展的通配符描述文件，或同一团队分别签发的两份显式描述文件。"
        case .validity:
            return "主包或内置 VPN 描述文件不在有效期内。请使用有效的描述文件重新签名。"
        case .entitlement:
            return "主包和内置 VPN 扩展都需要 Packet Tunnel 权限。请在安装网页使用已授权的描述文件覆盖安装。"
        case .certificate:
            return "当前 P12 未获主应用或 VPN 扩展授权。请选用原签名证书，或在安装网页用匹配的描述文件覆盖安装。"
        }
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
            developerCertificates: dict["DeveloperCertificates"] as? [Data] ?? [],
            entitlements: entitlements
        )
    }
}
