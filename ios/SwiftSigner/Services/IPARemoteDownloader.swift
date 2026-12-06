import Foundation

/// 远程 IPA 下载进度快照
struct IPADownloadProgress: Sendable, Equatable {
    let receivedBytes: Int64
    let expectedBytes: Int64

    /// 0.0 ~ 1.0 的进度值；若服务端未返回 Content-Length 则为 nil（展示不确定进度环）
    var fractionCompleted: Double? {
        guard expectedBytes > 0 else { return nil }
        return min(1.0, max(0.0, Double(receivedBytes) / Double(expectedBytes)))
    }

    var formattedProgressText: String {
        let receivedText = ByteCountFormatter.string(fromByteCount: receivedBytes, countStyle: .file)
        if expectedBytes > 0 {
            let totalText = ByteCountFormatter.string(fromByteCount: expectedBytes, countStyle: .file)
            let pct = Int((fractionCompleted ?? 0) * 100)
            return "\(receivedText) / \(totalText) (\(pct)%)"
        }
        return "已下载 \(receivedText)"
    }
}

/// 远程下载结果（落盘后的临时文件 URL 与推断出的原始文件名）
struct IPADownloadResult: Sendable {
    let localTempFileURL: URL
    let suggestedFileName: String
}

/// 远程 IPA 下载异常定义
enum IPADownloadError: LocalizedError {
    case emptyURL
    case invalidURL
    case unsupportedScheme
    case httpError(Int)
    case htmlPageInsteadOfArchive
    case notValidZipArchive
    case fileTooLarge(Int64)
    case cancelled
    case networkFailure(String)

    var errorDescription: String? {
        switch self {
        case .emptyURL:
            return "请输入远程 IPA 下载链接。"
        case .invalidURL:
            return "下载链接格式无效，请检查是否包含多余字符。"
        case .unsupportedScheme:
            return "仅支持 http:// 或 https:// 协议的下载直链。"
        case .httpError(let code):
            return "远程服务器返回异常状态码（HTTP \(code)），请确认链接有效且可直接访问。"
        case .htmlPageInsteadOfArchive:
            return "该链接返回的是网页而非 IPA 安装包，请填写直接指向 .ipa 文件的下载直链（而非网盘分享页）。"
        case .notValidZipArchive:
            return "下载到的文件不是有效的 IPA 压缩包（文件头校验未通过）。"
        case .fileTooLarge(let maxBytes):
            let limit = ByteCountFormatter.string(fromByteCount: maxBytes, countStyle: .file)
            return "远程文件体积超过安全上限（\(limit)），已中止下载。"
        case .cancelled:
            return "已取消远程 IPA 下载。"
        case .networkFailure(let detail):
            return "远程下载失败：\(detail)"
        }
    }
}

/// 基于 URLSessionDownloadDelegate 的流式远程 IPA 下载服务（零内存峰值，支持实时进度回调与取消）
final class IPARemoteDownloader {
    /// 单个远程 IPA 最大允许体积（4 GB）
    static let maxAllowedBytes: Int64 = 4 * 1024 * 1024 * 1024

    /// 规范化并校验用户输入的下载链接字符串
    static func normalizeAndValidateURL(_ rawInput: String) throws -> URL {
        var trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw IPADownloadError.emptyURL
        }

        // 若用户未输入协议头，默认补全 https://
        if !trimmed.contains("://") {
            trimmed = "https://\(trimmed)"
        }

        let resolvedURL: URL?
        if let direct = URL(string: trimmed) {
            resolvedURL = direct
        } else if let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed),
                  let fallback = URL(string: encoded) {
            resolvedURL = fallback
        } else {
            resolvedURL = nil
        }

        guard let url = resolvedURL, url.host?.isEmpty == false else {
            throw IPADownloadError.invalidURL
        }

        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw IPADownloadError.unsupportedScheme
        }

        return url
    }

    /// 流式下载远程 IPA 到临时目录并校验 ZIP/IPA 文件头
    func downloadIPA(
        from rawURLString: String,
        progressHandler: (@Sendable (IPADownloadProgress) -> Void)? = nil
    ) async throws -> IPADownloadResult {
        let targetURL = try Self.normalizeAndValidateURL(rawURLString)

        var request = URLRequest(url: targetURL)
        request.httpMethod = "GET"
        request.timeoutInterval = 45
        request.setValue(
            "SwiftPlume/1.0 (iOS; IPA Downloader)",
            forHTTPHeaderField: "User-Agent"
        )

        let delegate = DownloadSessionDelegate(
            maxBytes: Self.maxAllowedBytes,
            progressHandler: progressHandler
        )

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 45
        config.timeoutIntervalForResource = 3600
        config.waitsForConnectivity = true
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(request: request, in: session, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel()
        }
    }

    /// 检查文件前 4 字节是否为 ZIP 容器魔数（PK\x03\x04 / PK\x05\x06 / PK\x07\x08）
    fileprivate static func validateZipMagicHeader(at fileURL: URL) throws {
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer {
            try? handle.close()
        }
        guard let header = try handle.read(upToCount: 64), header.count >= 4 else {
            throw IPADownloadError.notValidZipArchive
        }

        let b0 = header[header.startIndex]
        let b1 = header[header.index(header.startIndex, offsetBy: 1)]
        let b2 = header[header.index(header.startIndex, offsetBy: 2)]
        let b3 = header[header.index(header.startIndex, offsetBy: 3)]

        let isPKZip = (b0 == 0x50 && b1 == 0x4B) && (
            (b2 == 0x03 && b3 == 0x04) ||
            (b2 == 0x05 && b3 == 0x06) ||
            (b2 == 0x07 && b3 == 0x08)
        )

        if !isPKZip {
            // 判断是否误下载到了 HTML 网页
            if let snippet = String(data: header, encoding: .utf8)?.lowercased(),
               snippet.contains("<!doctype html") || snippet.contains("<html") {
                throw IPADownloadError.htmlPageInsteadOfArchive
            }
            throw IPADownloadError.notValidZipArchive
        }
    }

    /// 推断可读的 .ipa 文件名
    fileprivate static func resolveSuggestedFileName(response: URLResponse?, sourceURL: URL) -> String {
        var candidate = response?.suggestedFilename?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if candidate.isEmpty || candidate == "unknown" {
            candidate = sourceURL.lastPathComponent
        }
        candidate = candidate.removingPercentEncoding ?? candidate
        // 清理路径非法字符
        let invalidChars = CharacterSet(charactersIn: "/\\:?%*|\"<>")
        candidate = candidate.components(separatedBy: invalidChars).joined(separator: "_")

        if candidate.isEmpty || candidate == "_" {
            candidate = "remote_download.ipa"
        } else if candidate.lowercased().hasSuffix(".ipa") == false {
            candidate += ".ipa"
        }
        return candidate
    }
}

/// 内部 URLSession 下载代理（线程安全地管理续体恢复、体积熔断与临时文件搬运）
private final class DownloadSessionDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private let maxBytes: Int64
    private let progressHandler: (@Sendable (IPADownloadProgress) -> Void)?

    private var continuation: CheckedContinuation<IPADownloadResult, Error>?
    private weak var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var hasCompleted = false
    private var abortError: Error?

    init(
        maxBytes: Int64,
        progressHandler: (@Sendable (IPADownloadProgress) -> Void)?
    ) {
        self.maxBytes = maxBytes
        self.progressHandler = progressHandler
    }

    func start(
        request: URLRequest,
        in session: URLSession,
        continuation: CheckedContinuation<IPADownloadResult, Error>
    ) {
        lock.lock()
        self.session = session
        self.continuation = continuation
        let downloadTask = session.downloadTask(with: request)
        self.task = downloadTask
        lock.unlock()

        downloadTask.resume()
    }

    func cancel() {
        lock.lock()
        let currentTask = task
        lock.unlock()
        currentTask?.cancel()
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        if (totalBytesExpectedToWrite > maxBytes) || (totalBytesWritten > maxBytes) {
            lock.lock()
            if abortError == nil {
                abortError = IPADownloadError.fileTooLarge(maxBytes)
            }
            lock.unlock()
            downloadTask.cancel()
            return
        }

        progressHandler?(
            IPADownloadProgress(
                receivedBytes: totalBytesWritten,
                expectedBytes: totalBytesExpectedToWrite
            )
        )
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didFinishDownloadingTo location: URL
    ) {
        // 注意：didFinishDownloadingTo 返回后系统会立即清理 location，必须在此同步移走文件
        let response = downloadTask.response
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            finish(with: .failure(IPADownloadError.httpError(http.statusCode)))
            return
        }

        if let mime = (response as? HTTPURLResponse)?.mimeType?.lowercased(),
           mime.contains("text/html") {
            // 先检查魔数，部分对象存储可能错误返回 content-type，若魔数是合法 ZIP 仍放行
            do {
                try IPARemoteDownloader.validateZipMagicHeader(at: location)
            } catch {
                finish(with: .failure(IPADownloadError.htmlPageInsteadOfArchive))
                return
            }
        }

        let stagedURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("remote_ipa_\(UUID().uuidString).ipa")

        do {
            if FileManager.default.fileExists(atPath: stagedURL.path) {
                try? FileManager.default.removeItem(at: stagedURL)
            }
            try FileManager.default.moveItem(at: location, to: stagedURL)
            try IPARemoteDownloader.validateZipMagicHeader(at: stagedURL)

            let sourceURL = downloadTask.originalRequest?.url ?? downloadTask.currentRequest?.url ?? stagedURL
            let fileName = IPARemoteDownloader.resolveSuggestedFileName(
                response: response,
                sourceURL: sourceURL
            )
            finish(with: .success(IPADownloadResult(localTempFileURL: stagedURL, suggestedFileName: fileName)))
        } catch {
            try? FileManager.default.removeItem(at: stagedURL)
            finish(with: .failure(error))
        }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: Error?
    ) {
        guard let error else { return }

        lock.lock()
        let customAbort = abortError
        lock.unlock()

        if let customAbort {
            finish(with: .failure(customAbort))
            return
        }

        let nsError = error as NSError
        if nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorCancelled {
            finish(with: .failure(IPADownloadError.cancelled))
        } else {
            finish(with: .failure(IPADownloadError.networkFailure(error.localizedDescription)))
        }
    }

    private func finish(with result: Result<IPADownloadResult, Error>) {
        lock.lock()
        guard !hasCompleted else {
            lock.unlock()
            return
        }
        hasCompleted = true
        let cont = continuation
        continuation = nil
        let sess = session
        session = nil
        task = nil
        lock.unlock()

        sess?.finishTasksAndInvalidate()
        cont?.resume(with: result)
    }
}
