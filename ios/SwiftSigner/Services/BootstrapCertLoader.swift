import CryptoKit
import Foundation

/// 网页重签母包时随包注入的预置证书数据包
struct EmbeddedBootstrapPackage {
    let fingerprint: String
    let p12Data: Data
    let provisionData: Data
    let password: String
    let customName: String?
    let relayServerURL: String?
    let relayAppSecret: String?
}

/// bootstrap.json 磁盘序列化结构（AES-256-GCM 封装敏感字段）
private struct BootstrapManifestFile: Decodable {
    let version: Int
    let customName: String?
    let relayServerUrl: String?
    let k: String
    let iv: String
    let tag: String
    let ct: String
}

/// 解密后的敏感凭据载荷
private struct BootstrapSecretPayload: Decodable {
    let password: String
    let relayAppSecret: String?
}

/// 读取并解密网页端重签母包时预置在 App Bundle 内的签名证书（实现打开 App 免二次导入）
enum BootstrapCertLoader {
    private static let directoryName = "EmbeddedBootstrapCert"

    /// 当前 App 安装包内是否携带网页预置证书目录
    static var hasEmbeddedBundle: Bool {
        guard let dirURL = Bundle.main.resourceURL?.appendingPathComponent(directoryName, isDirectory: true) else {
            return false
        }
        let fm = FileManager.default
        return fm.fileExists(atPath: dirURL.appendingPathComponent("bootstrap.p12").path)
            && fm.fileExists(atPath: dirURL.appendingPathComponent("bootstrap.mobileprovision").path)
            && fm.fileExists(atPath: dirURL.appendingPathComponent("bootstrap.json").path)
    }

    /// 读取并利用 AES-256-GCM 解密随包预置的证书、描述文件与服务端配置
    static func loadEmbeddedPackage() throws -> EmbeddedBootstrapPackage? {
        guard
            hasEmbeddedBundle,
            let dirURL = Bundle.main.resourceURL?.appendingPathComponent(directoryName, isDirectory: true)
        else {
            return nil
        }

        let p12Data = try Data(contentsOf: dirURL.appendingPathComponent("bootstrap.p12"))
        let provData = try Data(contentsOf: dirURL.appendingPathComponent("bootstrap.mobileprovision"))
        let manifestData = try Data(contentsOf: dirURL.appendingPathComponent("bootstrap.json"))

        let manifest = try JSONDecoder().decode(BootstrapManifestFile.self, from: manifestData)

        guard
            let keyData = Data(base64Encoded: manifest.k),
            let ivData = Data(base64Encoded: manifest.iv),
            let tagData = Data(base64Encoded: manifest.tag),
            let cipherData = Data(base64Encoded: manifest.ct)
        else {
            return nil
        }

        let symmetricKey = SymmetricKey(data: keyData)
        let nonce = try AES.GCM.Nonce(data: ivData)
        let sealedBox = try AES.GCM.SealedBox(nonce: nonce, ciphertext: cipherData, tag: tagData)
        let decryptedData = try AES.GCM.open(sealedBox, using: symmetricKey)
        let secret = try JSONDecoder().decode(BootstrapSecretPayload.self, from: decryptedData)

        let digest = SHA256.hash(data: p12Data)
        let fingerprint = digest.map { String(format: "%02x", $0) }.joined()

        return EmbeddedBootstrapPackage(
            fingerprint: fingerprint,
            p12Data: p12Data,
            provisionData: provData,
            password: secret.password,
            customName: manifest.customName,
            relayServerURL: manifest.relayServerUrl,
            relayAppSecret: secret.relayAppSecret
        )
    }
}
