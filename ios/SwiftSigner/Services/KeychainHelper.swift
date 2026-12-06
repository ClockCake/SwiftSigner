import Foundation
import Security

/// Keychain 访问异常定义
enum KeychainError: LocalizedError {
    case saveFailed(OSStatus)
    case readFailed(OSStatus)
    case unexpectedData

    var errorDescription: String? {
        switch self {
        case .saveFailed(let status):
            return "无法将证书密码安全写入系统钥匙串（错误码：\(status)）。"
        case .readFailed(let status):
            return "无法从系统钥匙串读取证书密码（错误码：\(status)）。"
        case .unexpectedData:
            return "系统钥匙串中的密码数据格式异常。"
        }
    }
}

/// 基于 iOS 系统 Keychain 的安全凭据存取服务（避免明文存储 P12 密码）
enum KeychainHelper {
    private static let serviceName = "com.swiftsigner.certificate.p12password"

    /// 保存或更新指定证书 UUID 对应的 P12 密码
    static func savePassword(_ password: String, for certificateID: UUID) throws {
        let account = certificateID.uuidString
        let passwordData = Data(password.utf8)

        let baseQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account
        ]

        // 若已存在旧条目则先删除再写入
        SecItemDelete(baseQuery as CFDictionary)

        var addQuery = baseQuery
        addQuery[kSecValueData as String] = passwordData
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly

        let status = SecItemAdd(addQuery as CFDictionary, nil)
        guard status == errSecSuccess else {
            throw KeychainError.saveFailed(status)
        }
    }

    /// 读取指定证书 UUID 对应的 P12 密码
    static func readPassword(for certificateID: UUID) throws -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: certificateID.uuidString,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)

        if status == errSecItemNotFound {
            return ""
        }
        guard status == errSecSuccess else {
            throw KeychainError.readFailed(status)
        }
        guard let data = result as? Data, let password = String(data: data, encoding: .utf8) else {
            throw KeychainError.unexpectedData
        }
        return password
    }

    /// 删除指定证书 UUID 对应的钥匙串记录
    static func deletePassword(for certificateID: UUID) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: certificateID.uuidString
        ]
        SecItemDelete(query as CFDictionary)
    }
}
