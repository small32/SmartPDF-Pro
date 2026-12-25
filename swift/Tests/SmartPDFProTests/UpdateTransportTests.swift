import Combine
import CryptoKit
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
        // 订阅已发布值而非定时轮询：避免主线程拥塞时漏采中间进度，且不降低阈值。
        var observed: [Double] = []
        let subscription = service.$downloadProgress.sink { value in
            if let value { observed.append(value) }
        }
        defer { subscription.cancel() }
        let deadline = Date().addingTimeInterval(10)
        while service.isDownloading && Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(!service.isDownloading)
        #expect(service.errorMessage == nil)
        #expect(observed.contains { $0 > 0 && $0 < 1 }, "真实传输中必须观察到中间进度，实际=\(observed)")
        #expect((observed.max() ?? 0) >= 0.5, "传输完成前进度应持续增长，实际=\(observed)")
        #expect(service.downloadProgress == nil)
        let staged = try #require(service.stagedPackage)
        let stagedData = try Data(contentsOf: staged.archiveURL)
        #expect(stagedData == payload)
        let stagedURL = staged.archiveURL
        service.setAvailability(false)
        #expect(!FileManager.default.fileExists(atPath: stagedURL.path))
    }

    @Test func archiveDownloadDelegateReportsLiveProgressBytes() async throws {
        let total = 96 * 1024
        let payload = Data((0..<total).map { UInt8(($0 * 31 + 7) & 0xFF) })
        let server = try LocalHTTPTestServer { path, client in
            guard path == "/archive" else {
                _ = Self.sendAll(client, Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
                return
            }
            let header = "HTTP/1.1 200 OK\r\nContent-Length: \(total)\r\nConnection: close\r\n\r\n"
            guard Self.sendAll(client, Data(header.utf8)) else { return }
            let chunkSize = 8 * 1024
            var offset = 0
            while offset < total {
                let end = min(offset + chunkSize, total)
                guard Self.sendAll(client, payload.subdata(in: offset..<end)) else { return }
                offset = end
                usleep(220_000)
            }
        }
        defer { server.stop() }
        let delegate = ArchiveDownloadDelegate()
        delegate.limit = Int64(total)
        let lock = NSLock()
        var written: [Int64] = []
        var expectedValues: [Int64?] = []
        delegate.onProgress = { bytes, expected in
            lock.withLock {
                written.append(bytes)
                expectedValues.append(expected)
            }
        }
        let session = URLSession(configuration: .ephemeral, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let location = try await delegate.download(URL(string: "http://127.0.0.1:\(server.port)/archive")!, session: session)
        defer { try? FileManager.default.removeItem(at: location) }
        let (samples, expecteds) = lock.withLock { (written, expectedValues) }
        #expect(try Data(contentsOf: location) == payload)
        #expect(samples.count >= 2, "真实 URLSession 下载应产生多次 didWriteData，实际=\(samples)")
        #expect(samples == samples.sorted(), "进度字节应单调增长，实际=\(samples)")
        #expect(expecteds.allSatisfy { $0 == Int64(total) }, "Content-Length 应送达进度回调，实际=\(expecteds)")
        #expect((samples.max() ?? 0) >= Int64(total) / 2, "传输层回调必须真实送达过半进度，实际=\(samples)")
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
                sentLock.withLock { sentTotal += end - offset }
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
        let sent = sentLock.withLock { sentTotal }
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

    private func waitUntilIdle(_ service: UpdateService, timeout: TimeInterval = 10) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while service.isDownloading && Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(!service.isDownloading)
    }

    @Test func signatureFetchAbortsOversizedStreamBeforeReadingWholeBody() async throws {
        let total = 2 * 1024 * 1024
        let payload = Data(repeating: 0x7A, count: total)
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
                sentLock.withLock { sentTotal += end - offset }
                offset = end
                usleep(8_000)
            }
        }
        defer { server.stop() }
        let service = makeService()
        service.archiveStartValidator = { _ in true }
        var archiveRequested = false
        service.archiveFetcher = { _, _ in
            archiveRequested = true
            throw CancellationError()
        }
        let archive = asset(URL(string: "http://127.0.0.1:\(server.port)/archive")!, size: total)
        let base = installable(archive, signatureSize: 16_384)
        let update = InstallableUpdate(
            archive: base.archive,
            signature: UpdateAsset(
                name: base.signature?.name ?? "SmartPDF-Pro-Swift-macOS-arm64.zip.sig",
                browserDownloadURL: URL(string: "http://127.0.0.1:\(server.port)/sig")!,
                size: 16_384, digest: nil
            ),
            sha256: base.sha256
        )
        service.downloadAndVerify(update)
        try await waitUntilIdle(service)
        let sent = sentLock.withLock { sentTotal }
        #expect(service.errorMessage?.contains("无效") == true,
                "超限签名响应应作为 badResponse 报告，实际=\(service.errorMessage ?? "nil")")
        #expect(service.stagedPackage == nil)
        #expect(!archiveRequested)
        #expect(sent >= 16_384, "服务端至少应发送到上限附近，实际=\(sent)")
        #expect(sent < total / 2, "签名响应应在接收中途取消，实际发送=\(sent)")
    }

    @Test func signatureFetchAppliesRedirectPolicyOnEveryHop() async throws {
        let body = Data("SIGNATURE".utf8)
        let lock = NSLock()
        var hitSecond = false
        var hitFinal = false
        let server = try LocalHTTPTestServer { path, client in
            switch path {
            case "/sig1":
                _ = Self.sendAll(client, Data("HTTP/1.1 302 Found\r\nLocation: /sig2\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            case "/sig2":
                lock.withLock { hitSecond = true }
                _ = Self.sendAll(client, Data("HTTP/1.1 302 Found\r\nLocation: /sig3\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            case "/sig3":
                lock.withLock { hitFinal = true }
                let header = "HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                _ = Self.sendAll(client, Data(header.utf8))
                _ = Self.sendAll(client, body)
            default:
                _ = Self.sendAll(client, Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            }
        }
        defer { server.stop() }
        let service = makeService()
        service.archiveStartValidator = { _ in true }
        service.redirectValidator = { $0?.path == "/sig2" }
        var archiveRequested = false
        service.archiveFetcher = { _, _ in
            archiveRequested = true
            throw CancellationError()
        }
        let archive = asset(URL(string: "http://127.0.0.1:\(server.port)/archive")!, size: body.count)
        let base = installable(archive, signatureSize: body.count)
        let update = InstallableUpdate(
            archive: base.archive,
            signature: UpdateAsset(
                name: base.signature?.name ?? "SmartPDF-Pro-Swift-macOS-arm64.zip.sig",
                browserDownloadURL: URL(string: "http://127.0.0.1:\(server.port)/sig1")!,
                size: Int64(body.count), digest: nil
            ),
            sha256: base.sha256
        )
        service.downloadAndVerify(update)
        try await waitUntilIdle(service)
        let (reachedSecond, reachedFinal) = lock.withLock { (hitSecond, hitFinal) }
        #expect(reachedSecond, "第一跳应放行以证明逐跳策略实际生效")
        #expect(!reachedFinal, "第二跳必须被逐跳策略拒绝")
        #expect(service.errorMessage?.contains("无效") == true)
        #expect(!archiveRequested)
    }

    @Test func signatureFetchDeliversBodyThroughAllowedRedirect() async throws {
        let body = Data("SIGNED-BYTES".utf8)
        let server = try LocalHTTPTestServer { path, client in
            switch path {
            case "/sig-redirect":
                _ = Self.sendAll(client, Data("HTTP/1.1 302 Found\r\nLocation: /sig-final\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            case "/sig-final":
                let header = "HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                _ = Self.sendAll(client, Data(header.utf8))
                _ = Self.sendAll(client, body)
            default:
                _ = Self.sendAll(client, Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            }
        }
        defer { server.stop() }
        let service = makeService()
        service.archiveStartValidator = { _ in true }
        service.redirectValidator = { $0?.host == "127.0.0.1" }
        var verifiedSignature: Data?
        service.archiveFetcher = { _, _ in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("update-sig-\(UUID().uuidString).zip")
            try Data("archive".utf8).write(to: url)
            return url
        }
        service.archiveVerifier = { _, signature, _ in verifiedSignature = signature }
        let archive = asset(URL(string: "http://127.0.0.1:\(server.port)/archive")!, size: 7)
        let base = installable(archive, signatureSize: body.count)
        let update = InstallableUpdate(
            archive: base.archive,
            signature: UpdateAsset(
                name: base.signature?.name ?? "SmartPDF-Pro-Swift-macOS-arm64.zip.sig",
                browserDownloadURL: URL(string: "http://127.0.0.1:\(server.port)/sig-redirect")!,
                size: Int64(body.count), digest: nil
            ),
            sha256: base.sha256
        )
        service.downloadAndVerify(update)
        try await waitUntilIdle(service)
        #expect(service.errorMessage == nil)
        #expect(verifiedSignature == body, "受控传输应把签名响应体原样交给验签层")
        let staged = try #require(service.stagedPackage)
        let stagedURL = staged.archiveURL
        service.setAvailability(false)
        #expect(!FileManager.default.fileExists(atPath: stagedURL.path))
    }

    private func hexDigest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    @Test func productionPathReportsLiveTransferredBytesAndSpeed() async throws {
        let total = 96 * 1024
        let payload = Data((0..<total).map { UInt8(($0 * 31 + 7) & 0xFF) })
        let server = try LocalHTTPTestServer { path, client in
            guard path == "/archive" else {
                _ = Self.sendAll(client, Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
                return
            }
            let header = "HTTP/1.1 200 OK\r\nContent-Length: \(total)\r\nConnection: close\r\n\r\n"
            guard Self.sendAll(client, Data(header.utf8)) else { return }
            let chunkSize = 8 * 1024
            var offset = 0
            while offset < total {
                let end = min(offset + chunkSize, total)
                guard Self.sendAll(client, payload.subdata(in: offset..<end)) else { return }
                offset = end
                usleep(220_000)
            }
        }
        defer { server.stop() }
        let service = makeService()
        service.archiveStartValidator = { _ in true }
        service.signatureFetcher = { _, _ in Data("signature".utf8) }
        service.archiveVerifier = { _, _, _ in }
        var transferred: [Int64] = []
        var speeds: [Double] = []
        let byteSub = service.$transferredBytes.sink { transferred.append($0) }
        let speedSub = service.$bytesPerSecond.sink { speeds.append($0) }
        defer { byteSub.cancel(); speedSub.cancel() }
        service.downloadAndVerify(installable(asset(URL(string: "http://127.0.0.1:\(server.port)/archive")!, size: total)))
        let deadline = Date().addingTimeInterval(10)
        while service.isDownloading && Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(!service.isDownloading)
        #expect(service.errorMessage == nil)
        let duringTransfer = Array(transferred.dropLast())
        #expect(duringTransfer == duringTransfer.sorted(), "transferredBytes 在传输中应单调增长，实际=\(transferred)")
        #expect(transferred.contains { $0 > 0 && $0 < Int64(total) }, "应观察到真实中间传输字节，实际=\(transferred)")
        #expect((transferred.max() ?? 0) == Int64(total))
        #expect(transferred.last == 0, "传输结束后 transferredBytes 应复位")
        #expect(speeds.contains { $0 > 0 }, "bytesPerSecond 应按真实字节差更新，实际=\(speeds)")
        #expect(service.transferredBytes == 0)
        #expect(service.bytesPerSecond == 0)
        service.setAvailability(false)
    }

    @Test func unsignedChecksumPathRequiresConfirmationAndMatchesThreeDigestSources() async throws {
        let payload = Data("verified archive bytes".utf8)
        let archiveDigest = hexDigest(payload)
        let goodLine = "\(archiveDigest)  SmartPDF-Pro-Swift-macOS-arm64.zip\n"
        let wrongNameLine = "\(archiveDigest)  another.zip\n"
        let wrongDigestLine = "\(String(repeating: "0", count: 64))  SmartPDF-Pro-Swift-macOS-arm64.zip\n"
        let oversized = Data(repeating: 0x41, count: 8192)
        let server = try LocalHTTPTestServer { path, client in
            let body: Data
            switch path {
            case "/archive": body = payload
            case "/checksum": body = Data(goodLine.utf8)
            case "/checksum-wrong-name": body = Data(wrongNameLine.utf8)
            case "/checksum-wrong-digest": body = Data(wrongDigestLine.utf8)
            case "/checksum-oversized": body = oversized
            default: body = Data()
            }
            let header = "HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
            guard Self.sendAll(client, Data(header.utf8)) else { return }
            _ = Self.sendAll(client, body)
        }
        defer { server.stop() }
        let base = URL(string: "http://127.0.0.1:\(server.port)")!
        let archive = asset(base.appendingPathComponent("archive"), size: payload.count)
        func checksumAsset(path: String, body: Data) -> UpdateAsset {
            UpdateAsset(name: "SmartPDF-Pro-Swift-macOS-arm64.zip.sha256",
                        browserDownloadURL: base.appendingPathComponent(path),
                        size: Int64(body.count), digest: "sha256:" + hexDigest(body))
        }
        let unsigned = InstallableUpdate(archive: archive, signature: nil,
                                         checksum: checksumAsset(path: "checksum", body: Data(goodLine.utf8)),
                                         sha256: archiveDigest)
        let service = makeService()
        service.archiveStartValidator = { _ in true }
        service.redirectValidator = { _ in true }
        var archiveRequested = false
        service.archiveFetcher = { _, _ in archiveRequested = true; throw CancellationError() }

        service.downloadAndVerify(unsigned)
        #expect(!service.isDownloading)
        #expect(!archiveRequested)
        #expect(service.errorMessage?.contains("确认") == true)

        let realService = makeService()
        realService.archiveStartValidator = { _ in true }
        realService.redirectValidator = { _ in true }
        realService.downloadAndVerify(unsigned, confirmChecksumOnly: true)
        try await waitUntilIdle(realService)
        #expect(realService.errorMessage == nil)
        let staged = try #require(realService.stagedPackage)
        #expect(try Data(contentsOf: staged.archiveURL) == payload)
        realService.setAvailability(false)

        for (path, body) in [
            ("checksum-wrong-name", Data(wrongNameLine.utf8)),
            ("checksum-wrong-digest", Data(wrongDigestLine.utf8)),
            ("checksum-oversized", oversized)
        ] {
            let bad = makeService()
            bad.archiveStartValidator = { _ in true }
            bad.redirectValidator = { _ in true }
            bad.downloadAndVerify(InstallableUpdate(archive: archive, signature: nil,
                                                    checksum: checksumAsset(path: path, body: body),
                                                    sha256: archiveDigest), confirmChecksumOnly: true)
            try await waitUntilIdle(bad)
            #expect(bad.stagedPackage == nil, "校验文件异常必须拒绝暂存：\(path)")
            #expect(bad.errorMessage != nil)
        }
    }

    @Test func failedAndCancelledDownloadsLeaveNoTemporaryCopy() async throws {
        let downloadsDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SmartPDFUpdateDownloads", isDirectory: true)
        let before = Set((try? FileManager.default.contentsOfDirectory(atPath: downloadsDir.path)) ?? [])
        let total = 256 * 1024
        let payload = Data(repeating: 0x41, count: total)
        let server = try LocalHTTPTestServer { path, client in
            if path == "/missing" {
                _ = Self.sendAll(client, Data("HTTP/1.1 404 Not Found\r\nContent-Length: 4\r\nConnection: close\r\n\r\nBODY".utf8))
                return
            }
            let header = "HTTP/1.1 200 OK\r\nContent-Length: \(total)\r\nConnection: close\r\n\r\n"
            guard Self.sendAll(client, Data(header.utf8)) else { return }
            var offset = 0
            while offset < total {
                let end = min(offset + 8 * 1024, total)
                guard Self.sendAll(client, payload.subdata(in: offset..<end)) else { return }
                offset = end
                usleep(20_000)
            }
        }
        defer { server.stop() }
        let service = makeService()
        service.archiveStartValidator = { _ in true }
        do {
            _ = try await service.downloadArchive(
                asset(URL(string: "http://127.0.0.1:\(server.port)/missing")!, size: 4), limit: 1024
            )
            Issue.record("404 响应必须失败")
        } catch let error as UpdateDownloadError {
            guard case .badResponse = error else {
                Issue.record("错误类型不符：\(error)")
                return
            }
        }

        service.signatureFetcher = { _, _ in Data("signature".utf8) }
        let archive = asset(URL(string: "http://127.0.0.1:\(server.port)/slow")!, size: total)
        service.downloadAndVerify(installable(archive))
        let deadline = Date().addingTimeInterval(5)
        while (service.transferredBytes == 0) && Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        service.cancelDownload()
        try await waitUntilIdle(service)
        try await Task.sleep(nanoseconds: 50_000_000)
        let after = Set((try? FileManager.default.contentsOfDirectory(atPath: downloadsDir.path)) ?? [])
        #expect(after.subtracting(before).isEmpty, "失败与取消路径不得遗留下载临时文件：\(after.subtracting(before))")
    }

    @Test func githubCheckUses30SecondTimeoutAndRetriesOnlyTransientFailures() async throws {
        let json = Data("""
        [{
          "tag_name": "swift-v0.6.1", "name": null, "body": null,
          "html_url": "https://github.com/small32/SmartPDF-Pro/releases/tag/swift-v0.6.1",
          "draft": false, "prerelease": false, "assets": []
        }]
        """.utf8)
        let lock = NSLock()
        var requestCount = 0
        let server = try LocalHTTPTestServer { _, client in
            let attempt = lock.withLock { () -> Int in
                requestCount += 1
                return requestCount
            }
            if attempt < 3 {
                _ = Self.sendAll(client, Data("HTTP/1.1 503 Service Unavailable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
            } else {
                let header = "HTTP/1.1 200 OK\r\nContent-Length: \(json.count)\r\nConnection: close\r\n\r\n"
                guard Self.sendAll(client, Data(header.utf8)) else { return }
                _ = Self.sendAll(client, json)
            }
        }
        defer { server.stop() }
        let service = makeService()
        service.checkEndpoint = URL(string: "http://127.0.0.1:\(server.port)/releases")!
        service.checkRetryDelayNanoseconds = 1_000
        var observedTimeout: TimeInterval = -1
        service.checkSessionFactory = { timeout in
            observedTimeout = timeout
            return URLSession(configuration: .ephemeral)
        }
        await service.check()
        #expect(observedTimeout == 30)
        #expect(lock.withLock { requestCount } == 3)
        #expect(service.errorMessage == nil)
        #expect(service.release?.tagName == "swift-v0.6.1")
        #expect(!service.isUpdateAvailable, "无可用资产时不应暴露安装入口")

        let notFoundLock = NSLock()
        var notFoundCount = 0
        let notFoundServer = try LocalHTTPTestServer { _, client in
            notFoundLock.withLock { notFoundCount += 1 }
            _ = Self.sendAll(client, Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8))
        }
        defer { notFoundServer.stop() }
        let clientErrorService = makeService()
        clientErrorService.checkEndpoint = URL(string: "http://127.0.0.1:\(notFoundServer.port)/releases")!
        clientErrorService.checkRetryDelayNanoseconds = 1_000
        await clientErrorService.check()
        #expect(notFoundLock.withLock { notFoundCount } == 1, "4xx 不应重试")
        #expect(clientErrorService.errorMessage != nil)
    }
}
