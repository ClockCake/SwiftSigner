import Foundation
import Network
import UIKit

/// 本地回环 OTA 安装异常定义
enum LocalOTAInstallError: LocalizedError {
    case invalidServerURL
    case missingLocalIPA
    case listenerStartFailed(String)
    case invalidInstallURL

    var errorDescription: String? {
        switch self {
        case .invalidServerURL:
            return "本地安装服务不可用，可在已签应用列表中导出 IPA。"
        case .missingLocalIPA:
            return "本地已签名 IPA 文件不存在，可能已被清理，请重新签名。"
        case .listenerStartFailed(let reason):
            return "启动本机回环安装服务失败：\(reason)"
        case .invalidInstallURL:
            return "生成的系统安装链接无效。"
        }
    }
}

/// 编码至 /dl/local/:payload/manifest.plist 的免上传清单元数据
private struct LocalManifestPayload: Encodable {
    let bundleId: String
    let version: String
    let title: String
    let port: UInt16
    let token: String
}

/// 手机端本地回环 OTA 直装引擎：
/// 在 App 内启动仅监听 127.0.0.1 的微型 HTTP/1.1（含 Range 分段）文件流服务，
/// 配合远端 HTTPS 动态返回 1KB manifest.plist，实现零 IPA 上传、本机内存级极速安装。
final class LocalOTAInstaller: @unchecked Sendable {
    /// 会话和各个并发请求的传输进度只在 serverQueue 上读写。
    private final class HostedItem: @unchecked Sendable {
        let token: String
        let fileURL: URL
        let onSessionEnded: (@Sendable () -> Void)?
        var onCompleted: (@Sendable () -> Void)?
        var sentRanges = RangeSet<Int64>()
        var expiresAt = DispatchTime.now() + LocalOTAInstaller.idleTimeoutSeconds

        init(token: String, fileURL: URL, onSessionEnded: (@Sendable () -> Void)?,
             onCompleted: @escaping @Sendable () -> Void) {
            self.token = token
            self.fileURL = fileURL
            self.onSessionEnded = onSessionEnded
            self.onCompleted = onCompleted
        }
    }

    private enum ByteRangeDecision {
        case full(length: Int64)
        case partial(start: Int64, end: Int64, total: Int64)
        case unsatisfiable(total: Int64)
    }

    private static let streamChunkSize = 256 * 1024
    private static let maxHeaderBytes = 16 * 1024
    private static let idleTimeoutSeconds: TimeInterval = 180
    private static let postCompleteGraceSeconds: TimeInterval = 12
    private static let unreservedQueryChars = CharacterSet(
        charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~"
    )

    private let serverQueue = DispatchQueue(label: "com.swiftsigner.local-ota-server", qos: .userInitiated)
    private var listener: NWListener?
    private var listeningPort: UInt16?
    private var hostedItems: [String: HostedItem] = [:]
    private var idleShutdownWorkItem: DispatchWorkItem?
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid

    deinit {
        listener?.cancel()
        for item in hostedItems.values { item.onSessionEnded?() }
    }

    /// 准备本地回环安装会话并返回可直接拉起系统弹窗的 itms-services:// URL（零网络预请求、零包体上传）
    func prepareInstallURL(
        ipaFileURL: URL,
        record: SignedIPARecord,
        serverBaseURL: String,
        onSessionEnded: (@Sendable () -> Void)? = nil,
        onIPADownloaded: @escaping @Sendable () -> Void
    ) async throws -> URL {
        let trimmedBase = serverBaseURL
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))

        guard
            !trimmedBase.isEmpty,
            trimmedBase.lowercased().hasPrefix("https://"),
            URL(string: trimmedBase)?.host != nil
        else {
            throw LocalOTAInstallError.invalidServerURL
        }

        guard FileManager.default.fileExists(atPath: ipaFileURL.path) else {
            throw LocalOTAInstallError.missingLocalIPA
        }

        let token = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let item = HostedItem(
            token: token,
            fileURL: ipaFileURL,
            onSessionEnded: onSessionEnded,
            onCompleted: onIPADownloaded
        )
        let port = try await ensureLoopbackListenerRunning(item)
        await beginOrRefreshBackgroundKeepAlive()

        let payload = LocalManifestPayload(
            bundleId: record.bundleID,
            version: record.buildVersion,
            title: record.appName,
            port: port,
            token: token
        )

        let payloadData = try JSONEncoder().encode(payload)
        let encodedPayload = payloadData.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")

        let manifestURLString = "\(trimmedBase)/dl/local/\(encodedPayload)/manifest.plist"
        guard
            let encodedManifestURL = manifestURLString.addingPercentEncoding(withAllowedCharacters: Self.unreservedQueryChars),
            let installURL = URL(string: "itms-services://?action=download-manifest&url=\(encodedManifestURL)")
        else {
            throw LocalOTAInstallError.invalidInstallURL
        }

        return installURL
    }

    // MARK: - 本地回环监听器生命周期

    private func ensureLoopbackListenerRunning(_ item: HostedItem) async throws -> UInt16 {
        try await withCheckedThrowingContinuation { continuation in
            serverQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(throwing: LocalOTAInstallError.listenerStartFailed("实例已释放"))
                    return
                }

                self.hostedItems[item.token] = item
                self.scheduleExpiryLocked()

                if let existingListener = self.listener,
                   case .ready = existingListener.state,
                   let port = self.listeningPort,
                   port >= 1024 {
                    continuation.resume(returning: port)
                    return
                }

                self.listener?.cancel()
                self.listener = nil
                self.listeningPort = nil

                do {
                    let params = NWParameters.tcp
                    params.acceptLocalOnly = true
                    params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)

                    let newListener = try NWListener(using: params)
                    var resumed = false

                    newListener.stateUpdateHandler = { [weak self, weak newListener] state in
                        guard let self else { return }
                        switch state {
                        case .ready:
                            guard !resumed else { return }
                            if let assignedPort = newListener?.port?.rawValue, assignedPort >= 1024 {
                                resumed = true
                                self.listeningPort = assignedPort
                                continuation.resume(returning: assignedPort)
                            } else {
                                resumed = true
                                self.stopServerLocked()
                                continuation.resume(throwing: LocalOTAInstallError.listenerStartFailed("未能分配有效本地回环端口"))
                            }
                        case .failed(let error):
                            if !resumed {
                                resumed = true
                                continuation.resume(throwing: LocalOTAInstallError.listenerStartFailed(error.localizedDescription))
                            }
                            if self.listener === newListener {
                                self.stopServerLocked()
                            }
                        case .cancelled:
                            if !resumed {
                                resumed = true
                                self.hostedItems.removeValue(forKey: item.token)?.onSessionEnded?()
                                continuation.resume(throwing: LocalOTAInstallError.listenerStartFailed("监听器已取消"))
                            }
                        default:
                            break
                        }
                    }

                    newListener.newConnectionHandler = { [weak self] connection in
                        self?.handleIncomingConnection(connection)
                    }

                    self.listener = newListener
                    newListener.start(queue: self.serverQueue)
                } catch {
                    self.stopServerLocked()
                    continuation.resume(throwing: LocalOTAInstallError.listenerStartFailed(error.localizedDescription))
                }
            }
        }
    }

    private func scheduleExpiryLocked() {
        idleShutdownWorkItem?.cancel()
        guard let deadline = hostedItems.values.map(\.expiresAt).min() else {
            stopServerLocked()
            return
        }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let now = DispatchTime.now()
            for (token, item) in self.hostedItems where item.expiresAt <= now {
                self.hostedItems.removeValue(forKey: token)?.onSessionEnded?()
            }
            self.scheduleExpiryLocked()
        }
        idleShutdownWorkItem = work
        serverQueue.asyncAfter(deadline: deadline, execute: work)
    }

    private func stopServerLocked() {
        idleShutdownWorkItem?.cancel()
        idleShutdownWorkItem = nil
        listener?.cancel()
        listener = nil
        listeningPort = nil
        for item in hostedItems.values { item.onSessionEnded?() }
        hostedItems.removeAll()
        endBackgroundKeepAlive()
    }

    // MARK: - 后台短时保活（确保切回桌面看安装进度时本地回环流不中断）

    @MainActor
    private func beginOrRefreshBackgroundKeepAlive() {
        if backgroundTaskID != .invalid {
            UIApplication.shared.endBackgroundTask(backgroundTaskID)
            backgroundTaskID = .invalid
        }
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "com.swiftsigner.local-ota-install") { [weak self] in
            guard let self else { return }
            self.serverQueue.async {
                self.stopServerLocked()
            }
        }
    }

    private func endBackgroundKeepAlive() {
        Task { @MainActor [weak self] in
            guard let self, self.backgroundTaskID != .invalid else { return }
            UIApplication.shared.endBackgroundTask(self.backgroundTaskID)
            self.backgroundTaskID = .invalid
        }
    }

    // MARK: - HTTP/1.1 请求解析与 Range 流式响应

    private func handleIncomingConnection(_ connection: NWConnection) {
        connection.start(queue: serverQueue)
        receiveHTTPHeader(on: connection, accumulated: Data())
    }

    private func receiveHTTPHeader(on connection: NWConnection, accumulated: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] chunk, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }

            if error != nil {
                connection.cancel()
                return
            }

            var buffer = accumulated
            if let chunk, !chunk.isEmpty {
                buffer.append(chunk)
            }

            let delimiter = Data([13, 10, 13, 10]) // \r\n\r\n
            if let headerRange = buffer.range(of: delimiter) {
                let headerData = buffer.subdata(in: 0..<headerRange.lowerBound)
                self.processHTTPRequest(headerData: headerData, on: connection)
                return
            }

            if isComplete || buffer.count > Self.maxHeaderBytes {
                self.sendSimpleResponse(status: "400 Bad Request", body: "Bad Request", on: connection)
                return
            }

            self.receiveHTTPHeader(on: connection, accumulated: buffer)
        }
    }

    private func processHTTPRequest(headerData: Data, on connection: NWConnection) {
        guard let headerText = String(data: headerData, encoding: .utf8) else {
            sendSimpleResponse(status: "400 Bad Request", body: "Invalid Encoding", on: connection)
            return
        }

        let lines = headerText.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else {
            sendSimpleResponse(status: "400 Bad Request", body: "Empty Request", on: connection)
            return
        }

        let parts = requestLine.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
        guard parts.count >= 2 else {
            sendSimpleResponse(status: "400 Bad Request", body: "Malformed Request Line", on: connection)
            return
        }

        let method = String(parts[0]).uppercased()
        let rawTarget = String(parts[1])
        let cleanPath = rawTarget.split(separator: "?", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? rawTarget

        if cleanPath == "/health" {
            sendSimpleResponse(status: "200 OK", body: "ok", on: connection)
            return
        }

        guard method == "GET" || method == "HEAD" else {
            sendSimpleResponse(status: "405 Method Not Allowed", body: "Method Not Allowed", on: connection)
            return
        }

        // 匹配路径 /<token>/app.ipa
        let segments = cleanPath.split(separator: "/", omittingEmptySubsequences: true)
        guard
            segments.count == 2,
            segments[1].lowercased() == "app.ipa"
        else {
            sendSimpleResponse(status: "404 Not Found", body: "Not Found", on: connection)
            return
        }

        let token = String(segments[0]).lowercased()
        guard let item = hostedItems[token] else {
            sendSimpleResponse(status: "404 Not Found", body: "Session Expired", on: connection)
            return
        }

        guard
            FileManager.default.fileExists(atPath: item.fileURL.path),
            let attrs = try? FileManager.default.attributesOfItem(atPath: item.fileURL.path),
            let totalSizeNum = attrs[.size] as? NSNumber
        else {
            sendSimpleResponse(status: "404 Not Found", body: "IPA Missing", on: connection)
            return
        }

        let totalSize = totalSizeNum.int64Value
        guard totalSize > 0 else {
            sendSimpleResponse(status: "404 Not Found", body: "Empty IPA", on: connection)
            return
        }

        item.expiresAt = .now() + Self.idleTimeoutSeconds

        var rangeHeaderValue: String?
        for line in lines.dropFirst() {
            if let colonIdx = line.firstIndex(of: ":") {
                let key = line[..<colonIdx].trimmingCharacters(in: .whitespaces).lowercased()
                if key == "range" {
                    rangeHeaderValue = line[line.index(after: colonIdx)...].trimmingCharacters(in: .whitespaces)
                    break
                }
            }
        }

        let decision = Self.evaluateByteRange(rangeHeader: rangeHeaderValue, totalSize: totalSize)
        switch decision {
        case .unsatisfiable(let total):
            let header = [
                "HTTP/1.1 416 Range Not Satisfiable",
                "Content-Range: bytes */\(total)",
                "Content-Length: 0",
                "Connection: close",
                "\r\n"
            ].joined(separator: "\r\n")
            connection.send(content: header.data(using: .utf8), isComplete: true, completion: .contentProcessed { _ in
                connection.cancel()
            })

        case .full(let length):
            let header = [
                "HTTP/1.1 200 OK",
                "Content-Type: application/octet-stream",
                "Content-Length: \(length)",
                "Accept-Ranges: bytes",
                "Cache-Control: no-store",
                "Connection: close",
                "\r\n"
            ].joined(separator: "\r\n")

            if method == "HEAD" {
                connection.send(content: header.data(using: .utf8), isComplete: true, completion: .contentProcessed { _ in
                    connection.cancel()
                })
                return
            }

            streamFileRange(
                item: item,
                headerData: Data(header.utf8),
                startOffset: 0,
                byteCount: length,
                totalSize: totalSize,
                on: connection
            )

        case .partial(let start, let end, let total):
            let length = end - start + 1
            let header = [
                "HTTP/1.1 206 Partial Content",
                "Content-Type: application/octet-stream",
                "Content-Length: \(length)",
                "Content-Range: bytes \(start)-\(end)/\(total)",
                "Accept-Ranges: bytes",
                "Cache-Control: no-store",
                "Connection: close",
                "\r\n"
            ].joined(separator: "\r\n")

            if method == "HEAD" {
                connection.send(content: header.data(using: .utf8), isComplete: true, completion: .contentProcessed { _ in
                    connection.cancel()
                })
                return
            }

            streamFileRange(
                item: item,
                headerData: Data(header.utf8),
                startOffset: start,
                byteCount: length,
                totalSize: total,
                on: connection
            )
        }
    }

    private func streamFileRange(
        item: HostedItem,
        headerData: Data,
        startOffset: Int64,
        byteCount: Int64,
        totalSize: Int64,
        on connection: NWConnection
    ) {
        let fileHandle: FileHandle
        do {
            fileHandle = try FileHandle(forReadingFrom: item.fileURL)
            if startOffset > 0 {
                try fileHandle.seek(toOffset: UInt64(startOffset))
            }
        } catch {
            sendSimpleResponse(status: "500 Internal Server Error", body: "Read Error", on: connection)
            return
        }

        connection.send(content: headerData, isComplete: false, completion: .contentProcessed { [weak self] error in
            guard let self else {
                try? fileHandle.close()
                connection.cancel()
                return
            }
            if error != nil {
                try? fileHandle.close()
                connection.cancel()
                return
            }
            self.sendNextFileChunk(
                fileHandle: fileHandle,
                remaining: byteCount,
                item: item,
                range: startOffset..<(startOffset + byteCount),
                totalSize: totalSize,
                on: connection
            )
        })
    }

    private func sendNextFileChunk(
        fileHandle: FileHandle,
        remaining: Int64,
        item: HostedItem,
        range: Range<Int64>,
        totalSize: Int64,
        on connection: NWConnection
    ) {
        guard hostedItems[item.token] === item else {
            try? fileHandle.close()
            connection.cancel()
            return
        }
        item.expiresAt = .now() + Self.idleTimeoutSeconds
        if remaining <= 0 {
            try? fileHandle.close()
            connection.send(content: nil, isComplete: true, completion: .contentProcessed { [weak self] error in
                connection.cancel()
                guard let self, error == nil, self.hostedItems[item.token] === item else { return }
                self.recordTransferLocked(item, range: range, totalSize: totalSize)
            })
            return
        }

        let toRead = Int(min(Int64(Self.streamChunkSize), remaining))
        let dataChunk: Data
        do {
            dataChunk = try fileHandle.read(upToCount: toRead) ?? Data()
        } catch {
            try? fileHandle.close()
            connection.cancel()
            return
        }

        if dataChunk.isEmpty {
            try? fileHandle.close()
            connection.cancel()
            return
        }

        let nextRemaining = remaining - Int64(dataChunk.count)
        connection.send(content: dataChunk, isComplete: false, completion: .contentProcessed { [weak self] error in
            guard let self else {
                try? fileHandle.close()
                connection.cancel()
                return
            }
            if error != nil {
                try? fileHandle.close()
                connection.cancel()
                return
            }
            self.sendNextFileChunk(
                fileHandle: fileHandle,
                remaining: nextRemaining,
                item: item,
                range: range,
                totalSize: totalSize,
                on: connection
            )
        })
    }

    private func recordTransferLocked(_ item: HostedItem, range: Range<Int64>, totalSize: Int64) {
        // 安装器可能先读取 ZIP 尾部。只统计已成功发完的响应，并合并乱序和重复请求。
        if let completed = item.onCompleted {
            item.sentRanges.insert(contentsOf: range)
            guard item.sentRanges.ranges.first == 0..<totalSize else { return }
            item.onCompleted = nil
            completed()
        }

        // 自更新的临时包留到整个会话过期，允许系统重新请求。
        if item.onSessionEnded == nil {
            item.expiresAt = .now() + Self.postCompleteGraceSeconds
            scheduleExpiryLocked()
        }
    }

    private func sendSimpleResponse(status: String, body: String, on connection: NWConnection) {
        let bodyData = Data(body.utf8)
        let header = [
            "HTTP/1.1 \(status)",
            "Content-Type: text/plain; charset=utf-8",
            "Content-Length: \(bodyData.count)",
            "Connection: close",
            "\r\n"
        ].joined(separator: "\r\n")
        var payload = Data(header.utf8)
        payload.append(bodyData)
        connection.send(content: payload, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
        })
    }

    // MARK: - Range 解析辅助（兼容 iOS itunesstored 的 bytes=0-1 探测与分段拉取）

    private static func evaluateByteRange(rangeHeader: String?, totalSize: Int64) -> ByteRangeDecision {
        guard let raw = rangeHeader?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return .full(length: totalSize)
        }

        guard raw.lowercased().hasPrefix("bytes=") else {
            return .full(length: totalSize)
        }

        let spec = raw.dropFirst("bytes=".count)
        // 多段 Range 回退整包响应
        if spec.contains(",") {
            return .full(length: totalSize)
        }

        let parts = spec.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2 else {
            return .full(length: totalSize)
        }

        let startStr = String(parts[0]).trimmingCharacters(in: .whitespaces)
        let endStr = String(parts[1]).trimmingCharacters(in: .whitespaces)

        if startStr.isEmpty {
            guard let suffixLen = Int64(endStr), suffixLen > 0 else {
                return .unsatisfiable(total: totalSize)
            }
            let start = max(0, totalSize - suffixLen)
            return .partial(start: start, end: totalSize - 1, total: totalSize)
        }

        guard let start = Int64(startStr), start >= 0 else {
            return .unsatisfiable(total: totalSize)
        }

        if start >= totalSize {
            return .unsatisfiable(total: totalSize)
        }

        if endStr.isEmpty {
            return .partial(start: start, end: totalSize - 1, total: totalSize)
        }

        guard let parsedEnd = Int64(endStr), parsedEnd >= start else {
            return .unsatisfiable(total: totalSize)
        }

        let clampedEnd = min(parsedEnd, totalSize - 1)
        return .partial(start: start, end: clampedEnd, total: totalSize)
    }

}
