import AppKit
import CryptoKit
import Foundation

#if !arch(arm64)
#error("SmartPDF Pro Swift 版仅支持 Apple Silicon (arm64)")
#endif

/// 产品版本号单一来源：swift/Sources/SmartPDFPro/Resources/VERSION，
/// build_app.sh 组装 .app 时把它同步进 Info.plist。
enum AppVersion {
    static var current: String? {
        if let fromInfoPlist = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           let normalized = VersionCompare.normalizedVersion(fromInfoPlist), !normalized.isEmpty {
            return normalized
        }
        guard let url = Bundle.module.url(forResource: "VERSION", withExtension: nil),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        return VersionCompare.normalizedVersion(text)
    }
}

struct UpdateAsset: Decodable, Identifiable {
    let name: String
    let browserDownloadURL: URL
    let size: Int64
    let digest: String?

    var id: String { name }

    enum CodingKeys: String, CodingKey {
        case name
        case browserDownloadURL = "browser_download_url"
        case size
        case digest
    }
}

struct UpdateRelease: Decodable, Identifiable {
    let tagName: String
    let name: String?
    let body: String?
    let htmlURL: URL
    let draft: Bool
    let prerelease: Bool
    let assets: [UpdateAsset]

    var id: String { tagName }

    enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case body
        case htmlURL = "html_url"
        case draft
        case prerelease
        case assets
    }
}

struct InstallableUpdate {
    let archive: UpdateAsset
    let signature: UpdateAsset?
    let checksum: UpdateAsset?
    let sha256: String

    init(
        archive: UpdateAsset,
        signature: UpdateAsset?,
        checksum: UpdateAsset? = nil,
        sha256: String
    ) {
        self.archive = archive
        self.signature = signature
        self.checksum = checksum
        self.sha256 = sha256
    }

    var requiresChecksumConfirmation: Bool { signature == nil }

    /// 暂存包与发布资产绑定：同一版本在 sha256-only 与 .sig 之间切换时身份不同，旧包必须作废。
    var verificationIdentity: String {
        [
            archive.name, sha256, "\(archive.size)",
            signature.map { "sig:\($0.name):\($0.size):\($0.digest ?? "")" } ?? "unsigned",
            checksum.map { "sha256:\($0.name):\($0.size):\($0.digest ?? "")" } ?? "no-checksum"
        ].joined(separator: "|")
    }
}

struct StagedPackage {
    let archiveURL: URL
    let update: InstallableUpdate
    let version: String
}

enum UpdateDownloadError: LocalizedError {
    case badResponse
    case sizeMismatch
    case digestMismatch
    case signatureInvalid
    case signerListMissing

    var errorDescription: String? {
        switch self {
        case .badResponse: return "下载更新失败：服务器响应无效。"
        case .sizeMismatch: return "安装包大小校验失败，已停止更新。"
        case .digestMismatch: return "安装包 SHA-256 校验失败，已停止更新。"
        case .signatureInvalid: return "发布者签名验证失败，已停止更新。"
        case .signerListMissing: return "缺少发布者公钥列表，已停止更新。"
        }
    }
}

@MainActor
final class UpdateService: ObservableObject {
    static let shared = UpdateService()

    @Published private(set) var release: UpdateRelease?
    @Published private(set) var isChecking = false
    @Published private(set) var isDownloading = false
    @Published private(set) var downloadProgress: Double?
    @Published private(set) var transferredBytes: Int64 = 0
    @Published private(set) var bytesPerSecond: Double = 0
    @Published private(set) var isUpdateAvailable = false
    @Published private(set) var installable: InstallableUpdate?
    @Published private(set) var stagedPackage: StagedPackage?
    @Published private(set) var isInstalling = false
    /// 新版已完成首帧确认且安装事务成功；此后旧实例只负责立即退出，不再询问未保存文档。
    var isRestartingAfterUpdate = false
    @Published private(set) var installLocationProblem: String?
    @Published var errorMessage: String?
    @Published var infoMessage: String?

    var preferences: Preferences = .shared
    /// 启动自动检查发现可安装的新版本时回调（用于打开更新面板）。
    var onAutomaticUpdateFound: (() -> Void)?
    /// 安装安全前置：存在未保存修改或打印/转换进行中时禁止替换应用（由 AppDelegate 注入）。
    var hasUnsavedDocuments: () -> Bool = { false }
    var isPrintingBusy: () -> Bool = { false }
    // 安装成功后的退出动作可注入，确保测试不会真的结束测试进程。
    var requestApplicationTermination: () -> Void = { NSApp.terminate(nil) }
    var scheduleFallbackExit: (@escaping () -> Void) -> Void = { forcedExit in
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 3, execute: forcedExit)
    }
    var forceExitAfterFailedTermination: () -> Void = {
        AppLogger.record("旧实例未在宽限期内退出，强制结束旧进程")
        _exit(EXIT_SUCCESS)
    }

    // 仓库同时发布 Rust（v*）与 Swift（swift-v*）两个列车，不能用仓库级 /releases/latest，
    // 否则较新的 Rust 正式版会遮蔽 Swift 更新。拉取正式发布列表后在本地按 swift-v* 筛选。
    private static let checkTimeout: TimeInterval = 30
    private static let maxCheckAttempts = 3
    var checkEndpoint = URL(string: "https://api.github.com/repos/small32/SmartPDF-Pro/releases?per_page=100")!
    private var downloadHandle: Task<Void, Never>?
    private var installHandle: Task<Void, Never>?
    private var installPanel: InstallProgressDialog?
    private var downloadGeneration = 0
    private var lastTransferBytes: Int64 = 0
    private var lastTransferSample = Date()

    /// 检查、下载、安装三个更新事务互斥，避免检查使已暂存包失效时与安装读取竞争。
    var isUpdateBusy: Bool { isChecking || isDownloading || isInstalling }

    // 测试注入点：默认走真实网络/校验；仅在单元测试中替换以覆盖成功、失败、取消状态。
    var releaseFetcher: (() async throws -> [UpdateRelease])?
    var signatureFetcher: ((URL, Int) async throws -> Data)?
    var archiveFetcher: ((UpdateAsset, Int) async throws -> URL)?
    var archiveVerifier: ((URL, Data, InstallableUpdate) async throws -> Void)?
    var checksumVerifier: ((URL, InstallableUpdate) async throws -> Void)?
    var archiveStager: ((URL) throws -> URL)?
    /// 仅供传输层端到端测试指向本地 HTTP 服务；生产默认只允许 https://github.com 初始地址。
    var archiveStartValidator: (URL) -> Bool = ArchiveDownloadDelegate.isAllowedStartURL
    /// 仅供传输层端到端测试验证逐跳重定向策略；生产默认只允许 GitHub 所属 HTTPS 域。
    var redirectValidator: (URL?) -> Bool = ArchiveDownloadDelegate.allowedUpdateRedirect
    /// 仅供测试注入自定义 URLSessionConfiguration（例如本地服务器/协议桩）；生产使用 ephemeral 配置。
    var downloadConfigurationFactory: () -> URLSessionConfiguration = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 60
        configuration.timeoutIntervalForResource = 900
        return configuration
    }
    /// 仅供测试注入检查会话与退避；生产固定 30 秒超时与有限次瞬时故障重试。
    var checkSessionFactory: (TimeInterval) -> URLSession = { timeout in
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        configuration.timeoutIntervalForResource = timeout
        return URLSession(configuration: configuration)
    }
    var checkRetryDelayNanoseconds: UInt64 = 600_000_000

    func check(automatic: Bool = false) async {
        guard !isUpdateBusy else { return }
        guard let currentVersion = AppVersion.current else {
            errorMessage = "无法读取当前版本号，请重新安装应用。"
            return
        }
        isChecking = true
        errorMessage = nil
        infoMessage = nil
        defer { isChecking = false }
        do {
            let releases: [UpdateRelease]
            if let releaseFetcher {
                releases = try await releaseFetcher()
            } else {
                releases = try await fetchSwiftReleases()
            }
            guard let decoded = Self.selectSwiftRelease(from: releases) else {
                release = nil
                isUpdateAvailable = false
                installable = nil
                discardStagedPackage()
                installLocationProblem = nil
                infoMessage = "尚未发现 Swift 版本的正式发布。"
                AppLogger.record("\(automatic ? "启动" : "手动")检查更新：仓库中没有 swift-v* 正式发布")
                return
            }
            AppLogger.record("\(automatic ? "启动" : "手动")检查更新：发现 Swift 发布 \(decoded.tagName)")
            release = decoded
            let tag = decoded.tagName
            let newer = VersionCompare.isNewer(tag, than: currentVersion)
            guard newer else {
                isUpdateAvailable = false
                installable = nil
                discardStagedPackage()
                installLocationProblem = nil
                return
            }
            isUpdateAvailable = true
            installable = Self.findInstallable(in: decoded)
            if let staged = stagedPackage,
               staged.version != VersionCompare.normalizedVersion(tag)
                || staged.update.verificationIdentity != installable?.verificationIdentity {
                discardStagedPackage()
            }
            refreshInstallLocationProblem()
            if VersionCompare.isIgnored(tag, by: preferences.ignoredVersion) {
                if automatic {
                    isUpdateAvailable = false
                    installable = nil
                    discardStagedPackage()
                    installLocationProblem = nil
                    infoMessage = "版本 \(tag) 已被忽略，不再提示。可在设置中恢复提醒。"
                    AppLogger.record("版本 \(tag) 在忽略列表中，跳过提示")
                    return
                }
                AppLogger.record("手动检查：版本 \(tag) 已在忽略列表中，仍开放安装入口")
            }
            if automatic {
                guard preferences.checksForUpdatesAtLaunch else {
                    AppLogger.record("启动检查发现新版本 \(tag)，但启动提醒偏好已关闭")
                    return
                }
                AppLogger.record("启动检查发现新版本 \(tag)")
                onAutomaticUpdateFound?()
            }
        } catch {
            AppLogger.record("检查更新失败：\(error.localizedDescription)")
            errorMessage = "检查更新失败：\(error.localizedDescription)"
        }
    }

    private func fetchSwiftReleases() async throws -> [UpdateRelease] {
        var lastError: Error?
        for attempt in 0..<Self.maxCheckAttempts {
            try Task.checkCancellation()
            do {
                let session = checkSessionFactory(Self.checkTimeout)
                defer { session.finishTasksAndInvalidate() }
                let (data, response) = try await session.data(from: checkEndpoint)
                guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
                guard (200..<300).contains(http.statusCode) else {
                    throw NSError(domain: "UpdateCheck", code: http.statusCode, userInfo: [
                        NSLocalizedDescriptionKey: "GitHub returned \(http.statusCode)"
                    ])
                }
                return try JSONDecoder().decode([UpdateRelease].self, from: data)
            } catch {
                lastError = error
                guard attempt < Self.maxCheckAttempts - 1,
                      Self.isTransientCheckError(error), !Task.isCancelled else { throw error }
                try await Task.sleep(nanoseconds: checkRetryDelayNanoseconds * UInt64(attempt + 1))
            }
        }
        throw lastError ?? URLError(.badServerResponse)
    }

    private static func isTransientCheckError(_ error: Error) -> Bool {
        if isCancellation(error) { return false }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .timedOut, .networkConnectionLost, .notConnectedToInternet,
                 .cannotConnectToHost, .cannotFindHost:
                return true
            default:
                return false
            }
        }
        let nsError = error as NSError
        return nsError.domain == "UpdateCheck" && (500..<600).contains(nsError.code)
    }

    private func matchesSelectedUpdate(_ update: InstallableUpdate) -> Bool {
        guard let installable else { return release == nil }
        return installable.verificationIdentity == update.verificationIdentity
    }

    func downloadAndVerify(_ update: InstallableUpdate, confirmChecksumOnly: Bool = false) {
        guard !isDownloading, !isChecking, !isInstalling else { return }
        guard preferences.allowsOnlineInstall else {
            errorMessage = "设置中已关闭在线安装，请在设置中开启或从发布页手动下载。"
            return
        }
        guard matchesSelectedUpdate(update) else {
            errorMessage = "发布包的校验信息已变化，请重新检查更新后再下载。"
            return
        }
        guard !update.requiresChecksumConfirmation || confirmChecksumOnly else {
            errorMessage = "该版本未提供发布者签名，需明确确认仅按 SHA-256 校验后才会下载。"
            return
        }
        discardStagedPackage()
        downloadGeneration += 1
        let generation = downloadGeneration
        isDownloading = true
        errorMessage = nil
        infoMessage = nil
        downloadProgress = 0
        transferredBytes = 0
        bytesPerSecond = 0
        lastTransferBytes = 0
        lastTransferSample = Date()
        downloadHandle = Task { [weak self] in
            guard let self else { return }
            // 无论成功、失败、取消或抛出意外错误，都必须退出 downloading 状态，
            // 否则安装入口与后续检查会被永久拦截。
            defer {
                if self.downloadGeneration == generation {
                    self.downloadHandle = nil
                    self.downloadProgress = nil
                    self.transferredBytes = 0
                    self.bytesPerSecond = 0
                    self.isDownloading = false
                }
            }
            do {
                let signature: Data? = try await {
                    guard let asset = update.signature else { return nil }
                    return try await (self.signatureFetcher ?? self.fetchSmall)(asset.browserDownloadURL, 16_384)
                }()
                try Task.checkCancellation()
                let usesDefaultTransport = self.archiveFetcher == nil
                let archiveURL = try await (self.archiveFetcher ?? self.downloadArchive)(update.archive, 256_000_000)
                // 默认传输层下载到由代理拥有的临时文件，暂存复制后即可清理；注入的测试 URL 不归下载器所有。
                defer { if usesDefaultTransport { try? FileManager.default.removeItem(at: archiveURL) } }
                if let signature {
                    try await (self.archiveVerifier ?? self.verifyArchive)(archiveURL, signature, update)
                } else {
                    try await (self.checksumVerifier ?? self.verifyChecksumArchive)(archiveURL, update)
                }
                try Task.checkCancellation()
                guard self.downloadGeneration == generation, self.matchesSelectedUpdate(update) else { return }
                let stagedArchive = try (self.archiveStager ?? Self.stageCopy)(archiveURL)
                try Task.checkCancellation()
                guard self.downloadGeneration == generation, self.matchesSelectedUpdate(update) else {
                    try? FileManager.default.removeItem(at: stagedArchive)
                    return
                }
                self.stagedPackage = StagedPackage(
                    archiveURL: stagedArchive,
                    update: update,
                    version: VersionCompare.normalizedVersion(self.release?.tagName ?? "") ?? ""
                )
                self.infoMessage = "更新包已下载并通过校验，可以安装并重新启动。"
                AppLogger.record("更新包 \(update.archive.name) 下载并验签通过")
            } catch {
                guard self.downloadGeneration == generation else { return }
                if Self.isCancellation(error) || Task.isCancelled {
                    self.infoMessage = "已取消下载。"
                    AppLogger.record("已取消下载更新包")
                } else {
                    let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                    self.errorMessage = message
                    AppLogger.record("更新下载失败：\(message)")
                }
            }
        }
    }

    func cancelDownload() {
        // 哈希计算与 ssh-keygen 在 detached 任务中无法即时响应取消：立即递增代次并复位状态，
        // 让运行中的任务在提交暂存前因代次不匹配而退出，避免重试被旧状态卡死。
        downloadGeneration += 1
        downloadHandle?.cancel()
        downloadHandle = nil
        discardStagedPackage()
        isDownloading = false
        infoMessage = "已取消下载。"
        downloadProgress = nil
        transferredBytes = 0
        bytesPerSecond = 0
    }

    func startInstall() {
        guard let staged = stagedPackage, !isUpdateBusy else { return }
        guard matchesSelectedUpdate(staged.update) else {
            errorMessage = "暂存包的校验信息已变化，请重新下载后再安装。"
            discardStagedPackage()
            return
        }
        guard preferences.allowsOnlineInstall else {
            errorMessage = "设置中已关闭在线安装，无法安装更新。"
            return
        }
        if hasUnsavedDocuments() {
            errorMessage = "有未保存的文档修改，请先保存或关闭相应标签后再安装更新。"
            return
        }
        if isPrintingBusy() {
            errorMessage = "正在打印或转换打印内容，请先完成或取消后再安装更新。"
            return
        }
        isInstalling = true
        isRestartingAfterUpdate = false
        errorMessage = nil
        infoMessage = nil
        let version = staged.version
        let archiveURL = staged.archiveURL
        setWindowsEnabled(false, keeping: nil)
        beginInstallInputGuard()
        let panel = InstallProgressDialog()
        installPanel = panel
        panel.show()
        AppLogger.record("开始安装 \(version)")
        installHandle = Task.detached(priority: .utility) { [self] in
            do {
                try UpdateInstaller.install(
                    stagedArchive: archiveURL,
                    expectedVersion: version,
                    expectedArchitecture: Self.machineArchitecture
                )
                await MainActor.run { finishInstall(success: true, message: nil, version: version) }
            } catch {
                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                await MainActor.run { finishInstall(success: false, message: message, version: version) }
            }
        }
    }

    func finishInstall(success: Bool, message: String?, version: String) {
        installHandle = nil
        installPanel?.close()
        installPanel = nil
        setWindowsEnabled(true, keeping: nil)
        endInstallInputGuard()
        isInstalling = false
        guard success else {
            if let message {
                errorMessage = message
                AppLogger.record("安装 \(version) 失败：\(message)")
            }
            return
        }
        discardStagedPackage()
        isRestartingAfterUpdate = true
        AppLogger.record("安装 \(version) 成功，新版启动已确认，旧实例退出")
        // NSApp.terminate 可能被普通退出流程（面板/未保存提示/重入）拦下；
        // 先排空当前安装回调，再发起终止，并用独立队列兜底，确保旧进程一定被替换。
        let forcedExit = forceExitAfterFailedTermination
        scheduleFallbackExit(forcedExit)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.isRestartingAfterUpdate else { return }
            self.requestApplicationTermination()
        }
    }

    /// 安装事务期间禁用所有窗口，防止用户在启动确认前继续编辑。
    private func setWindowsEnabled(_ enabled: Bool, keeping panel: NSWindow?) {
        // 恢复时必须遍历所有窗口：安装期间被隐藏或移走的窗口若仍保持 ignoresMouseEvents，
        // 安装失败后就永久无法点击。
        for window in NSApp.windows where window !== panel {
            if enabled {
                window.ignoresMouseEvents = false
            } else if window.isVisible {
                window.ignoresMouseEvents = true
            }
        }
    }

    private var installInputMonitor: Any?

    private func beginInstallInputGuard() {
        guard installInputMonitor == nil else { return }
        installInputMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
        ) { [weak self] event in
            guard let self, self.isInstalling else { return event }
            return nil
        }
    }

    private func endInstallInputGuard() {
        guard let monitor = installInputMonitor else { return }
        NSEvent.removeMonitor(monitor)
        installInputMonitor = nil
    }

    /// 启动清理上次崩溃遗留的暂存 ZIP（最多 256MB/个），仅清理一小时前的旧副本。
    static func cleanStaleStagedArchives(now: Date = Date(), olderThan: TimeInterval = 3600) {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory())
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return }
        for name in names where name.hasPrefix("smartpdf-update-") && name.hasSuffix(".zip") {
            let url = folder.appendingPathComponent(name)
            guard let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
                  let modified = attrs[.modificationDate] as? Date,
                  now.timeIntervalSince(modified) > olderThan else { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }

    /// 「忽略此版本/取消忽略」后由界面调用，重新评估当前可用性。
    func setAvailability(_ available: Bool) {
        isUpdateAvailable = available
        if !available { installable = nil; discardStagedPackage() }
        refreshInstallLocationProblem()
    }

    private func refreshInstallLocationProblem() {
        guard isUpdateAvailable, installable != nil else {
            installLocationProblem = nil
            return
        }
        do {
            _ = try UpdateInstaller.appTarget()
            installLocationProblem = nil
        } catch {
            installLocationProblem = error.localizedDescription
        }
    }

    // MARK: - 下载与校验

    /// 签名文件与安装包共用受限传输：逐跳重定向策略与接收过程中的字节上限由同一代理执行。
    private func downloadBounded(
        _ url: URL,
        limit: Int64,
        expectedSize: Int64?,
        progress: ((Int64, Int64?) -> Void)? = nil
    ) async throws -> URL {
        guard archiveStartValidator(url) else { throw UpdateDownloadError.badResponse }
        let configuration = downloadConfigurationFactory()
        configuration.timeoutIntervalForRequest = min(configuration.timeoutIntervalForRequest, 60)
        configuration.timeoutIntervalForResource = min(configuration.timeoutIntervalForResource, 900)
        let delegate = ArchiveDownloadDelegate()
        delegate.limit = limit
        delegate.redirectPolicy = redirectValidator
        // 主线程更新可能被其他任务占满：先保留每次真实进度采样，再由单一主线程任务依次发布，
        // 既避免堆积过期任务，也避免只看到首尾两个值。
        let progressGate = NSLock()
        var progressScheduled = false
        var progressFinished = false
        var pendingSamples: [(written: Int64, expected: Int64?)] = []
        var progressTask: Task<Void, Never>?
        if let progress {
            delegate.onProgress = { [weak delegate] _, _ in
                guard let delegate else { return }
                progressGate.withLock {
                    guard !progressFinished else { return }
                    let snapshot = delegate.progressSnapshot
                    if pendingSamples.count >= 128 {
                        // 主线程长时间无法消费时合并到最后一个待发样本，保留最早进度与最新值。
                        pendingSamples[pendingSamples.count - 1] = snapshot
                    } else {
                        pendingSamples.append(snapshot)
                    }
                    guard !progressScheduled else { return }
                    progressScheduled = true
                    progressTask = Task { @MainActor in
                        while true {
                            let batch = progressGate.withLock { () -> [(written: Int64, expected: Int64?)] in
                                let samples = pendingSamples
                                pendingSamples.removeAll(keepingCapacity: true)
                                return samples
                            }
                            for sample in batch { progress(sample.written, sample.expected) }
                            let more = progressGate.withLock { () -> Bool in
                                if pendingSamples.isEmpty {
                                    progressScheduled = false
                                    return false
                                }
                                return true
                            }
                            if !more { return }
                        }
                    }
                }
            }
        }
        delegate.onLimitExceeded = { [weak delegate] in delegate?.markLimitExceeded() }
        // 显式 URLSessionDownloadTask 保证会话级 delegate 的进度、超限取消、重定向与完成回调真实送达。
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let location = try await delegate.download(url, session: session)
        // 主线程拥塞时也必须先把已接收字节的进度发布出去，再进入事务收尾清理。
        let pending = progressGate.withLock { () -> Task<Void, Never>? in
            progressFinished = true
            return progressTask
        }
        await pending?.value
        guard !delegate.exceededLimit else {
            try? FileManager.default.removeItem(at: location)
            throw UpdateDownloadError.sizeMismatch
        }
        guard let status = delegate.httpStatusCode, (200..<300).contains(status) else {
            try? FileManager.default.removeItem(at: location)
            throw UpdateDownloadError.badResponse
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: location.path)[.size] as? Int) ?? 0
        guard size > 0, Int64(size) <= limit, expectedSize == nil || Int64(size) == expectedSize else {
            try? FileManager.default.removeItem(at: location)
            throw UpdateDownloadError.sizeMismatch
        }
        return location
    }

    private func fetchSmall(_ url: URL, limit: Int) async throws -> Data {
        let location: URL
        do {
            location = try await downloadBounded(url, limit: Int64(limit), expectedSize: nil)
        } catch UpdateDownloadError.sizeMismatch {
            throw UpdateDownloadError.badResponse
        }
        defer { try? FileManager.default.removeItem(at: location) }
        return try Data(contentsOf: location)
    }

    func downloadArchive(_ asset: UpdateAsset, limit: Int) async throws -> URL {
        let generation = downloadGeneration
        return try await downloadBounded(
            asset.browserDownloadURL,
            limit: min(asset.size, Int64(limit)),
            expectedSize: asset.size
        ) { [weak self] written, expected in
            guard let self, self.isDownloading, self.downloadGeneration == generation else { return }
            let now = Date()
            let elapsed = max(now.timeIntervalSince(self.lastTransferSample), 0.001)
            let delta = max(written - self.lastTransferBytes, 0)
            self.lastTransferBytes = written
            self.lastTransferSample = now
            self.transferredBytes = written
            self.bytesPerSecond = Double(delta) / elapsed
            let total = expected ?? asset.size
            self.downloadProgress = total > 0 ? min(Double(written) / Double(total), 1.0) : nil
        }
    }

    private func verifyArchive(_ archiveURL: URL, signature: Data, against update: InstallableUpdate) async throws {
        let digest = try await Task.detached(priority: .userInitiated) {
            try Self.sha256(of: archiveURL)
        }.value
        guard digest == update.sha256 else {
            throw UpdateDownloadError.digestMismatch
        }
        guard let signersURL = Bundle.main.url(forResource: "update-signers", withExtension: nil)
                ?? Bundle.module.url(forResource: "update-signers", withExtension: nil) else {
            throw UpdateDownloadError.signerListMissing
        }
        let valid = await Task.detached(priority: .utility) {
            Self.verifyEd25519(archiveURL: archiveURL, signature: signature, signersURL: signersURL)
        }.value
        guard valid else {
            throw UpdateDownloadError.signatureInvalid
        }
    }

    private func verifyChecksumArchive(_ archiveURL: URL, against update: InstallableUpdate) async throws {
        guard let checksum = update.checksum else { throw UpdateDownloadError.badResponse }
        let checksumData = try await fetchSmall(checksum.browserDownloadURL, limit: 4096)
        guard let checksumText = String(data: checksumData, encoding: .utf8),
              let declared = Self.parseChecksum(text: checksumText, for: update.archive.name),
              declared == update.sha256 else {
            throw UpdateDownloadError.digestMismatch
        }
        if let checksumDigest = Self.normalizedDigest(checksum.digest) {
            let actual = SHA256.hash(data: checksumData).map { String(format: "%02x", $0) }.joined()
            guard actual == checksumDigest else { throw UpdateDownloadError.digestMismatch }
        }
        let measured = try await Task.detached(priority: .userInitiated) {
            try Self.sha256(of: archiveURL)
        }.value
        guard measured == update.sha256 else { throw UpdateDownloadError.digestMismatch }
    }

    nonisolated static func parseChecksum(text: String, for fileName: String) -> String? {
        let pattern = #"^([0-9a-fA-F]{64})[ \t]+\*?([^ \t\r\n]+)$"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        var found: String?
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { continue }
            let range = NSRange(trimmed.startIndex..., in: trimmed)
            guard let match = regex.firstMatch(in: trimmed, range: range),
                  let digestRange = Range(match.range(at: 1), in: trimmed),
                  let nameRange = Range(match.range(at: 2), in: trimmed) else { return nil }
            guard String(trimmed[nameRange]) == fileName else { continue }
            let digest = String(trimmed[digestRange]).lowercased()
            guard found == nil || found == digest else { return nil }
            found = digest
        }
        return found
    }

    nonisolated static func normalizedDigest(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard trimmed.hasPrefix("sha256:") else { return nil }
        let hex = String(trimmed.dropFirst("sha256:".count))
        guard hex.count == 64, hex.allSatisfy(\.isHexDigit) else { return nil }
        return hex
    }

    /// 丢弃已暂存的更新包并删除其临时副本，避免最多 256MB 的文件残留。
    private func discardStagedPackage() {
        if let old = stagedPackage?.archiveURL {
            try? FileManager.default.removeItem(at: old)
        }
        stagedPackage = nil
    }

    private static func stageCopy(of url: URL) throws -> URL {
        let destination = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("smartpdf-update-\(UUID().uuidString).zip")
        try FileManager.default.copyItem(at: url, to: destination)
        return destination
    }

    nonisolated static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func verifyEd25519(archiveURL: URL, signature: Data, signersURL: URL) -> Bool {
        let signatureURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("smartpdf-update-\(UUID().uuidString).sig")
        do {
            try signature.write(to: signatureURL)
        } catch {
            return false
        }
        defer { try? FileManager.default.removeItem(at: signatureURL) }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ssh-keygen")
        process.arguments = [
            "-Y", "verify",
            "-I", "smartpdf",
            "-n", "smartpdf-update",
            "-f", signersURL.path,
            "-s", signatureURL.path
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        guard let input = try? FileHandle(forReadingFrom: archiveURL) else { return false }
        process.standardInput = input
        do {
            try process.run()
        } catch {
            try? input.close()
            return false
        }
        process.waitUntilExit()
        try? input.close()
        return process.terminationStatus == 0
    }

    nonisolated static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        return (error as? URLError)?.code == .cancelled
    }

    // MARK: - 资产匹配

    /// 从仓库 Releases 列表中选出版本最高的 Swift 正式版（swift-v*，排除 draft/prerelease 与带 - 后缀的预发布）。
    /// 与 Rust 列车（v*）完全隔离：即使 Rust 发布版本号更高也不会被选中。
    nonisolated static func selectSwiftRelease(from releases: [UpdateRelease]) -> UpdateRelease? {
        let candidates = releases.filter { release in
            !release.draft && !release.prerelease && isValidStableSwiftTag(release.tagName)
        }
        return candidates.dropFirst().reduce(candidates.first) { best, candidate in
            guard let best else { return candidate }
            return VersionCompare.isNewer(candidate.tagName, than: best.tagName) ? candidate : best
        }
    }

    /// Swift 版发布资产必须带 `-Swift-` 标识：Rust 版使用同名旧资产，且两者共用同一套发布者签名。
    nonisolated static let repositorySlug = "small32/SmartPDF-Pro"
    nonisolated static let swiftArchiveName = "SmartPDF-Pro-Swift-macOS-arm64.zip"
    nonisolated static let swiftChecksumName = swiftArchiveName + ".sha256"
    nonisolated static let swiftSignatureName = swiftArchiveName + ".sig"

    nonisolated static func isOfficialAssetURL(_ url: URL, tag: String, name: String) -> Bool {
        guard url.scheme?.lowercased() == "https",
              url.host?.lowercased() == "github.com",
              url.port == nil,
              url.user == nil, url.password == nil,
              url.query == nil, url.fragment == nil else { return false }
        return url.path == "/\(repositorySlug)/releases/download/\(tag)/\(name)"
    }

    nonisolated static func isValidStableSwiftTag(_ tag: String) -> Bool {
        guard tag.hasPrefix("swift-v"), !VersionCompare.isPrereleaseTag(tag) else { return false }
        let numbers = tag.dropFirst("swift-v".count).split(separator: ".")
        guard numbers.count == 3,
              numbers.allSatisfy({ !$0.isEmpty && $0.allSatisfy({ $0.isASCII && $0.isNumber }) }) else { return false }
        return true
    }

    /// 精确配对官方 small32/SmartPDF-Pro 同 tag 的 arm64 ZIP；
    /// 有 `.sig` 时签名分支优先且不依赖 `.sha256`，异常 .sig 直接拒绝不降级；
    /// 无 `.sig` 时必须精确配对 `.zip.sha256` 并需用户明确确认。
    nonisolated static func findInstallable(in release: UpdateRelease) -> InstallableUpdate? {
        let tag = release.tagName
        guard isValidStableSwiftTag(tag), !release.draft, !release.prerelease else { return nil }
        guard let archive = release.assets.first(where: { $0.name == swiftArchiveName }),
              (1...256_000_000).contains(archive.size),
              isOfficialAssetURL(archive.browserDownloadURL, tag: tag, name: swiftArchiveName),
              let apiDigest = normalizedDigest(archive.digest) else { return nil }
        if let signature = release.assets.first(where: { $0.name == swiftSignatureName }) {
            guard (1...16_384).contains(signature.size),
                  isOfficialAssetURL(signature.browserDownloadURL, tag: tag, name: swiftSignatureName),
                  signature.digest == nil || normalizedDigest(signature.digest) != nil else { return nil }
            return InstallableUpdate(archive: archive, signature: signature, checksum: nil, sha256: apiDigest)
        }
        guard let checksum = release.assets.first(where: { $0.name == swiftChecksumName }),
              (1...4096).contains(checksum.size),
              isOfficialAssetURL(checksum.browserDownloadURL, tag: tag, name: swiftChecksumName),
              let checksumDigest = normalizedDigest(checksum.digest) else { return nil }
        let normalizedChecksum = UpdateAsset(
            name: checksum.name,
            browserDownloadURL: checksum.browserDownloadURL,
            size: checksum.size,
            digest: "sha256:" + checksumDigest
        )
        return InstallableUpdate(
            archive: archive,
            signature: nil,
            checksum: normalizedChecksum,
            sha256: apiDigest
        )
    }

    nonisolated static let machineArchitecture = "arm64"
}

enum VersionCompare {
    static func isNewer(_ candidate: String, than current: String) -> Bool {
        guard let candidateVersion = normalizedVersion(candidate),
              let currentVersion = normalizedVersion(current),
              !isPrereleaseTag(candidateVersion) else { return false }
        let stableCandidate = candidateVersion.split(separator: "-").first.map(String.init) ?? candidateVersion
        let stableCurrent = currentVersion.split(separator: "-").first.map(String.init) ?? currentVersion
        return numbers(stableCurrent).lexicographicallyPrecedes(numbers(stableCandidate))
    }

    /// 归一化版本标识：去掉 swift-v / v 等前缀，只保留数字主体。
    static func normalizedVersion(_ text: String) -> String? {
        let stable = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let firstDigit = stable.firstIndex(where: { $0.isASCII && $0.isNumber }) else { return nil }
        let body = String(stable[firstDigit...])
        guard !body.isEmpty, body.allSatisfy({ ($0.isASCII && $0.isNumber) || $0 == "." || $0 == "-" }) else { return nil }
        return body
    }

    /// 带 -后缀（如 0.7.0-rc1）视为预发布，不作为正式版提供。
    static func isPrereleaseTag(_ tag: String) -> Bool {
        normalizedVersion(tag)?.contains("-") ?? true
    }

    static func isIgnored(_ tag: String, by ignored: String?) -> Bool {
        guard let ignored = ignored?.trimmingCharacters(in: .whitespacesAndNewlines),
              !ignored.isEmpty,
              let normalizedIgnored = normalizedVersion(ignored) else { return false }
        return normalizedVersion(tag) == normalizedIgnored
    }

    private static func numbers(_ text: String) -> [Int] {
        let stable = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let main = stable.split(separator: "-").first.map(String.init) ?? stable
        return main.filter { $0.isNumber || $0 == "." }
            .split(separator: ".")
            .map { Int($0) ?? 0 }
    }
}

private extension Character {
    var isHexDigit: Bool { ("0"..."9").contains(self) || ("a"..."f").contains(self) || ("A"..."F").contains(self) }
}

/// 下载进度、上限取消与重定向策略；所有回调均由显式 `URLSessionDownloadTask` 真实驱动。
final class ArchiveDownloadDelegate: NSObject, URLSessionDownloadDelegate, URLSessionTaskDelegate {
    var limit: Int64 = Int64.max
    var onProgress: ((Int64, Int64?) -> Void)?
    var onLimitExceeded: (() -> Void)?
    /// 生产策略只放行 GitHub 所属 HTTPS 域；测试可替换为放行本地重定向目标以验证回调确实被调用。
    var redirectPolicy: (URL?) -> Bool = ArchiveDownloadDelegate.allowedUpdateRedirect

    private let lock = NSLock()
    private var _exceededLimit = false
    private var task: URLSessionDownloadTask?
    private var continuation: CheckedContinuation<URL, Error>?
    private var completed = false
    private var movedFile: URL?
    private var transferError: Error?
    private var cancelRequested = false
    private var _httpStatusCode: Int?
    private var _lastWritten: Int64 = 0
    private var _lastExpected: Int64?

    var progressSnapshot: (written: Int64, expected: Int64?) {
        lock.lock(); defer { lock.unlock() }
        return (_lastWritten, _lastExpected)
    }

    var exceededLimit: Bool {
        lock.lock(); defer { lock.unlock() }
        return _exceededLimit
    }

    var httpStatusCode: Int? {
        lock.lock(); defer { lock.unlock() }
        return _httpStatusCode
    }

    func markLimitExceeded() {
        lock.lock(); _exceededLimit = true; lock.unlock()
    }

    /// 开始真实下载并等待下载任务自身完成。外层 Task 取消会取消 URLSessionDownloadTask。
    func download(_ url: URL, session: URLSession) async throws -> URL {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                lock.lock()
                if cancelRequested || completed {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                    return
                }
                self.continuation = continuation
                lock.unlock()
                let downloadTask = session.downloadTask(with: url)
                lock.lock()
                task = downloadTask
                let shouldCancel = cancelRequested
                lock.unlock()
                if shouldCancel { downloadTask.cancel() } else { downloadTask.resume() }
            }
        } onCancel: { [weak self] in
            self?.cancel()
        }
    }

    func cancel() {
        lock.lock()
        cancelRequested = true
        let running = task
        lock.unlock()
        running?.cancel()
    }

    private func finish(_ result: Result<URL, Error>) {
        lock.lock()
        guard !completed else { lock.unlock(); return }
        completed = true
        let waiter = continuation
        let moved = movedFile
        continuation = nil
        task = nil
        movedFile = nil
        lock.unlock()
        if case .failure = result, let moved {
            try? FileManager.default.removeItem(at: moved)
        }
        waiter?.resume(with: result)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        let expected = totalBytesExpectedToWrite > 0 ? totalBytesExpectedToWrite : nil
        lock.lock()
        _lastWritten = totalBytesWritten
        _lastExpected = expected
        let over = totalBytesWritten > limit
        if over { _exceededLimit = true }
        lock.unlock()
        onProgress?(totalBytesWritten, expected)
        if over {
            onLimitExceeded?()
            downloadTask.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        if let response = downloadTask.response as? HTTPURLResponse {
            lock.lock(); _httpStatusCode = response.statusCode; lock.unlock()
        }
        // location 只在回调期间有效：立即复制到本代理拥有的唯一临时文件，完成后再交给暂存层。
        do {
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("SmartPDFUpdateDownloads", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let destination = directory.appendingPathComponent("download-\(UUID().uuidString).zip")
            try FileManager.default.copyItem(at: location, to: destination)
            lock.lock(); movedFile = destination; lock.unlock()
        } catch {
            lock.lock(); transferError = error; lock.unlock()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let exceeded = _exceededLimit
        let moved = movedFile
        let copyError = transferError
        let status = _httpStatusCode
        lock.unlock()
        if exceeded {
            finish(.failure(UpdateDownloadError.sizeMismatch))
            return
        }
        if let error {
            // 已主动取消（超限或用户取消）时，URLSession 可能先报“网络连接丢失”等错误而不是 .cancelled。
            lock.lock(); let wasCancelled = cancelRequested; lock.unlock()
            if (error as? URLError)?.code == .cancelled || wasCancelled {
                finish(.failure(CancellationError()))
            } else {
                finish(.failure(error))
            }
            return
        }
        if let copyError {
            finish(.failure(copyError))
            return
        }
        guard let status, (200..<300).contains(status), let moved else {
            finish(.failure(UpdateDownloadError.badResponse))
            return
        }
        finish(.success(moved))
    }

    // URLSessionTaskDelegate 的 selector 末段是 completionHandler:；由 URLSession 真实调用。
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(redirectPolicy(request.url) ? request : nil)
    }

    /// 初始下载地址只允许 https://github.com。
    static func isAllowedStartURL(_ url: URL) -> Bool {
        url.scheme?.lowercased() == "https" && url.host?.lowercased() == "github.com"
    }

    /// GitHub 发布资产会重定向到 githubusercontent.com 的签名 CDN 地址；只允许 HTTPS 且属于
    /// github.com / *.github.com / *.githubusercontent.com，其他域名（包括其他 github.io 等）一律拒绝。
    static func allowedUpdateRedirect(_ url: URL?) -> Bool {
        guard let url, url.scheme?.lowercased() == "https", let host = url.host?.lowercased() else { return false }
        return host == "github.com" || host.hasSuffix(".github.com") || host.hasSuffix(".githubusercontent.com")
    }
}

/// 安装事务期间的模态进度窗口（对应 Rust 版 installation_frame 的模态遮罩）。
@MainActor
final class InstallProgressDialog {
    private let window: NSWindow

    init() {
        let content = NSRect(x: 0, y: 0, width: 400, height: 110)
        window = NSWindow(
            contentRect: content,
            styleMask: [.titled],
            backing: .buffered,
            defer: true
        )
        window.title = "正在更新"
        window.isReleasedWhenClosed = false
        window.center()
        window.level = .floating
        let spinner = NSProgressIndicator(frame: NSRect(x: (content.width - 32) / 2, y: 62, width: 32, height: 32))
        spinner.style = .spinning
        spinner.isIndeterminate = true
        window.contentView?.addSubview(spinner)
        let label = NSTextField(labelWithString: "正在校验、安装并等待新版启动，请勿操作…")
        label.frame = NSRect(x: 20, y: 16, width: content.width - 40, height: 36)
        label.alignment = .center
        label.maximumNumberOfLines = 2
        window.contentView?.addSubview(label)
        spinner.startAnimation(nil)
    }

    func show() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    func close() {
        window.orderOut(nil)
    }
}