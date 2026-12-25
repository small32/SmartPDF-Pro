import Foundation
import Testing
@testable import SmartPDFPro

// MARK: - 测试辅助

private func installerTempDir() throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("smartpdf-installer-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func zipEntry(_ name: String, size: Int64 = 16, mode: UInt32 = 0o100644, method: UInt16 = 8) -> ZipCentralEntry {
    ZipCentralEntry(name: name, uncompressedSize: size, compressedSize: size,
                    method: method, unixMode: mode, localHeaderOffset: 0)
}

private func requiredFileEntries() -> [ZipCentralEntry] {
    UpdateInstaller.requiredFiles.map { zipEntry("SmartPDF Pro.app/" + $0) }
}

/// 手工编码一个只含 stored 条目的合法 zip（中央目录 + EOCD），供 ZipInspector 解析。
private func makeZipBytes(entries: [(name: String, data: Data, mode: UInt32)], comment: Data = Data()) -> Data {
    func u16(_ value: Int) -> Data {
        Data([UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)])
    }
    func u32(_ value: Int) -> Data {
        Data([UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF),
              UInt8((value >> 16) & 0xFF), UInt8((value >> 24) & 0xFF)])
    }
    var local = Data()
    var offsets: [Int] = []
    for entry in entries {
        offsets.append(local.count)
        let nameData = Data(entry.name.utf8)
        local += [0x50, 0x4B, 0x03, 0x04]
        local += u16(20) + u16(0) + u16(0) + u16(0) + u16(0)
        local += u32(0) + u32(entry.data.count) + u32(entry.data.count)
        local += u16(nameData.count) + u16(0)
        local += nameData + entry.data
    }
    let centralOffset = local.count
    var central = Data()
    for (index, entry) in entries.enumerated() {
        let nameData = Data(entry.name.utf8)
        central += [0x50, 0x4B, 0x01, 0x02]
        central += u16(0x031E) + u16(20) + u16(0) + u16(0) + u16(0) + u16(0)
        central += u32(0) + u32(entry.data.count) + u32(entry.data.count)
        central += u16(nameData.count) + u16(0) + u16(0) + u16(0) + u16(0)
        central += u32(Int(entry.mode) << 16)
        central += u32(offsets[index])
        central += nameData
    }
    var result = local + central
    result += [0x50, 0x4B, 0x05, 0x06]
    result += u16(0) + u16(0) + u16(entries.count) + u16(entries.count)
    result += u32(central.count) + u32(centralOffset) + u16(comment.count)
    result += comment
    return result
}

/// 构造一个结构合法的假 .app（可执行文件与 Info.plist）。
private func fakeAppBundle(at root: URL, bundleID: String = "local.smartpdf.pro.reader",
                           plistExecutable: String = "SmartPDFPro", version: String = "0.7.0") throws -> URL {
    let app = root.appendingPathComponent("SmartPDF Pro.app")
    let macos = app.appendingPathComponent("Contents/MacOS")
    try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
    try Data("fake-executable".utf8).write(to: macos.appendingPathComponent("SmartPDFPro"))
    let plist: [String: Any] = [
        "CFBundleIdentifier": bundleID,
        "CFBundleExecutable": plistExecutable,
        "CFBundleShortVersionString": version,
    ]
    try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        .write(to: app.appendingPathComponent("Contents/Info.plist"))
    return app
}

// MARK: - 中央目录解析

@Suite("Zip 中央目录解析")
struct ZipInspectorTests {
    @Test func parsesCentralDirectoryEntries() throws {
        let bytes = makeZipBytes(entries: [
            (name: "SmartPDF Pro.app/", data: Data(), mode: 0o40755),
            (name: "SmartPDF Pro.app/Contents/MacOS/SmartPDFPro", data: Data("bin".utf8), mode: 0o100755),
            (name: "link", data: Data(), mode: 0o120777),
        ])
        let entries = try ZipInspector.centralDirectory(data: bytes)
        #expect(entries.count == 3)
        #expect(entries[0].isDirectory)
        #expect(!entries[1].isDirectory)
        #expect(entries[1].uncompressedSize == 3)
        #expect(entries[1].compressedSize == 3)
        #expect(entries[1].unixMode == 0o100755)
        #expect(entries[2].isSymlink)
        #expect(!entries[1].isSymlink)
    }

    @Test func findsEndOfDirectoryPastComment() throws {
        let bytes = makeZipBytes(
            entries: [(name: "a.txt", data: Data("x".utf8), mode: 0o100644)],
            comment: Data(repeating: 0x61, count: 200))
        let entries = try ZipInspector.centralDirectory(data: bytes)
        #expect(entries.count == 1)
        #expect(entries[0].name == "a.txt")
    }

    @Test func rejectsGarbageData() {
        #expect(throws: UpdateInstallError.self) {
            _ = try ZipInspector.centralDirectory(data: Data(repeating: 0xFF, count: 512))
        }
        #expect(throws: UpdateInstallError.self) {
            _ = try ZipInspector.centralDirectory(data: Data("not a zip at all".utf8))
        }
    }

    @Test func ignoresFalseEndOfDirectorySignatureInsideComment() throws {
        let fakeEOCD: [UInt8] = [0x50, 0x4B, 0x05, 0x06]
            + Array(repeating: 0, count: 16) + [100, 0]
        let bytes = makeZipBytes(
            entries: [(name: "a.txt", data: Data("x".utf8), mode: 0o100644)],
            comment: Data(fakeEOCD)
        )
        let entries = try ZipInspector.centralDirectory(data: bytes)
        #expect(entries.count == 1)
        #expect(entries[0].name == "a.txt")
    }
}

// MARK: - 条目预检

@Suite("安装包条目预检")
struct ZipValidationTests {
    @Test func acceptsDittoStyleDirectoryEntries() throws {
        var entries = requiredFileEntries()
        entries.append(zipEntry("SmartPDF Pro.app/", mode: 0o40755))
        entries.append(zipEntry("SmartPDF Pro.app/Contents/", mode: 0o40755))
        entries.append(zipEntry("SmartPDF Pro.app/Contents/MacOS/", mode: 0o40755))
        entries.append(zipEntry("__MACOSX/._SmartPDF Pro.app"))
        entries.append(zipEntry("__MACOSX/", size: 0, mode: 0o40755))
        try UpdateInstaller.validateEntries(entries)
    }

    @Test func rejectsPathTraversal() {
        for name in ["SmartPDF Pro.app/../evil.sh", "SmartPDF Pro.app/Contents/../../evil.sh",
                     "SmartPDF Pro.app/./evil.sh"] {
            #expect(throws: UpdateInstallError.self, "应拒绝路径：\(name)") {
                try UpdateInstaller.validateEntries(requiredFileEntries() + [zipEntry(name)])
            }
        }
    }

    @Test func rejectsFilesOutsideContents() {
        #expect(throws: UpdateInstallError.self) {
            try UpdateInstaller.validateEntries(requiredFileEntries() + [zipEntry("SmartPDF Pro.app/evil.txt")])
        }
    }

    @Test func rejectsForeignTopLevelAssets() {
        for name in ["SmartPDF-Pro-macOS-arm64.zip", "README.txt", "other/SmartPDF Pro.app/Contents/Info.plist"] {
            #expect(throws: UpdateInstallError.self, "应拒绝顶层文件：\(name)") {
                try UpdateInstaller.validateEntries(requiredFileEntries() + [zipEntry(name)])
            }
        }
    }

    @Test func rejectsDangerousCharactersInNames() {
        for name in ["SmartPDF Pro.app/Contents/a:b.txt", "SmartPDF Pro.app/Contents/a\\b.txt"] {
            #expect(throws: UpdateInstallError.self) {
                try UpdateInstaller.validateEntries(requiredFileEntries() + [zipEntry(name)])
            }
        }
    }

    @Test func rejectsUnsupportedCompressionMethod() {
        #expect(throws: UpdateInstallError.self) {
            try UpdateInstaller.validateEntries(requiredFileEntries() + [zipEntry("SmartPDF Pro.app/Contents/x", method: 99)])
        }
    }

    @Test func rejectsMissingRequiredFiles() {
        for missing in UpdateInstaller.requiredFiles {
            let entries = requiredFileEntries().filter { $0.name != "SmartPDF Pro.app/" + missing }
            #expect(throws: UpdateInstallError.self, "缺少 \(missing) 应失败") {
                try UpdateInstaller.validateEntries(entries)
            }
        }
    }

    @Test func rejectsOversizedUncompressedTotal() {
        let huge = zipEntry("SmartPDF Pro.app/Contents/Resources/big.dat",
                            size: UpdateInstaller.maxUncompressedBytes + 1)
        #expect(throws: UpdateInstallError.self) {
            try UpdateInstaller.validateEntries(requiredFileEntries() + [huge])
        }
    }

    @Test func directoryEntriesDoNotCountTowardsSizeBudget() throws {
        let bigDirectory = zipEntry("SmartPDF Pro.app/Contents/Big/", size: 400_000_000, mode: 0o40755)
        try UpdateInstaller.validateEntries(requiredFileEntries() + [bigDirectory])
    }

    @Test func metadataEntriesCannotBypassValidation() {
        for name in ["__MACOSX/../evil.txt", "__MACOSX/./evil.txt", "__MACOSX/Contents/a:b"] {
            #expect(throws: UpdateInstallError.self, "元数据路径无效：\(name)") {
                try UpdateInstaller.validateEntries(requiredFileEntries() + [zipEntry(name)])
            }
        }
        #expect(throws: UpdateInstallError.self) {
            try UpdateInstaller.validateEntries(
                requiredFileEntries() + [zipEntry("__MACOSX/._fat", method: 99)]
            )
        }
        #expect(throws: UpdateInstallError.self) {
            try UpdateInstaller.validateEntries(
                requiredFileEntries() + [zipEntry("__MACOSX/._bomb", size: UpdateInstaller.maxUncompressedBytes)]
            )
        }
        #expect(throws: UpdateInstallError.self) {
            try UpdateInstaller.validateEntries(
                requiredFileEntries() + [zipEntry("SmartPDF Pro.app", mode: 0o100644)]
            )
        }
    }
}

// MARK: - 符号链接边界

@Suite("符号链接越界检查")
struct SymlinkBoundsTests {
    @Test func relativeTargetsInsideAreAllowed() {
        #expect(UpdateInstaller.linkStaysInside(relative: "Contents/link", destination: "Resources/icon.icns"))
        #expect(UpdateInstaller.linkStaysInside(relative: "Contents/link", destination: "./sibling"))
        #expect(UpdateInstaller.linkStaysInside(relative: "Contents/Resources/link", destination: "../MacOS/SmartPDFPro"))
    }

    @Test func escapingTargetsAreRejected() {
        #expect(!UpdateInstaller.linkStaysInside(relative: "Contents/link", destination: "../Contents"))
        #expect(!UpdateInstaller.linkStaysInside(relative: "Contents/Resources/link", destination: "../../Contents"))
        #expect(!UpdateInstaller.linkStaysInside(relative: "link", destination: "../anything"))
        #expect(!UpdateInstaller.linkStaysInside(relative: "Contents/link", destination: "/etc/passwd"))
        #expect(!UpdateInstaller.linkStaysInside(relative: "Contents/link", destination: ""))
        #expect(!UpdateInstaller.linkStaysInside(relative: "Contents/link", destination: "a//b"))
    }
}

// MARK: - 安装目标定位

@Suite("安装目标定位")
struct AppTargetTests {
    @Test func locatesWellFormedBundle() throws {
        let root = try installerTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try fakeAppBundle(at: root)
        let executable = app.appendingPathComponent("Contents/MacOS/SmartPDFPro")
        let target = try UpdateInstaller.appTarget(executableURL: executable)
        #expect(target.path == app.standardizedFileURL.path)
    }

    @Test func rejectsNonAppLocation() throws {
        let root = try installerTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try fakeAppBundle(at: root)
        let renamedRoot = root.appendingPathComponent("Other.app")
        try FileManager.default.copyItem(at: app, to: renamedRoot)
        let executable = renamedRoot.appendingPathComponent("Contents/MacOS/SmartPDFPro")
        #expect(throws: UpdateInstallError.self) {
            _ = try UpdateInstaller.appTarget(executableURL: executable)
        }
    }

    @Test func rejectsWrongBundleIdentity() throws {
        let root = try installerTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try fakeAppBundle(at: root, bundleID: "com.other.app")
        let executable = app.appendingPathComponent("Contents/MacOS/SmartPDFPro")
        #expect(throws: UpdateInstallError.self) {
            _ = try UpdateInstaller.appTarget(executableURL: executable)
        }
    }

    @Test func rejectsAppTranslocationPaths() throws {
        let root = try installerTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let translocated = root.appendingPathComponent("AppTranslocation/ABC123/d/mnt")
        let app = try fakeAppBundle(at: translocated)
        let executable = app.appendingPathComponent("Contents/MacOS/SmartPDFPro")
        #expect(throws: UpdateInstallError.self) {
            _ = try UpdateInstaller.appTarget(executableURL: executable)
        }
    }

    @Test func rejectsMissingBundleIdentityPlist() throws {
        let root = try installerTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try fakeAppBundle(at: root)
        try FileManager.default.removeItem(at: app.appendingPathComponent("Contents/Info.plist"))
        let executable = app.appendingPathComponent("Contents/MacOS/SmartPDFPro")
        #expect(throws: UpdateInstallError.self) {
            _ = try UpdateInstaller.appTarget(executableURL: executable)
        }
    }
}

// MARK: - 身份 / 架构校验

@Suite("身份与架构校验")
struct IdentityAndArchitectureTests {
    private func machHeader(cpuType: UInt32) -> Data {
        var bytes: [UInt8] = [0xCF, 0xFA, 0xED, 0xFE]
        for shift in 0..<4 {
            bytes.append(UInt8((cpuType >> (8 * UInt32(shift))) & 0xFF))
        }
        return Data(bytes)
    }

    @Test func identityMatchesExpectedVersion() throws {
        let root = try installerTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try fakeAppBundle(at: root, version: "0.7.0")
        try UpdateInstaller.verifyIdentity(appURL: app, expectedVersion: "0.7.0")
        #expect(throws: UpdateInstallError.self) {
            try UpdateInstaller.verifyIdentity(appURL: app, expectedVersion: "0.6.0")
        }
    }

    @Test func architectureHeaderMustMatchMachine() throws {
        let root = try installerTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = try fakeAppBundle(at: root)
        let executable = app.appendingPathComponent("Contents/MacOS/SmartPDFPro")
        try machHeader(cpuType: 0x0100_000C).write(to: executable)
        try UpdateInstaller.verifyArchitecture(appURL: app, expectedArchitecture: "arm64")
        #expect(throws: UpdateInstallError.self) {
            try UpdateInstaller.verifyArchitecture(appURL: app, expectedArchitecture: "x86_64")
        }
        // 真实 x86_64 Mach-O 头：cf fa ed fe 07 00 00 01 → cputype 0x01000007（CPU_TYPE_X86_64）。
        try machHeader(cpuType: 0x0100_0007).write(to: executable)
        #expect(throws: UpdateInstallError.self) {
            try UpdateInstaller.verifyArchitecture(appURL: app, expectedArchitecture: "x86_64")
        }
        #expect(throws: UpdateInstallError.self) {
            try UpdateInstaller.verifyArchitecture(appURL: app, expectedArchitecture: "arm64")
        }
        // 32 位 x86 的 CPU_TYPE_X86(7) 不是合法的 x86_64 更新包。
        try machHeader(cpuType: 0x0000_0007).write(to: executable)
        #expect(throws: UpdateInstallError.self) {
            try UpdateInstaller.verifyArchitecture(appURL: app, expectedArchitecture: "x86_64")
        }
    }

    @Test func missingExecutableHeaderIsRejected() throws {
        let root = try installerTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("SmartPDF Pro.app")
        #expect(throws: UpdateInstallError.self) {
            try UpdateInstaller.verifyArchitecture(appURL: app, expectedArchitecture: "arm64")
        }
    }
}

// MARK: - 原子交换 / 事务 / 回滚

@Suite("原子交换与事务")
struct TransactionTests {
    @Test func renamexSwapExchangesTwoFiles() throws {
        let root = try installerTempDir()
        defer { try? FileManager.default.removeItem(at: root) }
        let first = root.appendingPathComponent("first")
        let second = root.appendingPathComponent("second")
        try Data("new".utf8).write(to: first)
        try Data("old".utf8).write(to: second)
        try UpdateInstaller.swapApplications(first, second)
        #expect(try Data(contentsOf: first) == Data("old".utf8))
        #expect(try Data(contentsOf: second) == Data("new".utf8))
    }

    @Test func transactionSwapsOnceOnSuccess() throws {
        var swaps = 0
        try UpdateInstaller.transaction(
            stagedApp: URL(fileURLWithPath: "/tmp/staged"),
            target: URL(fileURLWithPath: "/tmp/target"),
            swap: { _, _ in swaps += 1 },
            launch: {}
        )
        #expect(swaps == 1)
    }

    @Test func transactionRollsBackWhenLaunchFails() throws {
        var swaps = 0
        do {
            try UpdateInstaller.transaction(
                stagedApp: URL(fileURLWithPath: "/tmp/staged"),
                target: URL(fileURLWithPath: "/tmp/target"),
                swap: { _, _ in swaps += 1 },
                launch: { throw UpdateInstallError.rolledBack("启动失败") }
            )
            Issue.record("启动失败时应抛出错误")
        } catch let error as UpdateInstallError {
            guard case .rolledBack(let reason) = error else {
                Issue.record("错误类型不符：\(error)")
                return
            }
            #expect(reason == "启动失败")
        }
        #expect(swaps == 2)
    }

    @Test func transactionReportsBackupPathWhenRollbackFails() throws {
        let staged = URL(fileURLWithPath: "/tmp/staged")
        var swaps = 0
        do {
            try UpdateInstaller.transaction(
                stagedApp: staged,
                target: URL(fileURLWithPath: "/tmp/target"),
                swap: { _, _ in
                    swaps += 1
                    if swaps > 1 { throw POSIXError(.EACCES) }
                },
                launch: { throw UpdateInstallError.rolledBack("启动失败") }
            )
            Issue.record("应抛出错误")
        } catch let error as UpdateInstallError {
            guard case .rollbackFailed(_, let backupPath) = error else {
                Issue.record("错误类型不符：\(error)")
                return
            }
            #expect(backupPath == staged.path)
        }
    }
}

// MARK: - 暂存目录清理

@Suite("暂存目录与中断清理")
struct StagingCleanupTests {
    @Test func cleansOnlyMarkerBearingStagingDirectories() throws {
        let parent = try installerTempDir()
        defer { try? FileManager.default.removeItem(at: parent) }
        let staging = try UpdateInstaller.createStagingDirectory(in: parent)
        try UpdateInstaller.writeStagingMarker(in: staging)
        let noMarker = parent.appendingPathComponent(UpdateInstaller.stagingPrefix + "nomarker")
        try FileManager.default.createDirectory(at: noMarker, withIntermediateDirectories: true)
        let unrelated = parent.appendingPathComponent("backup-app")
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: true)

        UpdateInstaller.cleanInterruptedStaging(in: parent)

        #expect(!FileManager.default.fileExists(atPath: staging.path))
        #expect(FileManager.default.fileExists(atPath: noMarker.path))
        #expect(FileManager.default.fileExists(atPath: unrelated.path))
    }

    @Test func neverDeletesStagingWithTransactionLogEvenIfMarkerRemains() throws {
        let parent = try installerTempDir()
        defer { try? FileManager.default.removeItem(at: parent) }
        let staging = try UpdateInstaller.createStagingDirectory(in: parent)
        try UpdateInstaller.writeStagingMarker(in: staging)
        let target = parent.appendingPathComponent("SmartPDF Pro.app")
        try UpdateInstaller.writeTransactionLog(in: staging, target: target, version: "0.6.7", state: "swapped")
        UpdateInstaller.cleanInterruptedStaging(in: parent)
        #expect(FileManager.default.fileExists(atPath: staging.path),
                "事务日志存在说明暂存目录保存着旧版备份，即使解压标记未删除也必须保留")
    }
}

// MARK: - 启动确认

@Suite("新版启动确认")
struct LaunchConfirmationTests {
    private func scriptApp(version: String, script: String) throws -> (URL, String) {
        let root = try installerTempDir()
        let app = root.appendingPathComponent("SmartPDF Pro.app")
        let macos = app.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)
        let executable = macos.appendingPathComponent("SmartPDFPro")
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        return (app, root.path)
    }

    @MainActor @Test func parentCleanupWaitsForFirstFrameSoInstallerCanRollBack() {
        let confirmation = LaunchConfirmation()
        var cleanupCalls = 0
        var outputs: [String] = []
        confirmation.output = { outputs.append($0) }
        confirmation.parentCleanupAction = { cleanupCalls += 1 }
        confirmation.arm(version: "0.6.7")
        confirmation.scheduleParentCleanupOnce()
        #expect(cleanupCalls == 0, "首帧未到时不得结束旧安装器，否则其来不及回滚")
        confirmation.firstFramePresented()
        #expect(outputs == ["SmartPDF-ready-0.6.7\n"])
        confirmation.scheduleParentCleanupOnce()
        #expect(cleanupCalls == 1, "首帧确认后只清理一次滞留父进程")
    }

    @Test func acceptsReadyLineFromNewVersion() throws {
        let (app, rootPath) = try scriptApp(
            version: "1.2.3",
            script: "#!/bin/sh\nprintf 'SmartPDF-ready-1.2.3\\n'\nsleep 1\n")
        defer { try? FileManager.default.removeItem(atPath: rootPath) }
        try UpdateInstaller.launchAndConfirm(appURL: app, version: "1.2.3", timeout: 10)
    }

    @Test func timesOutSilentVersionAndRollsBack() throws {
        let (app, rootPath) = try scriptApp(version: "1.2.3", script: "#!/bin/sh\nsleep 5\n")
        defer {
            try? FileManager.default.removeItem(atPath: rootPath)
        }
        do {
            try UpdateInstaller.launchAndConfirm(appURL: app, version: "1.2.3", timeout: 1)
            Issue.record("静默进程应超时失败")
        } catch let error as UpdateInstallError {
            guard case .rolledBack = error else {
                Issue.record("错误类型不符：\(error)")
                return
            }
        }
    }

    @Test func rejectsWrongConfirmationVersion() throws {
        let (app, rootPath) = try scriptApp(
            version: "1.2.3",
            script: "#!/bin/sh\nprintf 'SmartPDF-ready-9.9.9\\n'\nsleep 1\n")
        defer { try? FileManager.default.removeItem(atPath: rootPath) }
        #expect(throws: UpdateInstallError.self) {
            try UpdateInstaller.launchAndConfirm(appURL: app, version: "1.2.3", timeout: 5)
        }
    }

    @Test func readConfirmationMatchesExpectedBytes() throws {
        let pipe = Pipe()
        let expected = Data("SmartPDF-ready-1.0\n".utf8)
        DispatchQueue.global().async {
            try? pipe.fileHandleForWriting.write(contentsOf: expected)
        }
        #expect(UpdateInstaller.readConfirmation(from: pipe.fileHandleForReading, expected: expected, timeout: 5))
    }

    @Test func acceptsReadyLineWithSurroundingStdout() throws {
        let (app, rootPath) = try scriptApp(
            version: "1.2.3",
            script: "#!/bin/sh\nprintf 'launch notice\\nSmartPDF-ready-1.2.3\\nextra line\\n'\nsleep 1\n"
        )
        defer { try? FileManager.default.removeItem(atPath: rootPath) }
        try UpdateInstaller.launchAndConfirm(appURL: app, version: "1.2.3", timeout: 5)
    }

    @Test func confirmedVersionCanKeepWritingStdout() throws {
        let root = try installerTempDir()
        let (app, scriptRoot) = try scriptApp(
            version: "1.2.3",
            script: """
            #!/bin/sh
            printf 'SmartPDF-ready-1.2.3\\n'
            sleep 0.2
            printf 'post-handshake log line\\n' || exit 1
            printf 'alive' > '\(root.appendingPathComponent("still-alive").path)'
            sleep 1
            """
        )
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(atPath: scriptRoot)
        }
        let marker = root.appendingPathComponent("still-alive")
        try UpdateInstaller.launchAndConfirm(appURL: app, version: "1.2.3", timeout: 5)
        let deadline = Date().addingTimeInterval(3)
        while !FileManager.default.fileExists(atPath: marker.path) && Date() < deadline {
            usleep(20_000)
        }
        #expect(FileManager.default.fileExists(atPath: marker.path),
                "确认后新版继续写 stdout 时不应因 SIGPIPE 退出")
    }

    @Test func rejectsConflictingReadyLineWithoutWaitingForTimeout() throws {
        let pipe = Pipe()
        let expected = Data("SmartPDF-ready-1.0\n".utf8)
        try pipe.fileHandleForWriting.write(contentsOf: Data("SmartPDF-ready-9.9\n".utf8))
        let start = Date()
        #expect(!UpdateInstaller.readConfirmation(from: pipe.fileHandleForReading, expected: expected, timeout: 10))
        #expect(Date().timeIntervalSince(start) < 2)
    }

    @Test func rejectsInjectedConfirmationVersion() throws {
        let (app, rootPath) = try scriptApp(version: "1.2.3", script: "#!/bin/sh\nexit 0\n")
        defer { try? FileManager.default.removeItem(atPath: rootPath) }
        #expect(throws: UpdateInstallError.self) {
            try UpdateInstaller.launchAndConfirm(appURL: app, version: "1.2.3\nSmartPDF-ready-9.9.9", timeout: 1)
        }
    }
}
@Suite("安装事务中断恢复")
struct UpdateTransactionRecoveryTests {
    private func tempParent() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("UpdateRecovery-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    @Test func firstFrameConfirmedVersionCleansStagingButKeepsForeignOrMismatched() throws {
        let parent = try tempParent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let target = try fakeAppBundle(at: parent, version: "0.6.2")
        let staging = try UpdateInstaller.createStagingDirectory(in: parent)
        _ = try fakeAppBundle(at: staging, version: "0.6.1")
        try UpdateInstaller.writeTransactionLog(in: staging, target: target, version: "0.6.2", state: "swapped")

        // 版本不匹配（当前是旧版/备份版本）：保留备份与日志，不擅自删除或替换。
        let mismatch = UpdateInstaller.recoverInterruptedInstallations(
            parent: parent, currentAppURL: target, currentVersion: "0.6.1"
        )
        #expect(mismatch == [.keptForManualRecovery])
        #expect(FileManager.default.fileExists(atPath: staging.path))
        #expect(FileManager.default.fileExists(atPath: UpdateInstaller.transactionLogURL(in: staging).path))

        // 当前运行版本与日志一致（首帧确认成功）：清理暂存事务目录。
        let confirmed = UpdateInstaller.recoverInterruptedInstallations(
            parent: parent, currentAppURL: target, currentVersion: "0.6.2"
        )
        #expect(confirmed == [.completed])
        #expect(!FileManager.default.fileExists(atPath: staging.path))
        #expect(FileManager.default.fileExists(atPath: target.path))

        // 非本用户/非 0700 暂存目录不会被读取或清理。
        let loose = parent.appendingPathComponent("\(UpdateInstaller.stagingPrefix)loose")
        try FileManager.default.createDirectory(at: loose, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o755])
        try? Data("{}".utf8).write(to: UpdateInstaller.transactionLogURL(in: loose))
        #expect(!UpdateInstaller.isSafeStagingDirectory(loose))
        #expect(UpdateInstaller.readTransactionLog(in: loose) == nil)
        #expect(UpdateInstaller.recoverInterruptedInstallations(parent: parent, currentAppURL: target, currentVersion: "0.6.2").isEmpty)
        #expect(FileManager.default.fileExists(atPath: loose.path))
    }

    @Test func liveInstallerKeepsBackupUntilExitThenRecoveryCleans() throws {
        let parent = try tempParent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let target = try fakeAppBundle(at: parent, version: "0.6.2")
        let staging = try UpdateInstaller.createStagingDirectory(in: parent)
        _ = try fakeAppBundle(at: staging, version: "0.6.1")
        let installer = Process()
        installer.executableURL = URL(fileURLWithPath: "/bin/sleep")
        installer.arguments = ["30"]
        try installer.run()
        defer { if installer.isRunning { installer.terminate(); installer.waitUntilExit() } }
        try UpdateInstaller.writeTransactionLog(
            in: staging, target: target, version: "0.6.2", state: "swapped",
            processID: installer.processIdentifier
        )
        // 新版首帧确认时安装器还在等待：不能删掉它回滚所需的旧版备份。
        let whileLive = UpdateInstaller.recoverInterruptedInstallations(
            parent: parent, currentAppURL: target, currentVersion: "0.6.2"
        )
        #expect(whileLive.isEmpty)
        #expect(FileManager.default.fileExists(atPath: staging.path))
        installer.terminate()
        installer.waitUntilExit()
        let afterExit = UpdateInstaller.recoverInterruptedInstallations(
            parent: parent, currentAppURL: target, currentVersion: "0.6.2"
        )
        #expect(afterExit == [.completed])
        #expect(!FileManager.default.fileExists(atPath: staging.path))
        #expect(FileManager.default.fileExists(atPath: target.path))
    }

    @Test func transactionLogValidationRejectsMalformedOrPathTraversalRecords() throws {
        let parent = try tempParent()
        defer { try? FileManager.default.removeItem(at: parent) }
        let staging = try UpdateInstaller.createStagingDirectory(in: parent)
        let log = UpdateInstaller.transactionLogURL(in: staging)
        let bad = [
            "{\"version\":\"0.6.2\",\"targetPath\":\"/Applications/SmartPDF Pro.app\",\"stagedAppRelativePath\":\"../../evil.app\",\"state\":\"swapped\"}",
            "{\"version\":\"not-a-version\",\"targetPath\":\"/Applications/SmartPDF Pro.app\",\"stagedAppRelativePath\":\"SmartPDF Pro.app\",\"state\":\"swapped\"}",
            "{\"version\":\"0.6.2\",\"targetPath\":\"/Applications/SmartPDF Pro.app\",\"stagedAppRelativePath\":\"SmartPDF Pro.app\",\"state\":\"unknown\"}"
        ]
        for text in bad {
            try text.data(using: .utf8)!.write(to: log)
            #expect(UpdateInstaller.readTransactionLog(in: staging) == nil)
        }
        try UpdateInstaller.writeTransactionLog(in: staging, target: parent.appendingPathComponent("SmartPDF Pro.app"), version: "0.6.2", state: "pending")
        #expect(UpdateInstaller.readTransactionLog(in: staging)?.state == "pending")
    }

    @Test @MainActor func launchConfirmationInvokesRecoveryOnce() {
        let confirmation = LaunchConfirmation()
        var lines: [String] = []
        var recoveryCalls = 0
        confirmation.output = { lines.append($0) }
        confirmation.onFirstFrame = { recoveryCalls += 1 }
        confirmation.arm(version: "0.6.2")
        confirmation.firstFramePresented()
        confirmation.firstFramePresented()
        #expect(lines == ["SmartPDF-ready-0.6.2\n"])
        #expect(recoveryCalls == 1)
    }
}

@Suite("完整安装流程端到端（临时目标）", .serialized)
@MainActor
struct FullInstallFlowTests {
    private static func tempDirectory(_ label: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(label)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func run(_ executable: String, _ arguments: [String], currentDirectory: URL? = nil) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        if let currentDirectory { process.currentDirectoryURL = currentDirectory }
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw NSError(domain: "FullInstallFlowTests", code: Int(process.terminationStatus))
        }
    }

    /// 生成真实已 ad-hoc 签名的 Universal 应用包（使用 /usr/bin/true 作为可执行文件），
    /// 使解压、签名、架构与 renamex 交换均走生产校验逻辑。
    private static func signedApp(at root: URL, version: String) throws -> URL {
        let app = try fakeAppBundle(at: root, version: version)
        let executable = app.appendingPathComponent("Contents/MacOS/SmartPDFPro")
        try Data(contentsOf: URL(fileURLWithPath: "/usr/bin/true")).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        let resources = app.appendingPathComponent("Contents/Resources")
        try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
        // 1×1 PNG：安装器把 AppIcon.icns 列为更新必需文件，夹具必须提供。
        let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=")!
        try png.write(to: resources.appendingPathComponent("AppIcon.icns"))
        try run("/usr/bin/codesign", ["--force", "--sign", "-", "--deep", app.path])
        return app
    }

    private static func zip(_ app: URL, to archive: URL) throws {
        try run("/usr/bin/zip", ["-q", "-r", archive.path, app.lastPathComponent],
                currentDirectory: app.deletingLastPathComponent())
    }

    private static func installedVersion(at app: URL) -> String? {
        guard let plist = try? PropertyListSerialization.propertyList(
            from: Data(contentsOf: app.appendingPathComponent("Contents/Info.plist")),
            options: [], format: nil
        ) as? [String: Any] else { return nil }
        return plist["CFBundleShortVersionString"] as? String
    }

    private static func setHooks(target: URL) {
        UpdateInstaller.appTargetResolver = {
            try UpdateInstaller.appTarget(executableURL: target.appendingPathComponent("Contents/MacOS/SmartPDFPro"))
        }
    }

    private static func resetHooks() {
        UpdateInstaller.appTargetResolver = nil
        UpdateInstaller.launchConfirmationOverride = nil
    }

    private static let hostArch = "arm64"

    @Test func fullInstallSwapsUnzipsVerifiesAndCleansTransaction() throws {
        let parent = try Self.tempDirectory("FullInstallOK")
        let build = try Self.tempDirectory("FullInstallBuild")
        defer { try? FileManager.default.removeItem(at: parent); try? FileManager.default.removeItem(at: build) }
        let target = try Self.signedApp(at: parent, version: "0.6.1")
        let newApp = try Self.signedApp(at: build, version: "0.6.2")
        let archive = build.appendingPathComponent("SmartPDF-Pro-Swift-macOS-\(Self.hostArch).zip")
        try Self.zip(newApp, to: archive)
        Self.setHooks(target: target)
        defer { Self.resetHooks() }
        var sawSwappedLog = false
        UpdateInstaller.launchConfirmationOverride = { launched, version in
            #expect(launched.standardizedFileURL.path == target.standardizedFileURL.path)
            #expect(version == "0.6.2")
            #expect(Self.installedVersion(at: launched) == "0.6.2")
            let parent = launched.deletingLastPathComponent()
            let staging = try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent.hasPrefix(UpdateInstaller.stagingPrefix) }
            if let staging, let record = UpdateInstaller.readTransactionLog(in: staging) {
                sawSwappedLog = record.state == "swapped"
            }
        }

        let inspectDir = build.appendingPathComponent("inspect")
        try Self.run("/usr/bin/unzip", ["-q", "-X", archive.path, "-d", inspectDir.path])
        let extractedApp = inspectDir.appendingPathComponent(newApp.lastPathComponent)
        try UpdateInstaller.verifyArchitecture(appURL: extractedApp, expectedArchitecture: Self.hostArch)
        try UpdateInstaller.install(stagedArchive: archive, expectedVersion: "0.6.2", expectedArchitecture: Self.hostArch)
        #expect(sawSwappedLog)
        #expect(Self.installedVersion(at: target) == "0.6.2")
        let leftovers = (try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? []
        #expect(!leftovers.contains { $0.lastPathComponent.hasPrefix(UpdateInstaller.stagingPrefix) })
    }

    @Test func fullInstallRollsBackOnMissingFirstFrameConfirmation() throws {
        let parent = try Self.tempDirectory("FullInstallRollback")
        let build = try Self.tempDirectory("FullInstallRollbackBuild")
        defer { try? FileManager.default.removeItem(at: parent); try? FileManager.default.removeItem(at: build) }
        let target = try Self.signedApp(at: parent, version: "0.6.1")
        let newApp = try Self.signedApp(at: build, version: "0.6.2")
        let archive = build.appendingPathComponent("SmartPDF-Pro-Swift-macOS-\(Self.hostArch).zip")
        try Self.zip(newApp, to: archive)
        Self.setHooks(target: target)
        defer { Self.resetHooks() }
        UpdateInstaller.launchConfirmationOverride = { _, _ in
            throw UpdateInstallError.rolledBack("模拟新版未完成首帧确认")
        }
        #expect(throws: UpdateInstallError.self) {
            try UpdateInstaller.install(stagedArchive: archive, expectedVersion: "0.6.2", expectedArchitecture: Self.hostArch)
        }
        #expect(Self.installedVersion(at: target) == "0.6.1")
        let leftovers = (try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? []
        #expect(!leftovers.contains { $0.lastPathComponent.hasPrefix(UpdateInstaller.stagingPrefix) })
    }
}
