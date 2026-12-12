import Foundation
import UIKit

/// GitHub Release 新版本信息
struct AppReleaseInfo: Equatable, Identifiable {
    let tagName: String
    let version: String
    let title: String
    let notes: String
    let publishedAt: Date?
    let htmlURL: URL
    let ipaDownloadURL: URL
    let ipaFileName: String
    let ipaSizeBytes: Int64

    var id: String { tagName }

    var formattedSize: String {
        guard ipaSizeBytes > 0 else { return "未知大小" }
        return ByteCountFormatter.string(fromByteCount: ipaSizeBytes, countStyle: .file)
    }
}

/// 公开仓库 GitHub Release 自动版本检测 + 端侧重签原地覆盖自更新服务
@MainActor
final class AppUpdateService: ObservableObject {
    static let shared = AppUpdateService()

    /// 公开 GitHub 仓库（owner/repo）
    static let githubRepo = "ClockCake/SwiftSigner"
    /// 自动静默检查最小冷却间隔（30 分钟）
    private static let autoCheckCooldown: TimeInterval = 30 * 60
    private static let ignoredVersionKey = "com.swiftsigner.update.ignoredVersion"
    private static let lastCheckTimeKey = "com.swiftsigner.update.lastCheckTime"

    enum InstallPhase: Equatable {
        case idle
        case downloading(progress: Double, detail: String)
        case signing(progress: Double, detail: String)
        case launchingInstaller
        case awaitingDownload(build: String)
        case transferred(build: String)
        case failed(String)

        var isRunning: Bool {
            switch self {
            case .downloading, .signing, .launchingInstaller:
                return true
            default:
                return false
            }
        }
    }

    @Published private(set) var isChecking = false
    @Published private(set) var availableRelease: AppReleaseInfo?
    @Published private(set) var lastCheckMessage: String?
    @Published private(set) var lastCheckedAt: Date?
    @Published var isShowingUpdateSheet = false
    @Published private(set) var installPhase: InstallPhase = .idle

    private var downloadController: ReleaseDownloadController?
    private var updateTask: Task<Void, Never>?
    private var currentAttempt: UUID?

    var currentVersion: String {
        let raw = (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return raw.isEmpty ? "1.4.1" : raw
    }

    var currentBundleID: String {
        Bundle.main.bundleIdentifier ?? "com.swiftsigner.app"
    }

    var hasAvailableUpdate: Bool {
        availableRelease != nil
    }

    private var ignoredVersion: String? {
        get { UserDefaults.standard.string(forKey: Self.ignoredVersionKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.ignoredVersionKey) }
    }

    private init() {
        let ts = UserDefaults.standard.double(forKey: Self.lastCheckTimeKey)
        if ts > 0 {
            lastCheckedAt = Date(timeIntervalSince1970: ts)
        }
    }

    // MARK: - 版本检查

    /// App 启动或回到前台时自动检查（带 30 分钟冷却，不打扰用户）
    func checkForUpdatesIfNeeded() async {
        guard !isChecking, !installPhase.isRunning else { return }
        if let last = lastCheckedAt, Date().timeIntervalSince(last) < Self.autoCheckCooldown {
            return
        }
        await checkForUpdates(manual: false)
    }

    /// 检查 GitHub Releases 最新版本
    func checkForUpdates(manual: Bool) async {
        guard !isChecking, !installPhase.isRunning else { return }
        isChecking = true
        if manual {
            lastCheckMessage = nil
        }
        defer { isChecking = false }

        do {
            let latest = try await fetchLatestGitHubRelease()
            guard !installPhase.isRunning else { return }
            if latest.ipaDownloadURL != availableRelease?.ipaDownloadURL {
                currentAttempt = nil
                installPhase = .idle
            }
            let now = Date()
            lastCheckedAt = now
            UserDefaults.standard.set(now.timeIntervalSince1970, forKey: Self.lastCheckTimeKey)

            if Self.isVersion(latest.version, newerThan: currentVersion) {
                availableRelease = latest
                lastCheckMessage = "发现新版本 v\(latest.version)"
                if manual || ignoredVersion != latest.version {
                    isShowingUpdateSheet = true
                }
            } else {
                availableRelease = nil
                lastCheckMessage = "当前 v\(currentVersion) 已是最新版本"
            }
        } catch {
            if manual {
                lastCheckMessage = "检查更新失败：\(error.localizedDescription)"
            }
        }
    }

    func ignoreCurrentRelease() {
        if let version = availableRelease?.version {
            ignoredVersion = version
        }
        isShowingUpdateSheet = false
    }

    // MARK: - 原地覆盖自更新流水线

    /// 下载 GitHub Release 母包 → 使用当前证书保持同一 Bundle ID 重签 → 本机回环拉起系统覆盖安装
    func startSelfUpdate(using store: SignerStore) {
        guard !installPhase.isRunning, let release = availableRelease else { return }

        guard let certificate = store.certificates.first(where: { $0.id == store.selectedCertificateID }) ?? store.certificates.first else {
            installPhase = .failed("未找到可用签名证书，请先在「证书」页导入有效证书。")
            return
        }
        guard certificate.status() != .expired else {
            installPhase = .failed("当前默认证书「\(certificate.name)」已过期，请先更换有效证书。")
            return
        }

        // 兜底确保清单服务地址始终有效，无需用户在前端手动填写
        let trimmedRelay = store.relayServerURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedRelay.lowercased().hasPrefix("https://") || trimmedRelay.contains("yourdomain.com") {
            store.relayServerURL = SignerStore.defaultRelayServerURL
        }

        let attempt = UUID()
        currentAttempt = attempt
        installPhase = .downloading(progress: 0, detail: "正在连接 GitHub Release…")
        updateTask = Task { [weak self] in
            guard let self else { return }
            let workDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("selfupdate_\(UUID().uuidString)", isDirectory: true)
            var keepWorkDirForInstall = false

            defer {
                if !keepWorkDirForInstall {
                    try? FileManager.default.removeItem(at: workDir)
                }
                if self.currentAttempt == attempt {
                    self.downloadController = nil
                    self.updateTask = nil
                }
            }

            do {
                try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)

                // 1. 下载最新未签名母包
                try Task.checkCancellation()
                let downloadedIPA = try await downloadReleaseIPA(release: release, into: workDir, attempt: attempt)
                try Task.checkCancellation()

                // 2. 使用本地证书 + 当前 Bundle ID 原地重签
                installPhase = .signing(progress: 0.05, detail: "准备使用证书「\(certificate.name)」重签…")
                let signedRecord = try await store.signSelfUpdateIPA(
                    ipaURL: downloadedIPA,
                    certificate: certificate,
                    expectedVersion: release.version,
                    outputDirectory: workDir
                ) { stage, progress in
                    Task { @MainActor in
                        guard self.currentAttempt == attempt, case .signing = self.installPhase else { return }
                        self.installPhase = .signing(progress: progress, detail: stage.rawValue)
                    }
                }
                try? FileManager.default.removeItem(at: downloadedIPA)
                try Task.checkCancellation()

                let signedIPAURL = workDir.appendingPathComponent(signedRecord.ipaFileName)

                // 3. 本机 127.0.0.1 回环直装，拉起系统覆盖安装弹窗
                installPhase = .launchingInstaller
                let installURL = try await store.prepareSelfUpdateInstallURL(
                    ipaFileURL: signedIPAURL,
                    record: signedRecord,
                    cleanupDirectory: workDir,
                    onSessionEnded: { [weak self] in
                        Task { @MainActor in
                            guard let self, self.currentAttempt == attempt else { return }
                            switch self.installPhase {
                            case .launchingInstaller, .awaitingDownload:
                                self.installPhase = .failed("本次安装会话已结束，系统尚未取完安装包。请重新发起更新。")
                            default:
                                break
                            }
                        }
                    },
                    onIPADownloaded: { [weak self] in
                        Task { @MainActor in
                            guard let self, self.currentAttempt == attempt else { return }
                            self.installPhase = .transferred(build: signedRecord.buildVersion)
                            // 若下次启动仍是旧版本，允许立即检查本次更新。
                            self.lastCheckedAt = nil
                            UserDefaults.standard.removeObject(forKey: Self.lastCheckTimeKey)
                        }
                    }
                )
                keepWorkDirForInstall = true
                try Task.checkCancellation()
                guard case .launchingInstaller = installPhase else { return }
                let opened = await UIApplication.shared.open(installURL)
                guard currentAttempt == attempt, case .launchingInstaller = installPhase else { return }
                installPhase = opened
                    ? .awaitingDownload(build: signedRecord.buildVersion)
                    : .failed("系统未能打开安装链接，请重新发起更新。")
            } catch is CancellationError {
                if currentAttempt == attempt { installPhase = .idle }
            } catch {
                if currentAttempt == attempt { installPhase = .failed(error.localizedDescription) }
            }
        }
    }

    func cancelUpdate() {
        currentAttempt = nil
        downloadController?.cancel()
        downloadController = nil
        updateTask?.cancel()
        updateTask = nil
        installPhase = .idle
    }

    func resetInstallError() {
        if case .failed = installPhase {
            installPhase = .idle
        }
    }

    // MARK: - GitHub API & 下载

    private func fetchLatestGitHubRelease() async throws -> AppReleaseInfo {
        guard let url = URL(string: "https://api.github.com/repos/\(Self.githubRepo)/releases/latest") else {
            throw UpdateError.invalidURL
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        request.setValue("SwiftPlume/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw UpdateError.invalidResponse
        }
        guard (200..<300).contains(http.statusCode) else {
            if http.statusCode == 403 || http.statusCode == 429 {
                // 共享出口 IP 触发 GitHub API 限流时，自动降级到无频率限制的 releases/latest 重定向解析
                return try await fetchLatestReleaseViaRedirect()
            }
            throw UpdateError.httpStatus(http.statusCode)
        }

        let payload = try JSONDecoder().decode(GitHubReleaseDTO.self, from: data)
        guard let ipaAsset = selectIPAAsset(from: payload.assets),
              let downloadURL = URL(string: ipaAsset.browserDownloadURL),
              let htmlURL = URL(string: payload.htmlURL) else {
            throw UpdateError.missingIPAAsset
        }

        let version = Self.normalizeVersion(payload.tagName)
        let publishedAt = payload.publishedAt.flatMap { ISO8601DateFormatter().date(from: $0) }
        return AppReleaseInfo(
            tagName: payload.tagName,
            version: version,
            title: payload.name?.isEmpty == false ? payload.name! : payload.tagName,
            notes: (payload.body ?? "").trimmingCharacters(in: .whitespacesAndNewlines),
            publishedAt: publishedAt,
            htmlURL: htmlURL,
            ipaDownloadURL: downloadURL,
            ipaFileName: ipaAsset.name,
            ipaSizeBytes: ipaAsset.size
        )
    }

    /// 无 API 限流兜底：通过 `releases/latest` 重定向解析最新 tag 与标准母包下载地址
    private func fetchLatestReleaseViaRedirect() async throws -> AppReleaseInfo {
        guard let latestURL = URL(string: "https://github.com/\(Self.githubRepo)/releases/latest") else {
            throw UpdateError.invalidURL
        }
        var request = URLRequest(url: latestURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "HEAD"
        request.setValue("SwiftPlume/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let (_, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse,
              let finalURL = http.url,
              let range = finalURL.path.range(of: "/releases/tag/") else {
            throw UpdateError.rateLimited
        }

        let tagName = String(finalURL.path[range.upperBound...])
            .trimmingCharacters(in: CharacterSet(charactersIn: "/ "))
        guard !tagName.isEmpty else {
            throw UpdateError.invalidResponse
        }

        let fileName = "SwiftSigner-unsigned.ipa"
        guard let ipaURL = URL(string: "https://github.com/\(Self.githubRepo)/releases/download/\(tagName)/\(fileName)") else {
            throw UpdateError.invalidURL
        }

        // 轻量 HEAD 校验资产存在并尝试获取包体大小
        var sizeBytes: Int64 = 0
        var headReq = URLRequest(url: ipaURL, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        headReq.httpMethod = "HEAD"
        if let (_, assetResp) = try? await URLSession.shared.data(for: headReq),
           let assetHTTP = assetResp as? HTTPURLResponse {
            guard (200..<300).contains(assetHTTP.statusCode) else {
                throw UpdateError.missingIPAAsset
            }
            if assetHTTP.expectedContentLength > 0 {
                sizeBytes = assetHTTP.expectedContentLength
            }
        }

        return AppReleaseInfo(
            tagName: tagName,
            version: Self.normalizeVersion(tagName),
            title: "翎签 \(tagName)",
            notes: "",
            publishedAt: nil,
            htmlURL: finalURL,
            ipaDownloadURL: ipaURL,
            ipaFileName: fileName,
            ipaSizeBytes: sizeBytes
        )
    }

    private func selectIPAAsset(from assets: [GitHubAssetDTO]) -> GitHubAssetDTO? {
        let ipaAssets = assets.filter { $0.name.lowercased().hasSuffix(".ipa") }
        return ipaAssets.first { $0.name.lowercased() == "swiftsigner-unsigned.ipa" }
            ?? (ipaAssets.count == 1 ? ipaAssets.first : nil)
    }

    private func downloadReleaseIPA(release: AppReleaseInfo, into directory: URL, attempt: UUID) async throws -> URL {
        let destination = directory.appendingPathComponent(release.ipaFileName)
        let controller = ReleaseDownloadController()
        self.downloadController = controller
        return try await controller.download(
            from: release.ipaDownloadURL,
            to: destination,
            expectedBytes: release.ipaSizeBytes
        ) { [weak self] progress, written, total in
            Task { @MainActor in
                guard let self, self.currentAttempt == attempt, case .downloading = self.installPhase else { return }
                let writtenText = ByteCountFormatter.string(fromByteCount: written, countStyle: .file)
                let totalText = total > 0 ? ByteCountFormatter.string(fromByteCount: total, countStyle: .file) : release.formattedSize
                self.installPhase = .downloading(
                    progress: progress,
                    detail: "正在下载母包：\(writtenText) / \(totalText)"
                )
            }
        }
    }

    // MARK: - 语义版本号比较

    static func normalizeVersion(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if s.hasPrefix("v") || s.hasPrefix("V") {
            s.removeFirst()
        }
        if s.hasPrefix(".") {
            s.removeFirst()
        }
        return s
    }

    /// 语义化比较两个版本号（如 1.10 > 1.2 > 1.1 > 1.0.5）
    static func isVersion(_ candidate: String, newerThan current: String) -> Bool {
        let lhs = numericComponents(normalizeVersion(candidate))
        let rhs = numericComponents(normalizeVersion(current))
        let count = max(lhs.count, rhs.count)
        for i in 0..<count {
            let a = i < lhs.count ? lhs[i] : 0
            let b = i < rhs.count ? rhs[i] : 0
            if a != b {
                return a > b
            }
        }
        return false
    }

    private static func numericComponents(_ version: String) -> [Int] {
        let core = version.split(separator: "-", maxSplits: 1).first.map(String.init) ?? version
        return core.split(separator: ".").map { part in
            Int(part.prefix(while: { $0.isNumber })) ?? 0
        }
    }
}

// MARK: - 内部 DTO 与带进度下载器

private struct GitHubReleaseDTO: Decodable {
    let tagName: String
    let name: String?
    let body: String?
    let htmlURL: String
    let publishedAt: String?
    let assets: [GitHubAssetDTO]

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case body
        case htmlURL = "html_url"
        case publishedAt = "published_at"
        case assets
    }
}

private struct GitHubAssetDTO: Decodable {
    let name: String
    let size: Int64
    let browserDownloadURL: String

    enum CodingKeys: String, CodingKey {
        case name
        case size
        case browserDownloadURL = "browser_download_url"
    }
}

private enum UpdateError: LocalizedError {
    case invalidURL
    case invalidResponse
    case rateLimited
    case httpStatus(Int)
    case missingIPAAsset

    var errorDescription: String? {
        switch self {
        case .invalidURL: return "GitHub 更新地址无效"
        case .invalidResponse: return "服务器返回格式异常"
        case .rateLimited: return "GitHub API 访问受限，请稍后再试"
        case .httpStatus(let code): return "GitHub 返回 HTTP \(code)"
        case .missingIPAAsset: return "最新 Release 中未找到可下载的 .ipa 安装包"
        }
    }
}

private final class ReleaseDownloadController: NSObject, URLSessionDownloadDelegate {
    private let lock = NSLock()
    private var session: URLSession?
    private var task: URLSessionDownloadTask?
    private var destinationURL: URL?
    private var expectedBytes: Int64 = 0
    private var progressHandler: ((Double, Int64, Int64) -> Void)?
    private var continuation: CheckedContinuation<URL, Error>?
    private var finished = false

    func download(
        from url: URL,
        to destination: URL,
        expectedBytes: Int64,
        onProgress: @escaping (Double, Int64, Int64) -> Void
    ) async throws -> URL {
        self.destinationURL = destination
        self.expectedBytes = expectedBytes
        self.progressHandler = onProgress

        return try await withCheckedThrowingContinuation { cont in
            self.continuation = cont
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 30
            config.timeoutIntervalForResource = 600
            let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
            self.session = session
            let task = session.downloadTask(with: url)
            self.task = task
            task.resume()
        }
    }

    func cancel() {
        task?.cancel()
        finish(with: .failure(CancellationError()))
    }

    private func finish(with result: Result<URL, Error>) {
        lock.lock()
        guard !finished else {
            lock.unlock()
            return
        }
        finished = true
        let cont = continuation
        continuation = nil
        let activeSession = session
        session = nil
        task = nil
        lock.unlock()

        activeSession?.invalidateAndCancel()
        switch result {
        case .success(let url): cont?.resume(returning: url)
        case .failure(let error): cont?.resume(throwing: error)
        }
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        let total = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : expectedBytes
        let progress = total > 0 ? min(1.0, max(0.0, Double(totalBytesWritten) / Double(total))) : 0
        progressHandler?(progress, totalBytesWritten, total)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let dest = destinationURL else {
            finish(with: .failure(UpdateError.invalidResponse))
            return
        }
        if let http = downloadTask.response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            finish(with: .failure(UpdateError.httpStatus(http.statusCode)))
            return
        }
        do {
            try? FileManager.default.removeItem(at: dest)
            try FileManager.default.moveItem(at: location, to: dest)
            finish(with: .success(dest))
        } catch {
            finish(with: .failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let error else { return }
        if (error as NSError).code == NSURLErrorCancelled {
            finish(with: .failure(CancellationError()))
        } else {
            finish(with: .failure(error))
        }
    }
}
