import Darwin
import Foundation

enum UpdateInstallError: LocalizedError {
    case cannotLocateTarget(String)
    case invalidArchive(String)
    case identityMismatch(String)
    case codesignVerificationFailed
    case architectureMismatch
    case installFailed(String)
    case rolledBack(String)
    case rollbackFailed(String, backupPath: String)

    var errorDescription: String? {
        switch self {
        case .cannotLocateTarget(let reason): return reason
        case .invalidArchive(let reason): return "安装包校验失败：\(reason)"
        case .identityMismatch(let reason): return "应用身份校验失败：\(reason)"
        case .codesignVerificationFailed: return "安装包发布者签名校验失败，未替换原应用。"
        case .architectureMismatch: return "更新包的处理器架构与本机不匹配。"
        case .installFailed(let reason): return "安装失败，原应用保持不变：\(reason)"
        case .rolledBack(let reason): return "\(reason)。已恢复原应用。"
        case .rollbackFailed(let reason, let backupPath):
            return "\(reason)。回滚失败：原应用保存在 \(backupPath)，可手动恢复。"
        }
    }
}

struct ZipCentralEntry {
    let name: String
    let uncompressedSize: Int64
    let compressedSize: Int64
    let method: UInt16
    let unixMode: UInt32?
    let localHeaderOffset: UInt64

    var trimmedName: String {
        var name = self.name
        while name.hasSuffix("/") { name.removeLast() }
        return name
    }

    var isSymlink: Bool {
        if let unixMode { return unixMode & 0xF000 == 0xA000 }
        return false
    }

    var isDirectory: Bool {
        if let unixMode, unixMode & 0xF000 == 0x4000 { return true }
        return name.hasSuffix("/")
    }
}

/// 只解析中央目录做安全预检；实际解压交给 /usr/bin/unzip，解压后再做文件系统级复核。
enum ZipInspector {
    private static let endOfCentralDirectorySignature: [UInt8] = [0x50, 0x4b, 0x05, 0x06]
    private static let centralDirectorySignature: [UInt8] = [0x50, 0x4b, 0x01, 0x02]

    static func centralDirectory(data: Data) throws -> [ZipCentralEntry] {
        guard let eocd = findEndOfCentralDirectory(in: data) else {
            throw UpdateInstallError.invalidArchive("安装包格式无效")
        }
        let base = data.startIndex
        func u16(_ offset: Int) -> UInt16 {
            UInt16(data[base + offset]) | UInt16(data[base + offset + 1]) << 8
        }
        func u32(_ offset: Int) -> UInt32 {
            UInt32(data[base + offset]) | UInt32(data[base + offset + 1]) << 8
                | UInt32(data[base + offset + 2]) << 16 | UInt32(data[base + offset + 3]) << 24
        }
        // EOCD 记录字段相对其自身起点：12 起为中央目录大小(4)，16 起为偏移(4)，10 为条目总数(2)。
        let totalEntries = Int(u16(eocd + 10))
        let centralSize = Int(u32(eocd + 12))
        let centralOffset = Int(u32(eocd + 16))
        guard totalEntries > 0, totalEntries <= 0xFFFF,
              centralOffset >= 0, centralSize >= 0,
              centralOffset + centralSize <= data.count else {
            throw UpdateInstallError.invalidArchive("安装包格式无效或过大")
        }

        var entries: [ZipCentralEntry] = []
        entries.reserveCapacity(totalEntries)
        var offset = centralOffset
        for _ in 0..<totalEntries {
            guard offset + 46 <= data.count else {
                throw UpdateInstallError.invalidArchive("安装包中央目录无效")
            }
            guard (0..<4).allSatisfy({ data[base + offset + $0] == centralDirectorySignature[$0] }) else {
                throw UpdateInstallError.invalidArchive("安装包中央目录无效")
            }
            let method = u16(offset + 10)
            let compressedSize = Int64(u32(offset + 20))
            let uncompressedSize = Int64(u32(offset + 24))
            let nameLength = Int(u16(offset + 28))
            let extraLength = Int(u16(offset + 30))
            let commentLength = Int(u16(offset + 32))
            let externalAttributes = u32(offset + 38)
            let localHeaderOffset = UInt64(u32(offset + 42))
            let nameStart = base + offset + 46
            let nameEnd = nameStart + nameLength
            guard nameEnd <= data.count,
                  let name = String(data: Data(data[nameStart..<nameEnd]), encoding: .utf8) else {
                throw UpdateInstallError.invalidArchive("安装包文件名无效")
            }
            entries.append(ZipCentralEntry(
                name: name,
                uncompressedSize: uncompressedSize,
                compressedSize: compressedSize,
                method: method,
                unixMode: externalAttributes >> 16,
                localHeaderOffset: localHeaderOffset
            ))
            offset += 46 + nameLength + extraLength + commentLength
            guard offset <= centralOffset + centralSize else {
                throw UpdateInstallError.invalidArchive("安装包中央目录无效")
            }
        }
        return entries
    }

    private static func findEndOfCentralDirectory(in data: Data) -> Int? {
        let signature = endOfCentralDirectorySignature
        let base = data.startIndex
        guard data.count >= 22 else { return nil }
        // 注释最长 65535 字节，从尾部有限扫描；签名也可能出现在注释正文中，须核对注释长度。
        let lowestStart = max(base, base + data.count - 22 - 65_535)
        var index = base + data.count - 22
        while index >= lowestStart {
            if (0..<4).allSatisfy({ data[index + $0] == signature[$0] }) {
                let offset = index - base
                let commentLength = Int(data[base + offset + 20]) | Int(data[base + offset + 21]) << 8
                if commentLength == data.count - offset - 22 { return offset }
            }
            index -= 1
        }
        return nil
    }
}

/// Swift 版更新安装：安全解压 → 身份/架构/签名校验 → 原子交换 → 启动确认 → 失败回滚。
enum UpdateInstaller {
    static let appBundleName = "SmartPDF Pro.app"
    static let executableName = "SmartPDFPro"
    static let bundleIdentifier = "local.smartpdf.pro.reader"
    static let maxEntries = 20_000
    static let maxUncompressedBytes: Int64 = 512 * 1024 * 1024
    static let maxSymlinkTargetLength = 4096
    static let launchConfirmationTimeout: TimeInterval = 45
    static let requiredFiles = [
        "Contents/MacOS/SmartPDFPro",
        "Contents/Info.plist",
        "Contents/Resources/AppIcon.icns",
        "Contents/_CodeSignature/CodeResources",
    ]
    static let stagingPrefix = ".smartpdf-update-"
    static let stagingMarkerName = ".smartpdf-extracting"
    static let stagingMarkerContents = "smartpdf-stage-v1"
    static let transactionLogName = ".smartpdf-transaction.json"

    /// 仅用于测试：替换安装目标解析与新版启动确认；生产始终为 nil，走真实 /Applications 与首帧握手。
    static var appTargetResolver: (() throws -> URL)?
    static var launchConfirmationOverride: ((URL, String) throws -> Void)?

    // MARK: - 安装目标

    /// 当前运行的 .app 路径。开发运行（swift run）或 App Translocation 下不可原地更新。
    static func appTarget(
        executableURL: URL = Bundle.main.executableURL
            ?? URL(fileURLWithPath: CommandLine.arguments[0])
    ) throws -> URL {
        let macosDirectory = executableURL.deletingLastPathComponent()
        let contentsDirectory = macosDirectory.deletingLastPathComponent()
        let appURL = contentsDirectory.deletingLastPathComponent()
        guard appURL.pathExtension == "app",
              appURL.lastPathComponent == appBundleName,
              contentsDirectory.lastPathComponent == "Contents",
              macosDirectory.lastPathComponent == "MacOS",
              macosDirectory.appendingPathComponent(executableName).path
                == executableURL.standardizedFileURL.path
        else {
            throw UpdateInstallError.cannotLocateTarget(
                "无法定位应用包，或应用正从临时位置运行。请将 SmartPDF Pro.app 移到“应用程序”目录，或从发布页手动更新。"
            )
        }
        if appURL.pathComponents.contains("AppTranslocation") {
            throw UpdateInstallError.cannotLocateTarget(
                "请将 SmartPDF Pro.app 移到可写的应用程序目录，或从发布页手动更新。"
            )
        }
        let identityURL = appURL.appendingPathComponent("Contents/Info.plist")
        guard let plist = readPlist(at: identityURL),
              plist["CFBundleIdentifier"] as? String == bundleIdentifier,
              plist["CFBundleExecutable"] as? String == executableName else {
            throw UpdateInstallError.cannotLocateTarget("当前应用身份无效，无法原地更新。")
        }
        return appURL.standardizedFileURL
    }

    // MARK: - 中央目录预检

    static func validateEntries(_ entries: [ZipCentralEntry]) throws {
        guard entries.count <= maxEntries else {
            throw UpdateInstallError.invalidArchive("安装包文件过多")
        }
        var totalUncompressed: Int64 = 0
        for entry in entries {
            let name = entry.trimmedName
            let rawName = entry.name
            guard !name.isEmpty, !rawName.hasPrefix("/") else {
                throw UpdateInstallError.invalidArchive("安装包路径无效：\(rawName)")
            }
            guard entry.method == 0 || entry.method == 8 else {
                throw UpdateInstallError.invalidArchive("安装包包含不支持的压缩方式：\(name)")
            }
            guard !name.contains("\\") && !name.contains("\0") && !name.contains(":") else {
                throw UpdateInstallError.invalidArchive("安装包路径无效：\(name)")
            }
            let components = name.split(separator: "/", omittingEmptySubsequences: true)
            guard !components.isEmpty,
                  !components.contains(where: { $0 == "." || $0 == ".." }) else {
                throw UpdateInstallError.invalidArchive("安装包路径无效：\(name)")
            }
            // ditto 生成的 __MACOSX 元数据同样由 unzip 解压，必须受相同路径与体积约束。
            let isMetadata = rawName.hasPrefix("__MACOSX/") || name == "__MACOSX"
            if isMetadata {
                guard components.first == Substring("__MACOSX") else {
                    throw UpdateInstallError.invalidArchive("安装包包含应用目录外的文件：\(name)")
                }
            } else {
                guard components.first == Substring(appBundleName) else {
                    throw UpdateInstallError.invalidArchive("安装包包含应用目录外的文件：\(name)")
                }
                guard components.count == 1 || components[1] == "Contents" else {
                    throw UpdateInstallError.invalidArchive("应用目录结构无效：\(name)")
                }
                if components.count == 1 {
                    guard entry.isDirectory else {
                        throw UpdateInstallError.invalidArchive("应用目录结构无效：\(name)")
                    }
                }
            }
            // 目录条目（ditto/zip 均可能写入）只按名称做结构校验，不计入解压体积。
            if !entry.isDirectory {
                totalUncompressed += entry.uncompressedSize
                guard totalUncompressed <= maxUncompressedBytes else {
                    throw UpdateInstallError.invalidArchive("安装包过大")
                }
            }
        }
        for file in requiredFiles where !entries.contains(where: { $0.trimmedName == appBundleName + "/" + file }) {
            throw UpdateInstallError.invalidArchive("缺少应用必需文件：\(file)")
        }
    }

    /// 符号链接目标不得逃出链接自身所在目录的祖先链（与 Rust 版 valid_link 同语义）。
    static func linkStaysInside(relative: String, destination: String) -> Bool {
        guard !destination.isEmpty, !destination.hasPrefix("/") else { return false }
        var depth = max(relative.split(separator: "/", omittingEmptySubsequences: true).count - 1, 0)
        for component in destination.split(separator: "/", omittingEmptySubsequences: false) {
            switch component {
            case "":
                return false
            case ".":
                continue
            case "..":
                guard depth > 1 else { return false }
                depth -= 1
            default:
                depth += 1
            }
        }
        return true
    }

    // MARK: - 解压与校验

    static func runUnzip(archiveURL: URL, destination: URL) throws {
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-q", "-X", archiveURL.path, "-d", destination.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw UpdateInstallError.invalidArchive("无法启动解压工具：\(error.localizedDescription)")
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw UpdateInstallError.invalidArchive("解压安装包失败")
        }
    }

    static func verifyIdentity(appURL: URL, expectedVersion: String) throws {
        guard let plist = readPlist(at: appURL.appendingPathComponent("Contents/Info.plist")) else {
            throw UpdateInstallError.identityMismatch("无法读取应用信息")
        }
        for (key, expected) in [
            ("CFBundleIdentifier", bundleIdentifier),
            ("CFBundleExecutable", executableName),
            ("CFBundleShortVersionString", expectedVersion),
        ] {
            guard plist[key] as? String == expected else {
                throw UpdateInstallError.identityMismatch("应用信息不匹配：\(key)")
            }
        }
    }

    static func verifyCodesign(appURL: URL) throws {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/codesign")
        process.arguments = ["--verify", "--strict", "--deep", appURL.path]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            throw UpdateInstallError.codesignVerificationFailed
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw UpdateInstallError.codesignVerificationFailed
        }
    }

    static func verifyArchitecture(appURL: URL, expectedArchitecture: String) throws {
        let executable = appURL.appendingPathComponent("Contents/MacOS/\(executableName)")
        guard let data = try? Data(contentsOf: executable), data.count >= 8 else {
            throw UpdateInstallError.invalidArchive("无法读取可执行文件头")
        }
        guard expectedArchitecture == "arm64" else { throw UpdateInstallError.architectureMismatch }
        let expectedCPU: UInt32 = 0x0100_000C
        let first = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self).bigEndian }
        if first == 0xCAFE_BABE || first == 0xCAFE_BABF {
            let is64 = first == 0xCAFE_BABF
            let entrySize = is64 ? 32 : 20
            let count = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt32.self).bigEndian }
            guard count > 0, count <= 32,
                  Int(count) * entrySize + 8 <= data.count else { throw UpdateInstallError.architectureMismatch }
            for index in 0..<Int(count) {
                let offset = 8 + index * entrySize
                let cpu = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self).bigEndian }
                if cpu == expectedCPU { return }
            }
            throw UpdateInstallError.architectureMismatch
        }
        let magicBytes: [UInt8] = [0xCF, 0xFA, 0xED, 0xFE]
        guard (0..<4).allSatisfy({ data[$0] == magicBytes[$0] }) else {
            throw UpdateInstallError.architectureMismatch
        }
        let cpuType = UInt32(data[4]) | UInt32(data[5]) << 8
            | UInt32(data[6]) << 16 | UInt32(data[7]) << 24
        guard cpuType == expectedCPU else {
            throw UpdateInstallError.architectureMismatch
        }
    }

    /// 解压后复核：符号链接不得越界、必需文件齐全、身份/签名/架构匹配。
    static func verifyExtractedApp(appURL: URL, expectedVersion: String, expectedArchitecture: String) throws {
        guard FileManager.default.fileExists(atPath: appURL.path) else {
            throw UpdateInstallError.invalidArchive("安装包解压后缺少应用目录")
        }
        if let enumerator = FileManager.default.enumerator(
            at: appURL,
            includingPropertiesForKeys: [.isSymbolicLinkKey],
            options: []
        ) {
            for case let item as URL in enumerator {
                let values: URLResourceValues
                do { values = try item.resourceValues(forKeys: [.isSymbolicLinkKey]) }
                catch { throw UpdateInstallError.invalidArchive("无法读取安装包文件属性：\(error.localizedDescription)") }
                guard values.isSymbolicLink == true else { continue }
                guard let target = try? FileManager.default.destinationOfSymbolicLink(atPath: item.path),
                      target.count <= maxSymlinkTargetLength else {
                    throw UpdateInstallError.invalidArchive("安装包包含无效链接")
                }
                let resolved = target.hasPrefix("/")
                    ? URL(fileURLWithPath: target)
                    : item.deletingLastPathComponent().appendingPathComponent(target)
                guard resolved.standardizedFileURL.path.hasPrefix(appURL.standardizedFileURL.path + "/") else {
                    throw UpdateInstallError.invalidArchive("应用链接目标越界：\(item.lastPathComponent)")
                }
            }
        }
        for file in requiredFiles
        where !FileManager.default.fileExists(atPath: appURL.appendingPathComponent(file).path) {
            throw UpdateInstallError.identityMismatch("缺少应用必需文件：\(file)")
        }
        try verifyIdentity(appURL: appURL, expectedVersion: expectedVersion)
        try verifyCodesign(appURL: appURL)
        try verifyArchitecture(appURL: appURL, expectedArchitecture: expectedArchitecture)
    }

    // MARK: - 原子交换、启动确认与回滚

    /// renamex_np RENAME_SWAP（<sys/stdio.h> 中值为 2）：同卷两路径原子互换。
    private static let renameSwapFlag: UInt32 = 0x2

    static func swapApplications(_ first: URL, _ second: URL) throws {
        let firstPath = first.standardizedFileURL.path as NSString
        let secondPath = second.standardizedFileURL.path as NSString
        let result = renamex_np(firstPath.fileSystemRepresentation, secondPath.fileSystemRepresentation, renameSwapFlag)
        guard result == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    static func launchAndConfirm(appURL: URL, version: String, timeout: TimeInterval = launchConfirmationTimeout) throws {
        guard LaunchConfirmation.isValidVersion(version) else {
            throw UpdateInstallError.identityMismatch("更新版本号无效")
        }
        let executable = appURL.appendingPathComponent("Contents/MacOS/\(executableName)")
        guard FileManager.default.fileExists(atPath: executable.path) else {
            throw UpdateInstallError.rolledBack("新版启动失败：缺少可执行文件")
        }
        let pipe = Pipe()
        let process = Process()
        process.executableURL = executable
        var environment = ProcessInfo.processInfo.environment
        environment["SMARTPDF_UPDATE_CONFIRM"] = version
        // 新版首帧确认后若旧父实例仍未退出（旧版缺少退出兜底），由新进程在宽限期后结束它。
        environment[Self.updateParentPIDKey] = String(getpid())
        process.environment = environment
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            pipe.fileHandleForReading.closeFile()
            pipe.fileHandleForWriting.closeFile()
            throw UpdateInstallError.rolledBack("新版无法启动：\(error.localizedDescription)")
        }
        // 子进程已继承写端；关闭父进程写端，使后续排空线程能在子进程退出时收到 EOF。
        pipe.fileHandleForWriting.closeFile()
        let readHandle = pipe.fileHandleForReading
        let expected = Data("SmartPDF-ready-\(version)\n".utf8)
        let confirmed = readConfirmation(from: readHandle, expected: expected, timeout: timeout)
        guard confirmed else {
            readHandle.closeFile()
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
            process.waitUntilExit()
            throw UpdateInstallError.rolledBack("新版未能在 \(Int(timeout)) 秒内完成启动")
        }
        // 确认后继续排空 stdout：直接关闭读端会让新版后续写日志时收到 SIGPIPE，不排空则会阻塞。
        DispatchQueue.global(qos: .utility).async {
            var buffer = [UInt8](repeating: 0, count: 4096)
            while read(readHandle.fileDescriptor, &buffer, buffer.count) > 0 {}
            readHandle.closeFile()
        }
        guard process.isRunning else {
            process.waitUntilExit()
            throw UpdateInstallError.rolledBack("新版启动后立即退出")
        }
    }

    /// 在超时窗口内等待子进程 stdout 出现期望的确认行，允许此前有其他正常日志输出。
    /// 直接对管道文件描述符 poll + read，避免 readabilityHandler 依赖运行循环/队列调度。
    static func readConfirmation(from handle: FileHandle, expected: Data, timeout: TimeInterval) -> Bool {
        let fd = handle.fileDescriptor
        let deadline = Date().addingTimeInterval(max(timeout, 0))
        var buffer = [UInt8](repeating: 0, count: 4096)
        var received = Data()
        let maxBytes = max(expected.count * 4, 16_384)
        let readyPrefix = Data("SmartPDF-ready-".utf8)
        let expectedLine = expected.dropLast(expected.last == 0x0A ? 1 : 0)
        func outcome(in data: Data) -> Bool? {
            var start = data.startIndex
            while let newline = data[start...].firstIndex(of: 0x0A) {
                let line = data[start..<newline]
                if line == expectedLine { return true }
                if line.starts(with: readyPrefix) { return false }
                start = data.index(after: newline)
            }
            return nil
        }
        while received.count < maxBytes {
            let remaining = deadline.timeIntervalSinceNow
            if remaining <= 0 { return false }
            var descriptor = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&descriptor, 1, Int32(min(max(remaining * 1000, 1), 1000)))
            if ready < 0 {
                if errno == EINTR { continue }
                return false
            }
            if ready == 0 { continue }
            let count = read(fd, &buffer, buffer.count)
            if count > 0 {
                received.append(buffer, count: count)
                if let outcome = outcome(in: received) { return outcome }
                continue
            }
            if count == 0 { break }
            if errno == EINTR { continue }
            return false
        }
        return false
    }

    /// 交换 → 启动确认；启动失败换回旧版；换回也失败时保留备份并报告路径。
    static func transaction(
        stagedApp: URL,
        target: URL,
        swap: (URL, URL) throws -> Void,
        launch: () throws -> Void
    ) throws {
        do {
            try swap(stagedApp, target)
        } catch {
            if case UpdateInstallError.rollbackFailed = error { throw error }
            throw UpdateInstallError.installFailed(error.localizedDescription)
        }
        do {
            try launch()
        } catch {
            let reason: String
            if case UpdateInstallError.rolledBack(let underlying) = error {
                reason = underlying
            } else {
                reason = error.localizedDescription
            }
            do {
                try swap(stagedApp, target)
            } catch {
                throw UpdateInstallError.rollbackFailed(reason, backupPath: stagedApp.path)
            }
            throw UpdateInstallError.rolledBack(reason)
        }
    }

    // MARK: - 可恢复事务日志与中断清理

    struct UpdateTransactionRecord: Codable, Equatable {
        let version: String
        let targetPath: String
        let stagedAppRelativePath: String
        let state: String // "pending" = 交换前；"swapped" = 交换后待首帧确认
        let createdAt: Date
        let pid: Int32
    }

    enum RecoveryOutcome: Equatable {
        case completed
        case keptForManualRecovery
    }

    static func transactionLogURL(in staging: URL) -> URL {
        staging.appendingPathComponent(transactionLogName)
    }

    /// 仅当暂存目录属于当前用户、权限 0700 且为安装器命名时，才允许清理或读取事务日志。
    static func isSafeStagingDirectory(_ staging: URL) -> Bool {
        guard staging.lastPathComponent.hasPrefix(stagingPrefix) else { return false }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: staging.path),
              (attributes[.type] as? FileAttributeType) == .typeDirectory,
              (attributes[.ownerAccountID] as? NSNumber)?.intValue == Int(geteuid()),
              let mode = attributes[.posixPermissions] as? NSNumber, mode.intValue & 0o077 == 0 else { return false }
        return true
    }

    static func writeTransactionLog(
        in staging: URL, target: URL, version: String, state: String = "pending",
        processID: Int32 = getpid()
    ) throws {
        let record = UpdateTransactionRecord(
            version: version,
            targetPath: target.standardizedFileURL.path,
            stagedAppRelativePath: appBundleName,
            state: state,
            createdAt: Date(),
            pid: processID
        )
        let data = try JSONEncoder().encode(record)
        try data.write(to: transactionLogURL(in: staging), options: .atomic)
    }

    static func readTransactionLog(in staging: URL) -> UpdateTransactionRecord? {
        guard isSafeStagingDirectory(staging),
              let data = try? Data(contentsOf: transactionLogURL(in: staging)),
              let record = try? JSONDecoder().decode(UpdateTransactionRecord.self, from: data),
              record.version.range(of: "^[0-9]+(\\.[0-9]+)*$", options: .regularExpression) != nil,
              !record.targetPath.isEmpty,
              !record.stagedAppRelativePath.contains(".."),
              record.state == "pending" || record.state == "swapped" else { return nil }
        return record
    }

    /// 新版首帧就绪后调用：若当前运行版本与日志中的目标版本一致，说明交换后启动成功，
    /// 清理已完成事务的暂存目录；否则保留备份与日志，供用户按安装失败提示手动恢复。
    /// 绝不自动删除或替换未知/非本用户/路径不匹配的目录。
    @discardableResult
    static func recoverInterruptedInstallations(
        parent: URL,
        currentAppURL: URL,
        currentVersion: String
    ) -> [RecoveryOutcome] {
        guard currentAppURL.standardizedFileURL.path == parent.appendingPathComponent(appBundleName).standardizedFileURL.path else {
            return []
        }
        guard let items = try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil) else {
            return []
        }
        var outcomes: [RecoveryOutcome] = []
        for staging in items where staging.lastPathComponent.hasPrefix(stagingPrefix) {
            guard let record = readTransactionLog(in: staging),
                  record.targetPath == currentAppURL.standardizedFileURL.path else { continue }
            if record.version == currentVersion {
                // 原安装器仍存活时，备份还要供其检查新版是否在确认后立即退出或执行回滚；
                // 由安装器成功后自行清理。安装器异常消失时，这里或下次启动再回收。
                if record.pid != getpid(), Self.isProcessAlive(record.pid) { continue }
                do {
                    try FileManager.default.removeItem(at: staging)
                    AppLogger.record("安装事务 \(record.version) 已由首帧确认，清理暂存目录 \(staging.lastPathComponent)")
                    outcomes.append(.completed)
                } catch {
                    AppLogger.record("已确认的安装事务暂存目录清理失败，将在下次启动重试：\(error.localizedDescription)")
                    outcomes.append(.keptForManualRecovery)
                }
            } else {
                AppLogger.record("发现未确认的安装事务 \(record.version)（当前 \(currentVersion)），保留备份 \(staging.path)")
                outcomes.append(.keptForManualRecovery)
            }
        }
        return outcomes
    }

    @MainActor
    static func recoverInterruptedInstallations(
        currentAppURL: URL = Bundle.main.bundleURL,
        currentVersion: String? = nil
    ) -> [RecoveryOutcome] {
        let version: String
        if let currentVersion {
            version = currentVersion
        } else if let info = readPlist(at: currentAppURL.appendingPathComponent("Contents/Info.plist")),
                  let short = info["CFBundleShortVersionString"] as? String {
            version = short
        } else {
            return []
        }
        return recoverInterruptedInstallations(
            parent: currentAppURL.deletingLastPathComponent(),
            currentAppURL: currentAppURL,
            currentVersion: version
        )
    }

    static func isProcessAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }

    static let updateParentPIDKey = "SMARTPDF_UPDATE_PARENT_PID"
    static let parentExitGracePeriod: TimeInterval = 5

    static func processExecutablePath(_ pid: Int32) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: 4 * 1024)
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        return length > 0 ? String(cString: buffer) : nil
    }

    /// 首帧确认后的收尾兜底：旧实例代码可能存在退出缺陷而继续占用内存与窗口。
    /// 宽限期后仅当同 PID 仍指向同一应用可执行文件时才发送 SIGTERM，避免误伤已复用的 PID。
    static func scheduleLingeringParentCleanup(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        expectedExecutablePath: String? = Bundle.main.executableURL?.resolvingSymlinksInPath().standardizedFileURL.path,
        schedule: @escaping (@escaping () -> Void) -> Void = { work in
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + parentExitGracePeriod, execute: work)
        },
        isAlive: @escaping (Int32) -> Bool = isProcessAlive,
        processPath: @escaping (Int32) -> String? = processExecutablePath,
        systemParentPID: @escaping () -> Int32 = { getppid() },
        currentProcessID: @escaping () -> Int32 = { getpid() },
        terminate: @escaping (Int32) -> Void = { pid in _ = kill(pid, SIGTERM) }
    ) {
        let pid: Int32
        if let raw = environment[updateParentPIDKey], let explicit = Int32(raw) {
            pid = explicit
        } else if environment["SMARTPDF_UPDATE_CONFIRM"] != nil {
            // 旧版父进程（0.6.1–0.6.5）启动新版时不会传父 PID；直接向内核查询本进程的父 PID。
            pid = systemParentPID()
        } else {
            return
        }
        guard pid > 1, pid != currentProcessID() else { return }
        schedule {
            guard isAlive(pid) else { return }
            // 作为当前进程的直接父进程时，PID 身份由内核保证；父进程退出后 ppid 会被重新托管为 1。
            let stillDirectParent = systemParentPID() == pid
            if !stillDirectParent, let expectedExecutablePath {
                // 普通情况再按可执行路径核对，防止 PID 被其他程序复用。
                // 旧进程的可执行文件可能已被移到暂存备份导致 proc_pidpath 失败，但此时仍满足直接父子关系，无需路径校验。
                func normalized(_ path: String) -> String {
                    URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
                }
                guard let actual = processPath(pid), normalized(actual) == normalized(expectedExecutablePath) else { return }
            }
            AppLogger.record("更新完成但旧实例仍存活，结束旧进程 \(pid)")
            terminate(pid)
        }
    }

    static func createStagingDirectory(in parent: URL) throws -> URL {
        let url = parent.appendingPathComponent("\(stagingPrefix)\(UUID().uuidString)")
        do {
            try FileManager.default.createDirectory(
                at: url, withIntermediateDirectories: false,
                attributes: [.posixPermissions: 0o700]
            )
        } catch {
            throw UpdateInstallError.cannotLocateTarget(
                "无法写入安装目录，请从发布页手动更新：\(error.localizedDescription)"
            )
        }
        return url
    }

    static func writeStagingMarker(in staging: URL) throws {
        let marker = staging.appendingPathComponent(stagingMarkerName)
        guard (try? stagingMarkerContents.data(using: .utf8)!.write(to: marker)) != nil else {
            throw UpdateInstallError.cannotLocateTarget("无法写入安装标记")
        }
    }

    /// 只清理本用户创建、权限 0700 且仍带解压标记的暂存目录；永不触碰待恢复备份。
    static func cleanInterruptedStaging(in parent: URL) {
        guard let items = try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil) else { return }
        for item in items where item.lastPathComponent.hasPrefix(stagingPrefix) {
            guard isSafeStagingDirectory(item) else { continue }
            // 已写入事务日志的目录保存着旧版备份，即使解压标记残留也绝不能清理。
            guard !FileManager.default.fileExists(atPath: item.appendingPathComponent(transactionLogName).path) else { continue }
            let marker = item.appendingPathComponent(stagingMarkerName)
            guard let contents = try? String(contentsOf: marker, encoding: .utf8),
                  contents == stagingMarkerContents else { continue }
            try? FileManager.default.removeItem(at: item)
        }
    }

    // MARK: - 完整安装流程

    static func install(
        stagedArchive: URL,
        expectedVersion: String,
        expectedArchitecture: String
    ) throws {
        let target = try appTargetResolver?() ?? appTarget()
        let parent = target.deletingLastPathComponent()
        // 生产路径：安装开始前清理上次中断遗留在应用目录旁的暂存目录（仅清理本用户、0700、
        // 仍带解压标记的目录；已交换但未确认的备份不含标记，不会被误删）。
        cleanInterruptedStaging(in: parent)
        let staging = try createStagingDirectory(in: parent)
        AppLogger.record("开始安装 \(expectedVersion)，暂存目录 \(staging.path)")
        do {
            try writeStagingMarker(in: staging)
            let data = try Data(contentsOf: stagedArchive)
            let entries = try ZipInspector.centralDirectory(data: data)
            try validateEntries(entries)
            try runUnzip(archiveURL: stagedArchive, destination: staging)
            let stagedApp = staging.appendingPathComponent(appBundleName)
            try verifyExtractedApp(
                appURL: stagedApp,
                expectedVersion: expectedVersion,
                expectedArchitecture: expectedArchitecture
            )
            // 交换前移除解压标记并写入事务日志；日志在首帧确认成功（或明确回滚）后随暂存目录删除。
            // 标记删除失败会让崩溃恢复误删保存旧版备份的暂存目录，必须 fail-closed。
            try FileManager.default.removeItem(at: staging.appendingPathComponent(stagingMarkerName))
            try writeTransactionLog(in: staging, target: target, version: expectedVersion, state: "pending")
            AppLogger.record("解压与校验通过，开始原子替换")
            try transaction(stagedApp: stagedApp, target: target, swap: { from, to in
                try swapApplications(from, to)
                do {
                    try writeTransactionLog(in: staging, target: target, version: expectedVersion, state: "swapped")
                } catch {
                    // 已交换但日志未落盘：立即换回，避免把未记录状态的新版留在目标位置。
                    do { try swapApplications(from, to) } catch {
                        throw UpdateInstallError.rollbackFailed("事务日志写入失败且无法回滚：\(error.localizedDescription)", backupPath: from.path)
                    }
                    throw error
                }
            }, launch: {
                if let override = launchConfirmationOverride {
                    try override(target, expectedVersion)
                } else {
                    try launchAndConfirm(appURL: target, version: expectedVersion)
                }
            })
            do {
                try FileManager.default.removeItem(at: staging)
            } catch {
                AppLogger.record("安装 \(expectedVersion) 已确认，旧版备份暂存目录清理失败：\(error.localizedDescription)")
            }
            AppLogger.record("安装 \(expectedVersion) 成功，新版启动已确认")
        } catch {
            if case UpdateInstallError.rollbackFailed = error {
                AppLogger.record("回滚失败，原应用与事务日志保存在 \(staging.path)")
                throw error
            }
            try? FileManager.default.removeItem(at: staging)
            AppLogger.record("安装失败：\(error.localizedDescription)")
            throw error
        }
    }


    private static func readPlist(at url: URL) -> [String: Any]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? PropertyListSerialization.propertyList(from: data, options: [], format: nil)
            as? [String: Any]
    }
}
