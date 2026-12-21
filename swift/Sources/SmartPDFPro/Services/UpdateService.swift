import CryptoKit
import Foundation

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
    let signature: UpdateAsset
    let sha256: String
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

    @Published var release: UpdateRelease?
    @Published var isChecking = false
    @Published var isDownloading = false
    @Published var errorMessage: String?
    @Published var infoMessage: String?
    @Published var isUpdateAvailable = false
    @Published var installable: InstallableUpdate?

    private let endpoint = URL(string: "https://api.github.com/repos/small32/SmartPDF-Pro/releases/latest")!

    private var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.6.0"
    }

    func check() async {
        isChecking = true
        errorMessage = nil
        infoMessage = nil
        installable = nil
        defer { isChecking = false }
        do {
            let (data, response) = try await URLSession.shared.data(from: endpoint)
            guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
                throw URLError(.badServerResponse)
            }
            let decoded = try JSONDecoder().decode(UpdateRelease.self, from: data)
            guard !decoded.draft, !decoded.prerelease,
                  VersionCompare.isNewer(decoded.tagName, than: currentVersion) else {
                release = decoded
                isUpdateAvailable = false
                return
            }
            release = decoded
            isUpdateAvailable = true
            installable = findInstallable(in: decoded)
        } catch {
            errorMessage = "检查更新失败：\(error.localizedDescription)"
        }
    }

    func downloadAndVerify(_ update: InstallableUpdate) async {
        isDownloading = true
        errorMessage = nil
        infoMessage = nil
        defer { isDownloading = false }
        do {
            let signature = try await fetch(update.signature.browserDownloadURL, limit: 16_384)
            let archive = try await fetch(update.archive.browserDownloadURL, limit: 256_000_000)
            try verify(archive: archive, signature: signature, against: update)
            infoMessage = "更新包下载并验签通过。Swift 版尚未启用自动安装，请前往发布页手动安装。"
        } catch let error as UpdateDownloadError {
            errorMessage = error.localizedDescription
        } catch {
            errorMessage = "下载更新失败：\(error.localizedDescription)"
        }
    }

    private func fetch(_ url: URL, limit: Int) async throws -> Data {
        guard url.scheme?.lowercased() == "https", url.host == "github.com" else {
            throw UpdateDownloadError.badResponse
        }
        let (data, response) = try await URLSession.shared.data(from: url)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              data.count > 0, data.count <= limit else {
            throw UpdateDownloadError.badResponse
        }
        return data
    }

    private func verify(archive: Data, signature: Data, against update: InstallableUpdate) throws {
        guard Int64(archive.count) == update.archive.size else {
            throw UpdateDownloadError.sizeMismatch
        }
        let digest = SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        guard digest == update.sha256 else {
            throw UpdateDownloadError.digestMismatch
        }
        guard let signersURL = Bundle.main.url(forResource: "update-signers", withExtension: nil)
                ?? Bundle.module.url(forResource: "update-signers", withExtension: nil) else {
            throw UpdateDownloadError.signerListMissing
        }
        guard verifyEd25519(archive: archive, signature: signature, signersURL: signersURL) else {
            throw UpdateDownloadError.signatureInvalid
        }
    }

    nonisolated private func verifyEd25519(archive: Data, signature: Data, signersURL: URL) -> Bool {
        let signatureURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("smartpdf-update-\(UUID().uuidString).sig")
        guard (try? signature.write(to: signatureURL)) != nil else { return false }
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
        let input = Pipe()
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: archive)
            try input.fileHandleForWriting.close()
            process.waitUntilExit()
            return process.terminationStatus == 0
        } catch {
            return false
        }
    }

    private func findInstallable(in release: UpdateRelease) -> InstallableUpdate? {
        let filename = "SmartPDF-Pro-macOS-\(machineArchitecture).zip"
        let signature = release.assets.first {
            $0.name == filename + ".sig" && (1...16_384).contains($0.size)
        }
        guard let signature else { return nil }
        return release.assets
            .compactMap { asset -> InstallableUpdate? in
                guard asset.name == filename, (1...256_000_000).contains(asset.size),
                      asset.browserDownloadURL.host == "github.com",
                      signature.browserDownloadURL.host == "github.com",
                      let digest = asset.digest?.lowercased(),
                      let hex = digest.hasPrefix("sha256:") ? String(digest.dropFirst("sha256:".count)) : nil,
                      hex.count == 64, hex.allSatisfy(\.isHexDigit) else { return nil }
                return InstallableUpdate(archive: asset, signature: signature, sha256: hex)
            }
            .first
    }

    private var machineArchitecture: String {
        #if arch(arm64)
        return "arm64"
        #else
        return "x86_64"
        #endif
    }
}

enum VersionCompare {
    static func isNewer(_ candidate: String, than current: String) -> Bool {
        numbers(current).lexicographicallyPrecedes(numbers(candidate))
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
    var isHexDigit: Bool { isNumber || ("a"..."f").contains(self) || ("A"..."F").contains(self) }
}
