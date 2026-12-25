import Foundation
import Testing
@testable import SmartPDFPro

// MARK: - 资产匹配

@Suite("更新资产匹配")
struct UpdateAssetMatchingTests {
    private let hex = String(repeating: "ab", count: 32)

    private func release(json: String) throws -> UpdateRelease {
        try JSONDecoder().decode(UpdateRelease.self, from: Data(json.utf8))
    }

    private func baseJSON(assets: String) -> String {
        """
        {
          "tag_name": "swift-v0.7.0",
          "name": "Swift 0.7.0",
          "body": "release body",
          "html_url": "https://github.com/small32/SmartPDF-Pro/releases/tag/swift-v0.7.0",
          "draft": false,
          "prerelease": false,
          "assets": [\(assets)]
        }
        """
    }

    @Test func selectsSwiftAssetAndRejectsRustNamesakes() throws {
        let json = baseJSON(assets: """
          { "name": "SmartPDF-Pro-macOS-arm64.zip",
            "browser_download_url": "https://github.com/small32/SmartPDF-Pro/releases/download/v0.7.0/SmartPDF-Pro-macOS-arm64.zip",
            "size": 5000000, "digest": "sha256:\(hex)" },
          { "name": "SmartPDF-Pro-Swift-macOS-arm64.zip",
            "browser_download_url": "https://github.com/small32/SmartPDF-Pro/releases/download/swift-v0.7.0/SmartPDF-Pro-Swift-macOS-arm64.zip",
            "size": 6000000, "digest": "sha256:\(hex)" },
          { "name": "SmartPDF-Pro-Swift-macOS-arm64.zip.sig",
            "browser_download_url": "https://github.com/small32/SmartPDF-Pro/releases/download/swift-v0.7.0/SmartPDF-Pro-Swift-macOS-arm64.zip.sig",
            "size": 242 }
        """)
        let installable = try #require(UpdateService.findInstallable(in: try release(json: json)))
        #expect(installable.archive.name == "SmartPDF-Pro-Swift-macOS-arm64.zip")
        #expect(installable.archive.size == 6000000)
        #expect(installable.signature.name.hasSuffix(".zip.sig"))
        #expect(installable.sha256 == hex)
    }

    @Test func missingSignatureYieldsNothing() throws {
        let json = baseJSON(assets: """
          { "name": "SmartPDF-Pro-Swift-macOS-arm64.zip",
            "browser_download_url": "https://github.com/x/y/releases/download/swift-v0.7.0/SmartPDF-Pro-Swift-macOS-arm64.zip",
            "size": 6000000, "digest": "sha256:\(hex)" }
        """)
        #expect(UpdateService.findInstallable(in: try release(json: json)) == nil)
    }

    @Test func oversizedSignatureYieldsNothing() throws {
        let json = baseJSON(assets: """
          { "name": "SmartPDF-Pro-Swift-macOS-arm64.zip",
            "browser_download_url": "https://github.com/x/y/releases/download/swift-v0.7.0/SmartPDF-Pro-Swift-macOS-arm64.zip",
            "size": 6000000, "digest": "sha256:\(hex)" },
          { "name": "SmartPDF-Pro-Swift-macOS-arm64.zip.sig",
            "browser_download_url": "https://github.com/x/y/releases/download/swift-v0.7.0/SmartPDF-Pro-Swift-macOS-arm64.zip.sig",
            "size": 20000 }
        """)
        #expect(UpdateService.findInstallable(in: try release(json: json)) == nil)
    }

    @Test func invalidDigestsAreRejected() throws {
        for digest in ["", "md5:0123456789abcdef", "sha256:xyz", "sha256:\(String(repeating: "g", count: 64))", "sha256:\(String(repeating: "a", count: 63))"] {
            let json = baseJSON(assets: """
              { "name": "SmartPDF-Pro-Swift-macOS-arm64.zip",
                "browser_download_url": "https://github.com/x/y/releases/download/swift-v0.7.0/SmartPDF-Pro-Swift-macOS-arm64.zip",
                "size": 6000000, "digest": "\(digest)" },
              { "name": "SmartPDF-Pro-Swift-macOS-arm64.zip.sig",
                "browser_download_url": "https://github.com/x/y/releases/download/swift-v0.7.0/SmartPDF-Pro-Swift-macOS-arm64.zip.sig",
                "size": 242 }
            """)
            #expect(UpdateService.findInstallable(in: try release(json: json)) == nil,
                    "digest 应被拒绝：\(digest)")
        }
    }

    @Test func nonGitHubHostsAreRejected() throws {
        let json = baseJSON(assets: """
          { "name": "SmartPDF-Pro-Swift-macOS-arm64.zip",
            "browser_download_url": "https://evil.example.com/SmartPDF-Pro-Swift-macOS-arm64.zip",
            "size": 6000000, "digest": "sha256:\(hex)" },
          { "name": "SmartPDF-Pro-Swift-macOS-arm64.zip.sig",
            "browser_download_url": "https://github.com/x/y/releases/download/swift-v0.7.0/SmartPDF-Pro-Swift-macOS-arm64.zip.sig",
            "size": 242 }
        """)
        #expect(UpdateService.findInstallable(in: try release(json: json)) == nil)
    }

    @Test func zeroSizedAssetsAreRejected() throws {
        let json = baseJSON(assets: """
          { "name": "SmartPDF-Pro-Swift-macOS-arm64.zip",
            "browser_download_url": "https://github.com/x/y/releases/download/swift-v0.7.0/SmartPDF-Pro-Swift-macOS-arm64.zip",
            "size": 0, "digest": "sha256:\(hex)" },
          { "name": "SmartPDF-Pro-Swift-macOS-arm64.zip.sig",
            "browser_download_url": "https://github.com/x/y/releases/download/swift-v0.7.0/SmartPDF-Pro-Swift-macOS-arm64.zip.sig",
            "size": 242 }
        """)
        #expect(UpdateService.findInstallable(in: try release(json: json)) == nil)
    }

    @Test func archiveNamesAreSwiftSpecific() {
        #expect(UpdateService.swiftArchiveName == "SmartPDF-Pro-Swift-macOS-arm64.zip")
        #expect(UpdateService.machineArchitecture == "arm64")
    }

    @Test func intelOnlySwiftReleaseIsNotInstallable() throws {
        let json = baseJSON(assets: """
          { "name": "SmartPDF-Pro-Swift-macOS-x86_64.zip",
            "browser_download_url": "https://github.com/small32/SmartPDF-Pro/releases/download/swift-v0.7.0/SmartPDF-Pro-Swift-macOS-x86_64.zip",
            "size": 6000000, "digest": "sha256:\(hex)" },
          { "name": "SmartPDF-Pro-Swift-macOS-x86_64.zip.sig",
            "browser_download_url": "https://github.com/small32/SmartPDF-Pro/releases/download/swift-v0.7.0/SmartPDF-Pro-Swift-macOS-x86_64.zip.sig",
            "size": 242 }
        """)
        #expect(UpdateService.findInstallable(in: try release(json: json)) == nil)
    }
}

// MARK: - 校验原语

@Suite("更新下载状态生命周期")
@MainActor
struct UpdateDownloadLifecycleTests {
    private func makeUpdate(signatureURL: URL? = nil) -> InstallableUpdate {
        let archive = UpdateAsset(
            name: "SmartPDF-Pro-Swift-macOS-arm64.zip",
            browserDownloadURL: URL(string: "https://github.com/small32/SmartPDF-Pro/releases/download/swift-v0.6.1/archive.zip")!,
            size: 1024, digest: "sha256:" + String(repeating: "a", count: 64)
        )
        let signature = UpdateAsset(
            name: "SmartPDF-Pro-Swift-macOS-arm64.zip.sig",
            browserDownloadURL: signatureURL ?? URL(string: "https://github.com/small32/SmartPDF-Pro/releases/download/swift-v0.6.1/archive.zip.sig")!,
            size: 200, digest: nil
        )
        return InstallableUpdate(archive: archive, signature: signature, sha256: archive.digest!.replacingOccurrences(of: "sha256:", with: ""))
    }

    private func makeService() -> UpdateService {
        let service = UpdateService()
        service.preferences = Preferences(defaults: UserDefaults(suiteName: "UpdateLifecycleTests.\(UUID().uuidString)")!)
        return service
    }

    private func waitUntilIdle(_ service: UpdateService, timeout: TimeInterval = 5) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while service.isDownloading && Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(!service.isDownloading)
    }

    @Test func successfulDownloadResetsBusyAndExposesStagedPackage() async throws {
        let service = makeService()
        service.signatureFetcher = { _, _ in Data("signature".utf8) }
        service.archiveFetcher = { _, _ in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("update-source-\(UUID().uuidString).zip")
            try Data("archive".utf8).write(to: url)
            return url
        }
        service.archiveVerifier = { _, _, _ in }
        defer { service.setAvailability(false) }

        service.downloadAndVerify(makeUpdate())
        #expect(service.isDownloading)
        try await waitUntilIdle(service)
        #expect(service.errorMessage == nil)
        #expect(service.downloadProgress == nil)
        #expect(service.infoMessage?.contains("可以安装") == true)
        let staged = try #require(service.stagedPackage)
        #expect(FileManager.default.fileExists(atPath: staged.archiveURL.path))
        let stagedURL = staged.archiveURL
        service.setAvailability(false)
        #expect(service.stagedPackage == nil)
        #expect(!FileManager.default.fileExists(atPath: stagedURL.path))
    }

    @Test func failedVerificationResetsBusyAndReportsError() async throws {
        let service = makeService()
        service.signatureFetcher = { _, _ in Data("signature".utf8) }
        service.archiveFetcher = { _, _ in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("update-bad-\(UUID().uuidString).zip")
            try Data("tampered".utf8).write(to: url)
            return url
        }
        service.archiveVerifier = { _, _, _ in throw UpdateDownloadError.signatureInvalid }

        service.downloadAndVerify(makeUpdate())
        try await waitUntilIdle(service)
        #expect(!service.isDownloading)
        #expect(service.downloadProgress == nil)
        #expect(service.stagedPackage == nil)
        #expect(service.errorMessage?.contains("签名") == true)
    }

    @Test func defaultFetcherBadHostFailureResetsBusy() async throws {
        let service = makeService()
        let update = makeUpdate(signatureURL: URL(string: "https://example.invalid/archive.sig")!)
        service.downloadAndVerify(update)
        try await waitUntilIdle(service)
        #expect(!service.isDownloading)
        #expect(service.downloadProgress == nil)
        #expect(service.stagedPackage == nil)
        #expect(service.errorMessage != nil)
    }

    @Test func cancellingDownloadResetsBusyAndReportsCancellation() async throws {
        let service = makeService()
        service.signatureFetcher = { _, _ in Data("signature".utf8) }
        service.archiveFetcher = { _, _ in
            while true {
                try Task.checkCancellation()
                try await Task.sleep(nanoseconds: 2_000_000)
            }
        }
        service.downloadAndVerify(makeUpdate())
        #expect(service.isDownloading)
        try await Task.sleep(nanoseconds: 10_000_000)
        service.cancelDownload()
        try await waitUntilIdle(service)
        #expect(!service.isDownloading)
        #expect(service.downloadProgress == nil)
        #expect(service.stagedPackage == nil)
        #expect(service.infoMessage?.contains("取消") == true)
    }
}

@Suite("更新校验原语")
struct UpdateVerificationTests {
    private func tempDir() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("smartpdf-update-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func sha256OfKnownContent() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("abc.bin")
        try Data("abc".utf8).write(to: file)
        #expect(try UpdateService.sha256(of: file)
            == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    @Test func ed25519VerificationAcceptsValidAndRejectsTampered() throws {
        let dir = try tempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let key = dir.appendingPathComponent("signer")
        let keygen = Process()
        keygen.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        keygen.arguments = ["-t", "ed25519", "-N", "", "-f", key.path, "-C", "smartpdf-update"]
        keygen.standardOutput = FileHandle.nullDevice
        keygen.standardError = FileHandle.nullDevice
        try keygen.run()
        keygen.waitUntilExit()
        #expect(keygen.terminationStatus == 0)

        let signersURL = dir.appendingPathComponent("update-signers")
        // allowed signers 格式：principal + 空白 + OpenSSH 公钥（与 Resources/update-signers 一致）。
        var signersData = Data("smartpdf ".utf8)
        signersData.append(try Data(contentsOf: URL(fileURLWithPath: key.path + ".pub")))
        try signersData.write(to: signersURL)

        let payload = dir.appendingPathComponent("payload.bin")
        try Data("update payload".utf8).write(to: payload)
        let signer = Process()
        signer.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        signer.arguments = ["-Y", "sign", "-f", key.path, "-n", "smartpdf-update", payload.path]
        signer.standardOutput = FileHandle.nullDevice
        signer.standardError = FileHandle.nullDevice
        try signer.run()
        signer.waitUntilExit()
        #expect(signer.terminationStatus == 0)
        let signature = try Data(contentsOf: URL(fileURLWithPath: payload.path + ".sig"))

        #expect(UpdateService.verifyEd25519(archiveURL: payload, signature: signature, signersURL: signersURL))

        try Data("tampered payload".utf8).write(to: payload)
        #expect(!UpdateService.verifyEd25519(archiveURL: payload, signature: signature, signersURL: signersURL))
    }

    @Test func cancellationDetection() {
        #expect(UpdateService.isCancellation(CancellationError()))
        #expect(UpdateService.isCancellation(URLError(.cancelled)))
        #expect(!UpdateService.isCancellation(URLError(.notConnectedToInternet)))
        #expect(!UpdateService.isCancellation(NSError(domain: "test", code: 1)))
    }
}

// MARK: - 服务状态

@Suite @MainActor
struct UpdateServiceStateTests {
    @Test func clearingAvailabilityAlsoClearsInstallableState() {
        let service = UpdateService()
        service.setAvailability(false)
        #expect(!service.isUpdateAvailable)
        #expect(service.installable == nil)
        #expect(service.stagedPackage == nil)
        #expect(service.installLocationProblem == nil)
    }
}

// MARK: - 检查与安装互斥

@Suite("检查与安装互斥")
@MainActor
struct UpdateCheckInstallExclusionTests {
    private actor CheckGate {
        private var continuation: CheckedContinuation<Void, Never>?
        private var opened = false

        func wait() async {
            if opened { return }
            await withCheckedContinuation { continuation = $0 }
        }

        func open() {
            opened = true
            continuation?.resume()
            continuation = nil
        }
    }

    private func makeService() -> UpdateService {
        let service = UpdateService()
        service.preferences = Preferences(defaults: UserDefaults(suiteName: "UpdateExclusionTests.\(UUID().uuidString)")!)
        return service
    }

    private func makeUpdate(digest: String = String(repeating: "a", count: 64)) -> InstallableUpdate {
        let archive = UpdateAsset(
            name: "SmartPDF-Pro-Swift-macOS-arm64.zip",
            browserDownloadURL: URL(string: "https://github.com/small32/SmartPDF-Pro/releases/download/swift-v0.6.1/archive.zip")!,
            size: 1024, digest: "sha256:\(digest)"
        )
        let signature = UpdateAsset(
            name: "SmartPDF-Pro-Swift-macOS-arm64.zip.sig",
            browserDownloadURL: URL(string: "https://github.com/small32/SmartPDF-Pro/releases/download/swift-v0.6.1/archive.zip.sig")!,
            size: 200, digest: nil
        )
        return InstallableUpdate(archive: archive, signature: signature, sha256: digest)
    }

    private func makeRelease(tag: String, digest: String) throws -> UpdateRelease {
        let json = """
        {
          "tag_name": "\(tag)", "name": null, "body": null,
          "html_url": "https://github.com/small32/SmartPDF-Pro/releases/tag/\(tag)",
          "draft": false, "prerelease": false,
          "assets": [
            { "name": "SmartPDF-Pro-Swift-macOS-arm64.zip",
              "browser_download_url": "https://github.com/small32/SmartPDF-Pro/releases/download/\(tag)/archive.zip",
              "size": 1024, "digest": "sha256:\(digest)" },
            { "name": "SmartPDF-Pro-Swift-macOS-arm64.zip.sig",
              "browser_download_url": "https://github.com/small32/SmartPDF-Pro/releases/download/\(tag)/archive.zip.sig",
              "size": 200, "digest": null }
          ]
        }
        """
        return try JSONDecoder().decode(UpdateRelease.self, from: Data(json.utf8))
    }

    @Test func installCannotStartWhileCheckMayInvalidateStagedPackage() async throws {
        let service = makeService()
        service.signatureFetcher = { _, _ in Data("signature".utf8) }
        service.archiveFetcher = { _, _ in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("update-exclusion-\(UUID().uuidString).zip")
            try Data("archive".utf8).write(to: url)
            return url
        }
        service.archiveVerifier = { _, _, _ in }
        service.downloadAndVerify(makeUpdate())
        let idleDeadline = Date().addingTimeInterval(5)
        while service.isDownloading && Date() < idleDeadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        let staged = try #require(service.stagedPackage)
        let stagedURL = staged.archiveURL
        #expect(FileManager.default.fileExists(atPath: stagedURL.path))

        let gate = CheckGate()
        service.releaseFetcher = {
            await gate.wait()
            return [try self.makeRelease(tag: "swift-v0.9.0", digest: String(repeating: "b", count: 64))]
        }
        let checkTask = Task { await service.check() }
        let checkDeadline = Date().addingTimeInterval(5)
        while !service.isChecking && Date() < checkDeadline {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        #expect(service.isChecking)
        #expect(service.isUpdateBusy, "检查中必须使安装入口与按钮共同进入忙碌状态")

        service.startInstall()
        #expect(!service.isInstalling, "检查未结束时不得启动安装并读取可能被作废的暂存包")
        #expect(FileManager.default.fileExists(atPath: stagedURL.path))

        await gate.open()
        await checkTask.value
        #expect(!service.isUpdateBusy)
        #expect(!service.isInstalling)
        #expect(service.stagedPackage == nil, "新发布使旧暂存包失效后应丢弃")
        #expect(!FileManager.default.fileExists(atPath: stagedURL.path))
    }
}

// MARK: - 日志

@Suite("更新日志", .serialized)
struct AppLoggerTests {
    @Test func appendsEpochPrefixedLines() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("smartpdf-log-tests-\(UUID().uuidString)")
        let originalDirectory = AppLogger.logDirectory
        let originalName = AppLogger.updateLogFileName
        defer {
            AppLogger.logDirectory = originalDirectory
            AppLogger.updateLogFileName = originalName
            try? FileManager.default.removeItem(at: dir)
        }
        AppLogger.logDirectory = dir
        AppLogger.updateLogFileName = "test.log"
        AppLogger.record("第一条")
        AppLogger.record("第二条")
        let text = try String(contentsOf: dir.appendingPathComponent("test.log"), encoding: .utf8)
        let lines = text.split(separator: "\n").filter { !$0.isEmpty }
        #expect(lines.count == 2)
        #expect(lines[0].contains(" 第一条"))
        #expect(lines[1].contains(" 第二条"))
        let epoch = Int(lines[0].split(separator: " ").first.map(String.init) ?? "") ?? -1
        #expect(abs(epoch - Int(Date().timeIntervalSince1970)) <= 5)
    }

    @Test func concurrentRecordsStayWellFormed() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("smartpdf-log-concurrency-\(UUID().uuidString)")
        let originalDirectory = AppLogger.logDirectory
        let originalName = AppLogger.updateLogFileName
        defer {
            AppLogger.logDirectory = originalDirectory
            AppLogger.updateLogFileName = originalName
            try? FileManager.default.removeItem(at: dir)
        }
        AppLogger.logDirectory = dir
        AppLogger.updateLogFileName = "concurrent.log"
        let payload = String(repeating: "x", count: 512)
        DispatchQueue.concurrentPerform(iterations: 40) { index in
            AppLogger.record("并发-\(index)-\(payload)")
        }
        let text = try String(contentsOf: dir.appendingPathComponent("concurrent.log"), encoding: .utf8)
        let ours = text.split(separator: "\n").filter { $0.contains(" 并发-") }
        #expect(ours.count == 40)
        let pattern = #"^\d+ 并发-\d+-x{512}$"#
        #expect(ours.allSatisfy { $0.range(of: pattern, options: .regularExpression) != nil })
    }
}

@Suite("首帧启动确认")
@MainActor
struct LaunchReadinessTests {
    @Test func armsSilentlyAndEmitsOnlyAfterFirstFrame() {
        let confirmation = LaunchConfirmation()
        var lines: [String] = []
        confirmation.output = { lines.append($0) }
        confirmation.arm(version: "1.2.3")
        #expect(confirmation.isArmed)
        #expect(lines.isEmpty, "applicationDidFinishLaunching 阶段不得提前发送就绪确认")
        confirmation.firstFramePresented()
        #expect(lines == ["SmartPDF-ready-1.2.3\n"])
        #expect(!confirmation.isArmed)
        // 重复首帧回调/重绘不得重复发送。
        confirmation.firstFramePresented()
        confirmation.firstFramePresented()
        #expect(lines.count == 1)
    }

    @Test func noVersionMeansNoSignal() {
        let confirmation = LaunchConfirmation()
        var lines: [String] = []
        confirmation.output = { lines.append($0) }
        confirmation.arm(version: nil)
        confirmation.arm(version: "")
        #expect(!confirmation.isArmed)
        confirmation.firstFramePresented()
        #expect(lines.isEmpty)
    }

    @Test func probeCannotSignalWithoutVisibleWindow() {
        let probe = FirstFrameProbeView(frame: CGRect(x: 0, y: 0, width: 1, height: 1))
        var fired = false
        probe.onFirstFrame = { fired = true }
        probe.draw(probe.bounds)
        RunLoop.main.run(until: Date().addingTimeInterval(0.02))
        #expect(!fired)
        probe.stopObserving()
    }
}

@Suite("发布列车与重定向安全")
struct UpdateReleaseTrainAndRedirectTests {
    private func release(_ tag: String, draft: Bool = false, prerelease: Bool = false) -> UpdateRelease {
        UpdateRelease(
            tagName: tag, name: nil, body: nil,
            htmlURL: URL(string: "https://github.com/small32/SmartPDF-Pro/releases/tag/\(tag)")!,
            draft: draft, prerelease: prerelease, assets: []
        )
    }

    @Test func selectsHighestStableSwiftReleaseIgnoringNewerRustTrain() throws {
        let releases = [
            release("v0.9.0"),                                   // 更新的 Rust 正式版必须忽略
            release("swift-v0.6.0"),
            release("swift-v0.6.2"),
            release("swift-v0.6.1"),
            release("swift-v0.7.0-rc.1", prerelease: true),
            release("swift-v0.7.0", prerelease: true),
            release("swift-v9.9.9", draft: true)
        ]
        let selected = try #require(UpdateService.selectSwiftRelease(from: releases))
        #expect(selected.tagName == "swift-v0.6.2")
        #expect(UpdateService.selectSwiftRelease(from: [release("v0.9.0"), release("swift-v0.6.2", draft: true)]) == nil)
        #expect(UpdateService.selectSwiftRelease(from: []) == nil)
    }

    @Test func redirectDelegateMatchesURLSessionSignatureAndRestrictsHosts() {
        let delegate = ArchiveDownloadDelegate()
        let task = URLSession.shared.dataTask(with: URL(string: "https://github.com/small32/SmartPDF-Pro")!)
        let response = HTTPURLResponse(
            url: URL(string: "https://github.com/small32/SmartPDF-Pro/releases/download/swift-v0.6.2/a.zip")!,
            statusCode: 302, httpVersion: nil, headerFields: nil
        )!
        func decision(for url: String) -> (called: Bool, request: URLRequest?) {
            var called = false
            var result: URLRequest?
            delegate.urlSession(.shared, task: task, willPerformHTTPRedirection: response,
                                newRequest: URLRequest(url: URL(string: url)!),
                                completionHandler: { called = true; result = $0 })
            return (called, result)
        }
        let cdn = "https://release-assets.githubusercontent.com/github-production-release-asset/1?sig=x"
        let cdnDecision = decision(for: cdn)
        #expect(cdnDecision.called)
        #expect(cdnDecision.request?.url?.absoluteString == cdn)
        #expect(decision(for: "https://objects.githubusercontent.com/file").request != nil)
        #expect(decision(for: "https://github.com/small32/SmartPDF-Pro/releases/download/a.zip").request != nil)
        for rejected in [
            "http://release-assets.githubusercontent.com/file",
            "https://evil.example/file",
            "https://github.com.evil.example/file",
            "https://githubusercontent.com.evil.example/file"
        ] {
            let result = decision(for: rejected)
            #expect(result.called, "代理方法必须被实际调用：\(rejected)")
            #expect(result.request == nil, "应拒绝重定向：\(rejected)")
        }
        #expect(!ArchiveDownloadDelegate.allowedUpdateRedirect(URL(string: "https://github.com@evil.example/a")))
    }
}
