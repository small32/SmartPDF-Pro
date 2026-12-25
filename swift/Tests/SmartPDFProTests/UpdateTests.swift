import AppKit
import Foundation
import Testing
@testable import SmartPDFPro

// MARK: - 资产匹配

@Suite("更新资产匹配")
struct UpdateAssetMatchingTests {
    private let hex = String(repeating: "ab", count: 32)
    private let checksumHex = String(repeating: "cd", count: 32)
    private let tag = "swift-v0.7.0"
    private var assetRoot: String { "https://github.com/small32/SmartPDF-Pro/releases/download/\(tag)" }

    private func release(json: String) throws -> UpdateRelease {
        try JSONDecoder().decode(UpdateRelease.self, from: Data(json.utf8))
    }

    private func baseJSON(assets: String, tag: String = "swift-v0.7.0",
                          draft: Bool = false, prerelease: Bool = false) -> String {
        """
        {
          "tag_name": "\(tag)",
          "name": "Swift 0.7.0",
          "body": "release body",
          "html_url": "https://github.com/small32/SmartPDF-Pro/releases/tag/\(tag)",
          "draft": \(draft),
          "prerelease": \(prerelease),
          "assets": [\(assets)]
        }
        """
    }

    private func archiveJSON(url: String? = nil, digest: String? = nil, size: Int = 6_000_000) -> String {
        """
        { "name": "SmartPDF-Pro-Swift-macOS-arm64.zip",
          "browser_download_url": "\(url ?? "\(assetRoot)/SmartPDF-Pro-Swift-macOS-arm64.zip")",
          "size": \(size), "digest": "\(digest ?? "sha256:\(hex)")" }
        """
    }

    private func signatureJSON(url: String? = nil, size: Int = 242, digest: String? = nil) -> String {
        """
        { "name": "SmartPDF-Pro-Swift-macOS-arm64.zip.sig",
          "browser_download_url": "\(url ?? "\(assetRoot)/SmartPDF-Pro-Swift-macOS-arm64.zip.sig")",
          "size": \(size), "digest": \(digest.map { "\"\($0)\"" } ?? "null") }
        """
    }

    private func checksumJSON(url: String? = nil, digest: String? = nil, size: Int = 101) -> String {
        """
        { "name": "SmartPDF-Pro-Swift-macOS-arm64.zip.sha256",
          "browser_download_url": "\(url ?? "\(assetRoot)/SmartPDF-Pro-Swift-macOS-arm64.zip.sha256")",
          "size": \(size), "digest": "\(digest ?? "sha256:\(checksumHex)")" }
        """
    }

    @Test func selectsSwiftAssetAndRejectsRustNamesakes() throws {
        let json = baseJSON(assets: """
          { "name": "SmartPDF-Pro-macOS-arm64.zip",
            "browser_download_url": "https://github.com/small32/SmartPDF-Pro/releases/download/v0.7.0/SmartPDF-Pro-macOS-arm64.zip",
            "size": 5000000, "digest": "sha256:\(hex)" },
          \(archiveJSON()),
          \(signatureJSON())
        """)
        let installable = try #require(UpdateService.findInstallable(in: try release(json: json)))
        #expect(installable.archive.name == "SmartPDF-Pro-Swift-macOS-arm64.zip")
        #expect(installable.archive.size == 6000000)
        #expect(installable.signature?.name.hasSuffix(".zip.sig") == true)
        #expect(installable.sha256 == hex)
        #expect(!installable.requiresChecksumConfirmation)
        #expect(installable.checksum == nil, "签名分支优先，不依赖 .sha256 资产")
    }

    @Test func missingSignatureYieldsNothing() throws {
        let json = baseJSON(assets: archiveJSON(url: "https://github.com/x/y/releases/download/swift-v0.7.0/SmartPDF-Pro-Swift-macOS-arm64.zip"))
        #expect(UpdateService.findInstallable(in: try release(json: json)) == nil)
    }

    @Test func missingSignatureRequiresExactChecksumPairAndConfirmation() throws {
        let json = baseJSON(assets: "\(archiveJSON()),\(checksumJSON())")
        let installable = try #require(UpdateService.findInstallable(in: try release(json: json)))
        #expect(installable.signature == nil)
        #expect(installable.requiresChecksumConfirmation)
        #expect(installable.checksum?.name == "SmartPDF-Pro-Swift-macOS-arm64.zip.sha256")
        #expect(installable.sha256 == hex)
    }

    @Test func officialUnsignedReleaseMatchesExactZIPAndChecksumPair() throws {
        let json = """
        {
          "tag_name": "swift-v0.6.1", "name": "Swift 0.6.1", "body": null,
          "html_url": "https://github.com/small32/SmartPDF-Pro/releases/tag/swift-v0.6.1",
          "draft": false, "prerelease": false,
          "assets": [
            { "name": "SmartPDF-Pro-Swift-macOS-arm64.zip",
              "browser_download_url": "https://github.com/small32/SmartPDF-Pro/releases/download/swift-v0.6.1/SmartPDF-Pro-Swift-macOS-arm64.zip",
              "size": 2835715, "digest": "sha256:96cedea320de9aed757b21c40773fc3bc240860835571e9ed608e7c40a8d48be" },
            { "name": "SmartPDF-Pro-Swift-macOS-arm64.zip.sha256",
              "browser_download_url": "https://github.com/small32/SmartPDF-Pro/releases/download/swift-v0.6.1/SmartPDF-Pro-Swift-macOS-arm64.zip.sha256",
              "size": 101, "digest": "sha256:5280e49fb88e66459648abc714bb75fc90556dbab1cba9ecf7d20d3d637a104b" }
          ]
        }
        """
        let installable = try #require(UpdateService.findInstallable(in: try release(json: json)))
        #expect(installable.requiresChecksumConfirmation)
        #expect(installable.sha256 == "96cedea320de9aed757b21c40773fc3bc240860835571e9ed608e7c40a8d48be")
        #expect(installable.checksum?.digest == "sha256:5280e49fb88e66459648abc714bb75fc90556dbab1cba9ecf7d20d3d637a104b")
        #expect(installable.archive.size == 2835715)
    }

    @Test func oversizedSignatureYieldsNothing() throws {
        let json = baseJSON(assets: "\(archiveJSON()),\(signatureJSON(size: 20000)),\(checksumJSON())")
        #expect(UpdateService.findInstallable(in: try release(json: json)) == nil)
    }

    @Test func invalidSignatureNeverDowngradesToChecksum() throws {
        for url in [
            "https://evil.example.com/SmartPDF-Pro-Swift-macOS-arm64.zip.sig",
            "http://github.com/small32/SmartPDF-Pro/releases/download/swift-v0.7.0/SmartPDF-Pro-Swift-macOS-arm64.zip.sig",
            "https://github.com/small32/SmartPDF-Pro/releases/download/swift-v0.6.0/SmartPDF-Pro-Swift-macOS-arm64.zip.sig",
            "https://github.com/small32/SmartPDF-Pro/releases/download/swift-v0.7.0/SmartPDF-Pro-Swift-macOS-arm64.zip.sig?x=1"
        ] {
            let json = baseJSON(assets: "\(archiveJSON()),\(signatureJSON(url: url)),\(checksumJSON())")
            #expect(UpdateService.findInstallable(in: try release(json: json)) == nil,
                    "异常 .sig 不得降级为无签名包：\(url)")
        }
    }

    @Test func invalidDigestsAreRejected() throws {
        for digest in ["", "\(String(repeating: "a", count: 64))", "md5:0123456789abcdef", "sha256:xyz", "sha256:\(String(repeating: "g", count: 64))", "sha256:\(String(repeating: "a", count: 63))"] {
            let json = baseJSON(assets: "\(archiveJSON(digest: digest)),\(signatureJSON()),\(checksumJSON())")
            #expect(UpdateService.findInstallable(in: try release(json: json)) == nil,
                    "digest 应被拒绝：\(digest)")
        }
    }

    @Test func nonGitHubHostsAreRejected() throws {
        let json = baseJSON(assets: """
          \(archiveJSON(url: "https://evil.example.com/SmartPDF-Pro-Swift-macOS-arm64.zip")),
          \(signatureJSON()),
          \(checksumJSON())
        """)
        #expect(UpdateService.findInstallable(in: try release(json: json)) == nil)
    }

    @Test func checksumURLAndDigestMustMatchOfficialRelease() throws {
        for url in [
            "https://github.com/other/SmartPDF-Pro/releases/download/swift-v0.7.0/SmartPDF-Pro-Swift-macOS-arm64.zip.sha256",
            "https://github.com/small32/SmartPDF-Pro/releases/download/swift-v0.6.0/SmartPDF-Pro-Swift-macOS-arm64.zip.sha256",
            "http://github.com/small32/SmartPDF-Pro/releases/download/swift-v0.7.0/SmartPDF-Pro-Swift-macOS-arm64.zip.sha256",
            "https://github.com/small32/SmartPDF-Pro/releases/download/swift-v0.7.0/SHA256SUMS.txt"
        ] {
            let json = baseJSON(assets: "\(archiveJSON()),\(checksumJSON(url: url))")
            #expect(UpdateService.findInstallable(in: try release(json: json)) == nil, "校验文件地址不符：\(url)")
        }
        let badDigest = baseJSON(assets: """
          \(archiveJSON()),
          { "name": "SmartPDF-Pro-Swift-macOS-arm64.zip.sha256",
            "browser_download_url": "\(assetRoot)/SmartPDF-Pro-Swift-macOS-arm64.zip.sha256",
            "size": 101, "digest": null }
        """)
        #expect(UpdateService.findInstallable(in: try release(json: badDigest)) == nil)
    }

    @Test func zeroSizedAssetsAreRejected() throws {
        let json = baseJSON(assets: "\(archiveJSON(size: 0)),\(signatureJSON()),\(checksumJSON())")
        #expect(UpdateService.findInstallable(in: try release(json: json)) == nil)
    }

    @Test func archiveNamesAreSwiftSpecific() {
        #expect(UpdateService.swiftArchiveName == "SmartPDF-Pro-Swift-macOS-arm64.zip")
        #expect(UpdateService.swiftChecksumName == "SmartPDF-Pro-Swift-macOS-arm64.zip.sha256")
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

    @Test func onlyStableThreeSegmentSwiftTagsAreAccepted() throws {
        for tag in ["swift-v0.7", "swift-v0.7.0-rc1", "swift-v0.7.0.1", "v0.7.0"] {
            #expect(!UpdateService.isValidStableSwiftTag(tag), "非法 tag：\(tag)")
        }
        #expect(UpdateService.isValidStableSwiftTag("swift-v0.7.0"))
        #expect(UpdateService.isValidStableSwiftTag("swift-v0.6.10"))
        let draft = baseJSON(assets: "\(archiveJSON()),\(signatureJSON())", draft: true)
        let prerelease = baseJSON(assets: "\(archiveJSON()),\(signatureJSON())", prerelease: true)
        #expect(UpdateService.findInstallable(in: try release(json: draft)) == nil)
        #expect(UpdateService.findInstallable(in: try release(json: prerelease)) == nil)
    }

    @Test func checksumParserMatchesOnlyExactArchiveName() {
        let file = "\(hex)  SmartPDF-Pro-Swift-macOS-arm64.zip\n"
        #expect(UpdateService.parseChecksum(text: file, for: "SmartPDF-Pro-Swift-macOS-arm64.zip") == hex)
        #expect(UpdateService.parseChecksum(text: "\(hex) *SmartPDF-Pro-Swift-macOS-arm64.zip\n",
                                            for: "SmartPDF-Pro-Swift-macOS-arm64.zip") == hex)
        #expect(UpdateService.parseChecksum(text: file, for: "other.zip") == nil)
        #expect(UpdateService.parseChecksum(text: "\(hex)  SmartPDF-Pro-Swift-macOS-arm64.zip\n\(checksumHex)  SmartPDF-Pro-Swift-macOS-arm64.zip\n",
                                            for: "SmartPDF-Pro-Swift-macOS-arm64.zip") == nil)
        #expect(UpdateService.parseChecksum(text: "broken line\n", for: "SmartPDF-Pro-Swift-macOS-arm64.zip") == nil)
    }

    @Test func verificationIdentityDistinguishesSignedAndUnsigned() throws {
        let signed = UpdateService.findInstallable(in: try release(json: baseJSON(assets: "\(archiveJSON()),\(signatureJSON())")))
        let unsigned = UpdateService.findInstallable(in: try release(json: baseJSON(assets: "\(archiveJSON()),\(checksumJSON())")))
        let signed2 = UpdateService.findInstallable(in: try release(json: baseJSON(assets: "\(archiveJSON()),\(signatureJSON(size: 243))")))
        #expect(signed?.verificationIdentity != unsigned?.verificationIdentity)
        #expect(signed?.verificationIdentity != signed2?.verificationIdentity)
        #expect(signed?.verificationIdentity == signed?.verificationIdentity)
    }
}

// MARK: - 校验原语

@Suite("更新下载状态生命周期")
@MainActor
struct UpdateDownloadLifecycleTests {
    private func makeUpdate(signatureURL: URL? = nil, signed: Bool = true) -> InstallableUpdate {
        let archive = UpdateAsset(
            name: "SmartPDF-Pro-Swift-macOS-arm64.zip",
            browserDownloadURL: URL(string: "https://github.com/small32/SmartPDF-Pro/releases/download/swift-v0.6.1/archive.zip")!,
            size: 1024, digest: "sha256:" + String(repeating: "a", count: 64)
        )
        let signature = signed ? UpdateAsset(
            name: "SmartPDF-Pro-Swift-macOS-arm64.zip.sig",
            browserDownloadURL: signatureURL ?? URL(string: "https://github.com/small32/SmartPDF-Pro/releases/download/swift-v0.6.1/archive.zip.sig")!,
            size: 200, digest: nil
        ) : nil
        let checksum = signed ? nil : UpdateAsset(
            name: "SmartPDF-Pro-Swift-macOS-arm64.zip.sha256",
            browserDownloadURL: URL(string: "https://github.com/small32/SmartPDF-Pro/releases/download/swift-v0.6.1/archive.zip.sha256")!,
            size: 101, digest: "sha256:" + String(repeating: "c", count: 64)
        )
        return InstallableUpdate(
            archive: archive,
            signature: signature,
            checksum: checksum,
            sha256: archive.digest!.replacingOccurrences(of: "sha256:", with: "")
        )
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

    @Test func cancelDuringSlowVerificationImmediatelyUnblocksRetry() async throws {
        let service = makeService()
        let entered = NSLock()
        let release = NSLock()
        var verifierEntered = false
        var allowVerification = false
        service.signatureFetcher = { _, _ in Data("signature".utf8) }
        service.archiveFetcher = { _, _ in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("verify-cancel-\(UUID().uuidString).zip")
            try Data("archive".utf8).write(to: url)
            return url
        }
        service.archiveVerifier = { _, _, _ in
            entered.withLock { verifierEntered = true }
            while !release.withLock({ allowVerification }) {
                try await Task.sleep(nanoseconds: 10_000_000)
            }
        }
        service.downloadAndVerify(makeUpdate())
        for _ in 0..<100 where !entered.withLock({ verifierEntered }) {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        #expect(entered.withLock { verifierEntered })
        service.cancelDownload()
        #expect(!service.isDownloading, "即使校验线程尚未响应取消，界面也必须立即恢复可重试")
        release.withLock { allowVerification = true }
        try await Task.sleep(nanoseconds: 120_000_000)
        #expect(service.stagedPackage == nil, "取消后的旧任务不得再提交暂存包")
        service.archiveVerifier = { _, _, _ in }
        service.downloadAndVerify(makeUpdate())
        try await waitUntilIdle(service)
        #expect(service.stagedPackage != nil)
    }

    @Test func cleansOnlyStaleStagedArchives() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory())
        let old = folder.appendingPathComponent("smartpdf-update-\(UUID().uuidString).zip")
        let fresh = folder.appendingPathComponent("smartpdf-update-\(UUID().uuidString).zip")
        try Data("old".utf8).write(to: old)
        try Data("fresh".utf8).write(to: fresh)
        defer { try? FileManager.default.removeItem(at: old); try? FileManager.default.removeItem(at: fresh) }
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(-7200)], ofItemAtPath: old.path)
        UpdateService.cleanStaleStagedArchives()
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(FileManager.default.fileExists(atPath: fresh.path))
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

    @Test func unsignedUpdateRequiresExplicitChecksumConfirmationBeforeDownload() async throws {
        let service = makeService()
        var archiveRequested = false
        service.archiveFetcher = { _, _ in
            archiveRequested = true
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("update-unsigned-\(UUID().uuidString).zip")
            try Data("archive".utf8).write(to: url)
            return url
        }
        service.checksumVerifier = { _, _ in }
        let update = makeUpdate(signed: true).archive
        let unsigned = InstallableUpdate(archive: update, signature: nil, checksum: nil,
                                         sha256: String(repeating: "a", count: 64))
        #expect(unsigned.requiresChecksumConfirmation)

        service.downloadAndVerify(unsigned)
        #expect(!service.isDownloading)
        #expect(!archiveRequested)
        #expect(service.errorMessage?.contains("确认") == true)
        #expect(service.stagedPackage == nil)

        service.errorMessage = nil
        service.downloadAndVerify(unsigned, confirmChecksumOnly: true)
        #expect(service.isDownloading)
        try await waitUntilIdle(service)
        #expect(archiveRequested)
        #expect(service.errorMessage == nil)
        let staged = try #require(service.stagedPackage)
        #expect(staged.update.requiresChecksumConfirmation)
        service.setAvailability(false)
    }

    @Test func signedUpdateNeverDowngradesWhenConfirmChecksumOnlyIsPassed() async throws {
        let service = makeService()
        var receivedSignature: Data?
        var checksumVerifierCalled = false
        service.signatureFetcher = { _, _ in Data("signature".utf8) }
        service.archiveFetcher = { _, _ in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("update-signed-\(UUID().uuidString).zip")
            try Data("archive".utf8).write(to: url)
            return url
        }
        service.archiveVerifier = { _, signature, _ in receivedSignature = signature }
        service.checksumVerifier = { _, _ in checksumVerifierCalled = true }

        service.downloadAndVerify(makeUpdate(), confirmChecksumOnly: true)
        try await waitUntilIdle(service)
        #expect(receivedSignature == Data("signature".utf8))
        #expect(!checksumVerifierCalled)
        #expect(service.stagedPackage?.update.requiresChecksumConfirmation == false)
        service.setAvailability(false)
    }

    @Test func cancelDownloadDiscardsStagedPackageAndBlocksInstall() async throws {
        let service = makeService()
        service.signatureFetcher = { _, _ in Data("signature".utf8) }
        service.archiveFetcher = { _, _ in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("update-cancel-\(UUID().uuidString).zip")
            try Data("archive".utf8).write(to: url)
            return url
        }
        service.archiveVerifier = { _, _, _ in }
        service.downloadAndVerify(makeUpdate())
        try await waitUntilIdle(service)
        let stagedURL = try #require(service.stagedPackage?.archiveURL)

        service.cancelDownload()
        #expect(service.stagedPackage == nil)
        #expect(!FileManager.default.fileExists(atPath: stagedURL.path))
        #expect(service.transferredBytes == 0)
        #expect(service.bytesPerSecond == 0)
        service.startInstall()
        #expect(!service.isInstalling)
    }

    @Test func downloadEntryRejectsUpdateWhoseIdentityDiffersFromSelectedRelease() async throws {
        let service = makeService()
        let digest = String(repeating: "a", count: 64)
        let checksumDigest = String(repeating: "c", count: 64)
        service.releaseFetcher = { [
            UpdateRelease(
                tagName: "swift-v0.9.9", name: nil, body: nil,
                htmlURL: URL(string: "https://github.com/small32/SmartPDF-Pro/releases/tag/swift-v0.9.9")!,
                draft: false, prerelease: false,
                assets: [
                    UpdateAsset(name: "SmartPDF-Pro-Swift-macOS-arm64.zip",
                                browserDownloadURL: URL(string: "https://github.com/small32/SmartPDF-Pro/releases/download/swift-v0.9.9/SmartPDF-Pro-Swift-macOS-arm64.zip")!,
                                size: 1024, digest: "sha256:\(digest)"),
                    UpdateAsset(name: "SmartPDF-Pro-Swift-macOS-arm64.zip.sha256",
                                browserDownloadURL: URL(string: "https://github.com/small32/SmartPDF-Pro/releases/download/swift-v0.9.9/SmartPDF-Pro-Swift-macOS-arm64.zip.sha256")!,
                                size: 101, digest: "sha256:\(checksumDigest)")
                ]
            )
        ] }
        await service.check()
        let selected = try #require(service.installable)
        #expect(selected.requiresChecksumConfirmation)

        var archiveRequested = false
        service.archiveFetcher = { _, _ in archiveRequested = true; throw CancellationError() }
        let signedInstead = makeUpdate(signed: true)
        service.downloadAndVerify(signedInstead, confirmChecksumOnly: true)
        #expect(!service.isDownloading)
        #expect(!archiveRequested)
        #expect(service.errorMessage?.contains("校验信息") == true)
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

    @Test func rejectsNonASCIIDigitsInVersionsAndDigests() {
        let arabicDigits = "١.٢.٣"
        #expect(VersionCompare.normalizedVersion("swift-v\(arabicDigits)") == nil)
        #expect(!UpdateService.isValidStableSwiftTag("swift-v\(arabicDigits)"))
        #expect(UpdateService.normalizedDigest("sha256:" + String(repeating: "١", count: 64)) == nil)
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
            browserDownloadURL: URL(string: "https://github.com/small32/SmartPDF-Pro/releases/download/swift-v0.6.1/SmartPDF-Pro-Swift-macOS-arm64.zip")!,
            size: 1024, digest: "sha256:\(digest)"
        )
        let signature = UpdateAsset(
            name: "SmartPDF-Pro-Swift-macOS-arm64.zip.sig",
            browserDownloadURL: URL(string: "https://github.com/small32/SmartPDF-Pro/releases/download/swift-v0.6.1/SmartPDF-Pro-Swift-macOS-arm64.zip.sig")!,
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
              "browser_download_url": "https://github.com/small32/SmartPDF-Pro/releases/download/\(tag)/SmartPDF-Pro-Swift-macOS-arm64.zip",
              "size": 1024, "digest": "sha256:\(digest)" },
            { "name": "SmartPDF-Pro-Swift-macOS-arm64.zip.sig",
              "browser_download_url": "https://github.com/small32/SmartPDF-Pro/releases/download/\(tag)/SmartPDF-Pro-Swift-macOS-arm64.zip.sig",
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

    @Test func sanitizesLineBreaksInMessage() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("smartpdf-log-sanitize-\(UUID().uuidString)")
        let originalDirectory = AppLogger.logDirectory
        let originalName = AppLogger.updateLogFileName
        defer {
            AppLogger.logDirectory = originalDirectory
            AppLogger.updateLogFileName = originalName
            try? FileManager.default.removeItem(at: dir)
        }
        AppLogger.logDirectory = dir
        AppLogger.updateLogFileName = "sanitize.log"
        AppLogger.record("第一行\n伪造日志\r第二行")
        let text = try String(contentsOf: dir.appendingPathComponent("sanitize.log"), encoding: .utf8)
        let lines = text.split(separator: "\n").filter { !$0.isEmpty }
        #expect(lines.count == 1)
        #expect(lines[0].hasSuffix(" 第一行 伪造日志 第二行"))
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

    @Test func rejectsVersionWithInjectedLine() {
        let confirmation = LaunchConfirmation()
        var lines: [String] = []
        confirmation.output = { lines.append($0) }
        confirmation.arm(version: "1.2.3\nSmartPDF-ready-9.9.9")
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

// MARK: - 检查策略与暂存包绑定

@Suite("更新检查策略")
@MainActor
struct UpdateCheckPolicyTests {
    private let digest = String(repeating: "a", count: 64)
    private let checksumDigest = String(repeating: "c", count: 64)
    private let tag = "swift-v0.9.0"
    private var root: String { "https://github.com/small32/SmartPDF-Pro/releases/download/swift-v0.9.0" }

    private func makeService() -> UpdateService {
        let service = UpdateService()
        service.preferences = Preferences(defaults: UserDefaults(suiteName: "UpdateCheckPolicyTests.\(UUID().uuidString)")!)
        return service
    }

    private func releaseJSON(signed: Bool, digest: String? = nil) -> String {
        let archiveDigest = digest ?? self.digest
        let companion = signed ? """
          { "name": "SmartPDF-Pro-Swift-macOS-arm64.zip.sig",
            "browser_download_url": "\(root)/SmartPDF-Pro-Swift-macOS-arm64.zip.sig",
            "size": 200, "digest": null }
        """ : """
          { "name": "SmartPDF-Pro-Swift-macOS-arm64.zip.sha256",
            "browser_download_url": "\(root)/SmartPDF-Pro-Swift-macOS-arm64.zip.sha256",
            "size": 101, "digest": "sha256:\(checksumDigest)" }
        """
        return """
        [{
          "tag_name": "\(tag)", "name": null, "body": null,
          "html_url": "https://github.com/small32/SmartPDF-Pro/releases/tag/\(tag)",
          "draft": false, "prerelease": false,
          "assets": [
            { "name": "SmartPDF-Pro-Swift-macOS-arm64.zip",
              "browser_download_url": "\(root)/SmartPDF-Pro-Swift-macOS-arm64.zip",
              "size": 1024, "digest": "sha256:\(archiveDigest)" },
            \(companion)
          ]
        }]
        """
    }

    private func setFetcher(_ service: UpdateService, json: String) {
        service.releaseFetcher = {
            try JSONDecoder().decode([UpdateRelease].self, from: Data(json.utf8))
        }
    }

    private func stage(_ service: UpdateService, update: InstallableUpdate, confirmChecksumOnly: Bool = false) async throws {
        service.signatureFetcher = { _, _ in Data("signature".utf8) }
        service.archiveFetcher = { _, _ in
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("update-policy-\(UUID().uuidString).zip")
            try Data("archive".utf8).write(to: url)
            return url
        }
        service.archiveVerifier = { _, _, _ in }
        service.checksumVerifier = { _, _ in }
        service.downloadAndVerify(update, confirmChecksumOnly: confirmChecksumOnly)
        let deadline = Date().addingTimeInterval(5)
        while service.isDownloading && Date() < deadline {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        #expect(!service.isDownloading)
        #expect(service.stagedPackage != nil)
    }

    @Test func manualCheckDoesNotSuppressIgnoredVersionButAutomaticDoes() async throws {
        let service = makeService()
        service.preferences.ignoredVersion = "0.9.0"
        setFetcher(service, json: releaseJSON(signed: true))
        var automaticCallbacks = 0
        service.onAutomaticUpdateFound = { automaticCallbacks += 1 }

        await service.check()
        #expect(service.isUpdateAvailable)
        #expect(service.installable != nil)
        #expect(automaticCallbacks == 0)

        await service.check(automatic: true)
        #expect(!service.isUpdateAvailable)
        #expect(service.installable == nil)
        #expect(automaticCallbacks == 0)
        #expect(service.infoMessage?.contains("已被忽略") == true)
    }

    @Test func automaticCheckNotifiesOnlyWhenLaunchPreferenceStillEnabled() async throws {
        let service = makeService()
        service.preferences.checksForUpdatesAtLaunch = false
        setFetcher(service, json: releaseJSON(signed: false))
        var notifications = 0
        service.onAutomaticUpdateFound = { notifications += 1 }

        await service.check(automatic: true)
        #expect(notifications == 0)
        #expect(service.isUpdateAvailable)

        service.preferences.checksForUpdatesAtLaunch = true
        await service.check(automatic: true)
        #expect(notifications == 1)
    }

    @Test func checkFailureKeepsVerifiedPackageInstallable() async throws {
        let service = makeService()
        setFetcher(service, json: releaseJSON(signed: true))
        await service.check()
        let update = try #require(service.installable)
        try await stage(service, update: update)
        let stagedURL = try #require(service.stagedPackage?.archiveURL)

        service.releaseFetcher = { throw URLError(.notConnectedToInternet) }
        await service.check()
        #expect(service.errorMessage?.contains("检查更新失败") == true)
        #expect(service.stagedPackage?.archiveURL == stagedURL)
        #expect(service.installable?.verificationIdentity == update.verificationIdentity)
        #expect(!service.isUpdateBusy)
        service.setAvailability(false)
        #expect(!FileManager.default.fileExists(atPath: stagedURL.path))
    }

    @Test func automaticIgnoredVersionDiscardsStagedPackage() async throws {
        let service = makeService()
        service.preferences.ignoredVersion = "0.9.0"
        setFetcher(service, json: releaseJSON(signed: true))
        await service.check()
        let update = try #require(service.installable)
        try await stage(service, update: update)
        let stagedURL = try #require(service.stagedPackage?.archiveURL)

        await service.check(automatic: true)
        #expect(!service.isUpdateAvailable)
        #expect(service.installable == nil)
        #expect(service.stagedPackage == nil)
        #expect(!FileManager.default.fileExists(atPath: stagedURL.path))
        #expect(service.installLocationProblem == nil)
    }

    @Test func stagedPackageIsInvalidatedWhenSameVersionChangesVerificationMode() async throws {
        let service = makeService()
        setFetcher(service, json: releaseJSON(signed: false))
        await service.check()
        let unsigned = try #require(service.installable)
        #expect(unsigned.requiresChecksumConfirmation)
        try await stage(service, update: unsigned, confirmChecksumOnly: true)
        let oldURL = try #require(service.stagedPackage?.archiveURL)

        setFetcher(service, json: releaseJSON(signed: true))
        await service.check()
        #expect(service.stagedPackage == nil)
        #expect(!FileManager.default.fileExists(atPath: oldURL.path))
        #expect(service.installable?.requiresChecksumConfirmation == false)

        try await stage(service, update: try #require(service.installable))
        setFetcher(service, json: releaseJSON(signed: false))
        await service.check()
        #expect(service.stagedPackage == nil)
        #expect(service.installable?.requiresChecksumConfirmation == true)
    }
}


@Suite("更新完成后旧进程退出")
@MainActor
struct UpdateRestartTests {
    @Test func successfulInstallSchedulesTerminationAndFallbackOnMainQueue() async throws {
        _ = NSApplication.shared
        let service = UpdateService()
        var events: [String] = []
        var scheduledFallback: (() -> Void)?
        service.requestApplicationTermination = { events.append("terminate") }
        service.scheduleFallbackExit = { forcedExit in
            events.append("schedule")
            scheduledFallback = forcedExit
        }
        service.forceExitAfterFailedTermination = { events.append("forced") }

        service.finishInstall(success: true, message: nil, version: "9.9.0")
        #expect(service.isRestartingAfterUpdate)
        #expect(!service.isInstalling)
        #expect(events == ["schedule"], "应先登记兜底退出，再异步发起正常终止")
        for _ in 0..<20 where !events.contains("terminate") { await Task.yield() }
        #expect(events == ["schedule", "terminate"])
        let fallback = try #require(scheduledFallback)
        fallback()
        #expect(events == ["schedule", "terminate", "forced"], "正常终止未结束进程时兜底必须强制退出旧实例")
    }

    @Test func failedInstallDoesNotRequestTermination() async throws {
        _ = NSApplication.shared
        let service = UpdateService()
        var events: [String] = []
        service.requestApplicationTermination = { events.append("terminate") }
        service.scheduleFallbackExit = { _ in events.append("schedule") }
        service.finishInstall(success: false, message: "安装失败", version: "9.9.0")
        for _ in 0..<5 { await Task.yield() }
        #expect(!service.isRestartingAfterUpdate)
        #expect(!service.isInstalling)
        #expect(service.errorMessage == "安装失败")
        #expect(events.isEmpty)
    }

    @Test func completedUpdateBypassesNormalTerminationGuardsEvenWithDirtyTab() {
        let service = UpdateService.shared
        let original = service.isRestartingAfterUpdate
        defer { service.isRestartingAfterUpdate = original }
        let delegate = AppDelegate()
        let store = DocumentStore()
        let tab = DocumentTab(url: URL(fileURLWithPath: "/tmp/update-dirty.pdf"), kind: .pdf)
        tab.isDirty = true
        store.tabs = [tab]
        delegate.store = store
        service.isRestartingAfterUpdate = true
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateNow,
                "安装事务已完成，旧实例必须退出，不能再次被未保存提示或安装中守卫拦截")
    }

    @Test func newProcessReapsVerifiedLingeringParentAfterGracePeriod() {
        var scheduled: (() -> Void)?
        var terminated: [Int32] = []
        let executable = "/Applications/SmartPDF Test.app/Contents/MacOS/SmartPDFPro"
        UpdateInstaller.scheduleLingeringParentCleanup(
            environment: [UpdateInstaller.updateParentPIDKey: "4242"],
            expectedExecutablePath: executable,
            schedule: { scheduled = $0 }, isAlive: { _ in true },
            processPath: { _ in executable }, systemParentPID: { 1 }, currentProcessID: { 5000 },
            terminate: { terminated.append($0) }
        )
        #expect(terminated.isEmpty, "必须等待首帧确认后的宽限期，不能立即结束旧进程")
        scheduled?()
        #expect(terminated == [4242])
    }

    @Test func parentReaperIgnoresExitedReusedOrUnrelatedProcess() {
        var scheduledCount = 0
        var terminated: [Int32] = []
        let executable = "/Applications/SmartPDF Test.app/Contents/MacOS/SmartPDFPro"
        func run(pid: String = "4242", alive: Bool, actualPath: String? = executable) {
            UpdateInstaller.scheduleLingeringParentCleanup(
                environment: [UpdateInstaller.updateParentPIDKey: pid],
                expectedExecutablePath: executable,
                schedule: { work in scheduledCount += 1; work() }, isAlive: { _ in alive },
                processPath: { _ in actualPath }, systemParentPID: { 1 }, currentProcessID: { 5000 },
                terminate: { terminated.append($0) }
            )
        }
        run(alive: false)
        run(alive: true, actualPath: "/Applications/Other.app/Contents/MacOS/Other")
        run(alive: true, actualPath: nil)
        run(pid: "not-a-pid", alive: true)
        run(pid: "5000", alive: true) // 与注入的 currentProcessID 相同：绝不能结束自身
        #expect(terminated.isEmpty)
        #expect(scheduledCount == 3, "仅有效的其他存活 PID 才进入宽限期检查")
    }

    @Test func legacyParentWithoutInjectedPIDIsIdentifiedByKernelParentRelation() {
        var scheduled: (() -> Void)?
        var terminated: [Int32] = []
        // 0.6.5 父进程只设置了确认版本，没有设置新增的父 PID 环境变量。
        UpdateInstaller.scheduleLingeringParentCleanup(
            environment: ["SMARTPDF_UPDATE_CONFIRM": "0.6.6"],
            expectedExecutablePath: "/Applications/SmartPDF Pro.app/Contents/MacOS/SmartPDFPro",
            schedule: { scheduled = $0 }, isAlive: { _ in true },
            processPath: { _ in nil }, // 旧进程可执行文件已移到暂存备份，proc_pidpath 可能返回空。
            systemParentPID: { 39715 }, currentProcessID: { 39734 },
            terminate: { terminated.append($0) }
        )
        #expect(terminated.isEmpty)
        scheduled?()
        #expect(terminated == [39715])
    }

    @Test func legacyParentReaperDoesNotKillWhenChildWasReparented() {
        var scheduled: (() -> Void)?
        var terminated: [Int32] = []
        UpdateInstaller.scheduleLingeringParentCleanup(
            environment: ["SMARTPDF_UPDATE_CONFIRM": "0.6.6"],
            expectedExecutablePath: "/Applications/SmartPDF Pro.app/Contents/MacOS/SmartPDFPro",
            schedule: { scheduled = $0 }, isAlive: { _ in true },
            processPath: { _ in "/Applications/Unrelated.app/Contents/MacOS/Other" },
            systemParentPID: { 1 }, currentProcessID: { 39734 },
            terminate: { terminated.append($0) }
        )
        scheduled?()
        #expect(terminated.isEmpty, "原父进程已退出并由 launchd 托管时不得向其他进程发信号")
    }
}
