import Foundation

/// 自有 HTTPS 后端 OTA 中转响应结构
struct OTARelayResponse: Decodable {
    let success: Bool
    let token: String?
    let installUrl: String?
    let expiresInSeconds: Int?
    let error: String?
}

/// OTA 中转安装异常定义
enum OTARelayError: LocalizedError {
    case invalidServerURL
    case missingLocalIPA
    case serverRejected(String)
    case invalidInstallURL

    var errorDescription: String? {
        switch self {
        case .invalidServerURL:
            return "尚未配置有效的 HTTPS 分发服务器地址，请先前往“设置”页面填写自有域名（如 https://sign.example.com）。"
        case .missingLocalIPA:
            return "本地已签名 IPA 文件不存在，可能已被清理，请重新签名。"
        case .serverRejected(let message):
            return "中转服务器返回错误：\(message)"
        case .invalidInstallURL:
            return "服务器返回的 itms-services 安装链接无效。"
        }
    }
}

/// 将 App 内重签完成的 IPA 流式上传至自有 HTTPS 后端，换取 itms-services:// OTA 安装链接
final class OTARelayClient {
    private let session: URLSession

    init() {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 180
        config.timeoutIntervalForResource = 600
        self.session = URLSession(configuration: config)
    }

    /// 上传重签 IPA 并返回可直接调用的系统 OTA 安装 URL
    func createInstallURL(
        ipaFileURL: URL,
        record: SignedIPARecord,
        serverBaseURL: String,
        appSecret: String
    ) async throws -> URL {
        let trimmedBase = serverBaseURL.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        guard
            !trimmedBase.isEmpty,
            trimmedBase.lowercased().hasPrefix("https://"),
            let endpointURL = URL(string: "\(trimmedBase)/api/relay")
        else {
            throw OTARelayError.invalidServerURL
        }

        guard FileManager.default.fileExists(atPath: ipaFileURL.path) else {
            throw OTARelayError.missingLocalIPA
        }

        // 将 multipart/form-data 流式组装至磁盘临时文件，避免大体积 IPA 一次性读入内存导致闪退
        let boundary = "Boundary-\(UUID().uuidString)"
        let tempBodyURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("relay_upload_\(UUID().uuidString).body")
        defer {
            try? FileManager.default.removeItem(at: tempBodyURL)
        }

        try buildMultipartBodyFile(
            at: tempBodyURL,
            boundary: boundary,
            ipaFileURL: ipaFileURL,
            fields: [
                "bundleId": record.bundleID,
                "version": record.version,
                "title": record.appName
            ]
        )

        var request = URLRequest(url: endpointURL)
        request.httpMethod = "POST"
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        if !appSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            request.setValue(appSecret.trimmingCharacters(in: .whitespacesAndNewlines), forHTTPHeaderField: "X-App-Secret")
        }

        let (responseData, urlResponse) = try await session.upload(for: request, fromFile: tempBodyURL)
        let httpStatus = (urlResponse as? HTTPURLResponse)?.statusCode ?? 500

        let decoded = try? JSONDecoder().decode(OTARelayResponse.self, from: responseData)
        if !(200..<300).contains(httpStatus) || decoded?.success == false {
            let errText = decoded?.error ?? String(data: responseData, encoding: .utf8) ?? "HTTP \(httpStatus)"
            throw OTARelayError.serverRejected(errText)
        }

        guard
            let installString = decoded?.installUrl,
            let installURL = URL(string: installString)
        else {
            throw OTARelayError.invalidInstallURL
        }

        return installURL
    }

    /// 流式写入 multipart 请求体文件（每块 512KB 缓冲拷贝）
    private func buildMultipartBodyFile(
        at destinationURL: URL,
        boundary: String,
        ipaFileURL: URL,
        fields: [String: String]
    ) throws {
        FileManager.default.createFile(atPath: destinationURL.path, contents: nil)
        let writer = try FileHandle(forWritingTo: destinationURL)
        defer {
            try? writer.close()
        }

        for (name, value) in fields {
            var fieldPart = "--\(boundary)\r\n"
            fieldPart += "Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n"
            fieldPart += "\(value)\r\n"
            if let data = fieldPart.data(using: .utf8) {
                try writer.write(contentsOf: data)
            }
        }

        var fileHeader = "--\(boundary)\r\n"
        fileHeader += "Content-Disposition: form-data; name=\"ipa\"; filename=\"app.ipa\"\r\n"
        fileHeader += "Content-Type: application/octet-stream\r\n\r\n"
        if let headerData = fileHeader.data(using: .utf8) {
            try writer.write(contentsOf: headerData)
        }

        let reader = try FileHandle(forReadingFrom: ipaFileURL)
        defer {
            try? reader.close()
        }

        let chunkSize = 512 * 1024
        while let chunk = try reader.read(upToCount: chunkSize), !chunk.isEmpty {
            try writer.write(contentsOf: chunk)
        }

        if let footerData = "\r\n--\(boundary)--\r\n".data(using: .utf8) {
            try writer.write(contentsOf: footerData)
        }
    }
}
