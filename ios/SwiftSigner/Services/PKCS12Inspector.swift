import Foundation
import Security

/// P12 证书解析结果（含 X.509 精确起止时间）
struct PKCS12CertificateInfo {
    let subjectCN: String
    let serialNumber: String
    let notBefore: Date
    let notAfter: Date
}

/// P12 证书校验错误
enum PKCS12Error: LocalizedError {
    case wrongPassword
    case parseFailed(String)

    var errorDescription: String? {
        switch self {
        case .wrongPassword:
            return "P12 证书密码错误，请重新核对。"
        case .parseFailed(let detail):
            return detail
        }
    }
}

/// P12 证书校验与 X.509 到期时间读取服务（结合 OpenSSL 3 legacy provider 与 Security 框架）
final class PKCS12Inspector {
    /// 校验 P12 文件密码并提取 X.509 证书有效期（NotBefore / NotAfter）及通用名称
    static func inspect(p12Data: Data, password: String) throws -> PKCS12CertificateInfo {
        do {
            let bridgeInfo = try ZSignBridge.inspectP12Data(p12Data, password: password)
            return PKCS12CertificateInfo(
                subjectCN: bridgeInfo.subjectCN,
                serialNumber: bridgeInfo.serialNumber,
                notBefore: bridgeInfo.notBefore,
                notAfter: bridgeInfo.notAfter
            )
        } catch let nsError as NSError {
            if nsError.code == 2005 {
                throw PKCS12Error.wrongPassword
            }
            throw PKCS12Error.parseFailed(nsError.localizedDescription)
        }
    }

    /// 兼容单纯密码校验调用
    static func validate(p12Data: Data, password: String) throws {
        _ = try inspect(p12Data: p12Data, password: password)
    }
}
