import Darwin
import Foundation
import Testing
@testable import SmartPDFPro

/// 极简本地回环 HTTP 服务，仅用于验证真实 URLSessionDownloadTask delegate 回调路径。
private final class LocalHTTPTestServer {
    private let listenerFD: Int32
    let port: UInt16
    private let queue = DispatchQueue(label: "UpdateTransportTests.server.\(UUID().uuidString)", attributes: .concurrent)
    private let handler: (String, Int32) -> Void
    private let lock = NSLock()
    private var running = true

    init(handler: @escaping (String, Int32) -> Void) throws {
        self.handler = handler
        signal(SIGPIPE, SIG_IGN)
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindResult = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0, listen(fd, 128) == 0 else {
            close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard nameResult == 0 else { close(fd); throw POSIXError(.EIO) }
        listenerFD = fd
        let boundPort = UInt16(bigEndian: actual.sin_port)
        port = boundPort
        // 监听套接字已经 bind + listen：内核在本机端口上排队等待连接，此后的并发 accept 线程
        // 不会让首批连接被拒绝（connect 不需要 accept 已经执行）。
        Thread.detachNewThread { [weak self] in self?.acceptLoop() }
    }

    func stop() {
        lock.lock(); let wasRunning = running; running = false; lock.unlock()
        guard wasRunning else { return }
        shutdown(listenerFD, SHUT_RDWR)
        close(listenerFD)
    }

    deinit { stop() }

    private func isRunning() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return running
    }

    private func acceptLoop() {
        while isRunning() {
            var address = sockaddr()
            var length = socklen_t(MemoryLayout<sockaddr>.size)
            let client = accept(listenerFD, &address, &length)
            if client < 0 {
                if errno == EINTR { continue }
                if isRunning() { continue }
                break
            }
            queue.async { [weak self] in self?.serve(client) }
        }
    }

    private func serve(_ client: Int32) {
        defer { close(client) }
        var request = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while request.count < 32_768 {
            let count = recv(client, &buffer, buffer.count, 0)
            if count <= 0 { break }
            request.append(buffer, count: count)
            if request.range(of: Data("\r\n\r\n".utf8)) != nil { break }
        }
        guard let text = String(data: request, encoding: .utf8),
              let firstLine = text.components(separatedBy: "\r\n").first else { return }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2 else { return }
        handler(String(parts[1]), client)
    }
}

@Suite("更新下载真实传输路径", .serialized)
@MainActor
struct UpdateTransportTests {
    private func makeService() -> UpdateService {
        let service = UpdateService()
        service.preferences = Preferences(defaults: UserDefaults(suiteName: "UpdateTransportTests.\(UUID().uuidString)")!)
        return service
    }

    private func asset(_ url: URL, size: Int) -> UpdateAsset {
        UpdateAsset(name: "SmartPDF-Pro-Swift-macOS-arm64.zip", browserDownloadURL: url, size: Int64(size), digest: nil)
    }

    private func installable(_ asset: UpdateAsset, signatureSize: Int = 32) -> InstallableUpdate {
        let signature = UpdateAsset(
            name: asset.name + ".sig",
            browserDownloadURL: URL(string: "https://github.com/small32/SmartPDF-Pro/releases/download/swift-v0.6.2/sig")!,
            size: Int64(signatureSize), digest: nil
        )
        return InstallableUpdate(archive: asset, signature: signature, sha256: String(repeating: "0", count: 64))
    }

    private static func sendAll(_ fd: Int32, _ data: Data) -> Bool {
        data.withUnsafeBytes { raw -> Bool in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return false }
            var offset = 0
            while offset < raw.count {
                let sent = send(fd, base + offset, raw.count - offset, 0)
                if sent <= 0 { return false }
                offset += sent
            }
            return true
        }
    }

    @Test func productionPathReportsLiveProgressAndStagesVerifiedArchive() async throws {
        let total = 96 * 1024
        let payload = Data((0..<total).map { UInt8(($0 * 31 + 7) & 0xFF) })
        let server = try LocalHTTPTestServer { path, client in
            guard path == "/archive" else {
                _ = Self.sendAll(client, Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
                return
            }
            let header = "HTTP/1.1 200 OK\r\nContent-Type: application/zip\r\nContent-Length: \(total)\r\nConnection: close\r\n\r\n"
            guard Self.sendAll(client, Data(header.utf8)) else { return }
            let chunkSize = 8 * 1024
            var offset = 0
            while offset < total {
                let end = min(offset + chunkSize, total)
                guard Self.sendAll(client, payload.subdata(in: offset..<end)) else { return }
                offset = end
                // 分块间留出时间，使 URLSession 进度回调在并行负载下也能被主线程采样到。
                usleep(220_000)
            }
        }
        defer { server.stop() }
        let service = makeService()
        service.archiveStartValidator = { _ in true }
        service.signatureFetcher = { _, _ in Data("signature".utf8) }
        service.archiveVerifier = { _, _, _ in }
        let archive = asset(URL(string: "http://127.0.0.1:\(server.port)/archive")!, size: total)
        service.downloadAndVerify(installable(archive))
        #expect(service.isDownloading)
        var observed: [Double] = []
        let deadline = Date().addingTimeInterval(10)
        while service.isDownloading && Date() < deadline {
            if let progress = service.downloadProgress { observed.append(progress) }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(!service.isDownloading)
        #expect(service.errorMessage == nil)
        #expect(observed.contains { $0 > 0 && $0 < 1 }, "真实传输中必须观察到中间进度，实际=\(observed)")
        // URLSession 可能把末尾若干块合并到完成回调，并行负载下采样也可能较粗，
        // 但进度条必须在传输过程中持续前进到显著比例，而不是停在初始 0%。
        #expect((observed.max() ?? 0) >= 0.5, "传输完成前进度应持续增长，实际=\(observed)")
        #expect(service.downloadProgress == nil)
        let staged = try #require(service.stagedPackage)
        let stagedData = try Data(contentsOf: staged.archiveURL)
        #expect(stagedData == payload)
        let stagedURL = staged.archiveURL
        service.setAvailability(false)
        #expect(!FileManager.default.fileExists(atPath: stagedURL.path))
    }

    @Test func productionPathAbortsWhenStreamExceedsLimit() async throws {
        let total = 2 * 1024 * 1024
        let payload = Data(repeating: 0x5A, count: total)
        let sentLock = NSLock()
        var sentTotal = 0
        let server = try LocalHTTPTestServer { _, client in
            let header = "HTTP/1.1 200 OK\r\nContent-Length: \(total)\r\nConnection: close\r\n\r\n"
            guard Self.sendAll(client, Data(header.utf8)) else { return }
            let chunkSize = 32 * 1024
            var offset = 0
            while offset < total {
                let end = min(offset + chunkSize, total)
                guard Self.sendAll(client, payload.subdata(in: offset..<end)) else { return }
                sentLock.lock(); sentTotal += end - offset; sentLock.unlock()
                offset = end
                usleep(8_000)
            }
        }
        defer { server.stop() }
        let service = makeService()
        service.archiveStartValidator = { _ in true }
        let limit = 128 * 1024
        let archive = asset(URL(string: "http://127.0.0.1:\(server.port)/large")!, size: total)
        do {
            _ = try await service.downloadArchive(archive, limit: limit)
            Issue.record("超过上限的响应体必须中止并抛错")
        } catch let error as UpdateDownloadError {
            guard case .sizeMismatch = error else {
                Issue.record("错误类型不符：\(error)")
                return
            }
        }
        sentLock.lock(); let sent = sentTotal; sentLock.unlock()
        #expect(sent >= limit, "服务端至少发送到超过上限附近，实际=\(sent)")
        #expect(sent < total / 2, "URLSessionDownloadTask 应在传输中途取消，不必接收完整 2MB，实际发送=\(sent)")
    }

    @Test func productionRedirectPolicyIsDeliveredAndRejectsNonGitHubTarget() async throws {
        let body = Data("FINAL-PAYLOAD".utf8)
        let server = try LocalHTTPTestServer { path, client in
            switch path {
            case "/redirect":
                let reply = "HTTP/1.1 302 Found\r\nLocation: /final\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
                _ = Self.sendAll(client, Data(reply.utf8))
            case "/final":
                let header = "HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                _ = Self.sendAll(client, Data(header.utf8))
                _ = Self.sendAll(client, body)
            default:
                _ = Self.sendAll(client, Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            }
        }
        defer { server.stop() }
        let redirectURL = URL(string: "http://127.0.0.1:\(server.port)/redirect")!

        // 生产 downloadArchive 使用默认严格策略：自定义协议代理真实收到 willPerformHTTPRedirection 并拒绝本地目标。
        let service = makeService()
        service.archiveStartValidator = { _ in true }
        do {
            _ = try await service.downloadArchive(asset(redirectURL, size: body.count), limit: 1024)
            Issue.record("默认策略必须拒绝跳转到非 GitHub 域")
        } catch let error as UpdateDownloadError {
            guard case .badResponse = error else {
                Issue.record("拒绝重定向应报告 badResponse，实际：\(error)")
                return
            }
        }

        // 对照组：仅替换重定向策略为放行（测试专用），真实 URLSession 能沿 302 到达 /final，
        // 证明 delegate 回调在正确队列与签名下确实被调用并可驱动下载完成。
        let delegate = ArchiveDownloadDelegate()
        delegate.limit = Int64(body.count)
        delegate.redirectPolicy = { _ in true }
        var progress: [Int64] = []
        delegate.onProgress = { written, _ in progress.append(written) }
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let location = try await delegate.download(redirectURL, session: session)
        defer { try? FileManager.default.removeItem(at: location) }
        #expect(delegate.httpStatusCode == 200)
        #expect(try Data(contentsOf: location) == body)
        #expect(!progress.isEmpty, "真实下载字节回调应送达代理")
    }
}
