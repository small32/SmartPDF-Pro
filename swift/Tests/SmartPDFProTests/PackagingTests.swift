import Foundation
import Testing
@testable import SmartPDFPro

@Suite("发布元数据")
struct ReleaseMetadataTests {
    private static let repoRoot: URL = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    private static func infoPlist() throws -> [String: Any] {
        let data = try Data(contentsOf: repoRoot.appendingPathComponent("swift/Info.plist"))
        return try #require(PropertyListSerialization.propertyList(from: data, options: [], format: nil) as? [String: Any])
    }

    @Test func bundleIdentityIsStable() throws {
        let plist = try Self.infoPlist()
        #expect(plist["CFBundleIdentifier"] as? String == "local.smartpdf.pro.reader")
        #expect(plist["CFBundleExecutable"] as? String == "SmartPDFPro")
    }

    @Test func ofdIsDeclaredAsOwnerWithNativeReader() throws {
        let plist = try Self.infoPlist()
        let documentTypes = try #require(plist["CFBundleDocumentTypes"] as? [[String: Any]])
        let ofd = try #require(documentTypes.first { $0["CFBundleTypeName"] as? String == "OFD Document" })
        #expect(ofd["LSHandlerRank"] as? String == "Owner")
    }

    @Test func versionIsSingleSourced() throws {
        let plist = try Self.infoPlist()
        let version = try String(contentsOf: Self.repoRoot.appendingPathComponent("swift/Sources/SmartPDFPro/Resources/VERSION"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        #expect(!version.isEmpty)
        #expect(plist["CFBundleShortVersionString"] as? String == version)
        #expect(plist["CFBundleVersion"] as? String == version)
        let workflow = try String(contentsOf: Self.repoRoot.appendingPathComponent(".github/workflows/swift-build.yml"), encoding: .utf8)
        #expect(!workflow.contains("SMARTPDF_UPDATE_KEY"))
        #expect(!workflow.contains("gh release create"))
        #expect(!workflow.contains("ssh-keygen -Y sign"))
        #expect(workflow.contains("runs-on: ubuntu-latest"))
    }

    @Test func swiftUpdateAssetsAreNamespacedSeparatelyFromRust() throws {
        #expect(UpdateService.swiftArchiveName == "SmartPDF-Pro-Swift-macOS-arm64.zip")
        #expect(UpdateService.machineArchitecture == "arm64")
    }

    @Test func buildScriptPackagesSwiftSpecificArchives() throws {
        let script = try String(contentsOf: Self.repoRoot.appendingPathComponent("swift/build_app.sh"), encoding: .utf8)
        #expect(script.contains("SmartPDF-Pro-Swift-macOS-$ARCH.zip"))
        #expect(!script.contains("x86_64"))
        #expect(!script.contains("dist/swift/SmartPDF-Pro-macOS-"))
        #expect(script.contains("Apple Silicon (arm64)"))
    }

    @Test func swiftWorkflowLeavesReleaseBuildsToLocalMachine() throws {
        let workflow = try String(contentsOf: Self.repoRoot.appendingPathComponent(".github/workflows/swift-build.yml"), encoding: .utf8)
        #expect(!workflow.contains("runs-on: macos-"))
        #expect(!workflow.contains("./swift/run_tests.sh"))
        #expect(!workflow.contains("./swift/build_app.sh"))
        #expect(!workflow.contains("gh release create"))
        #expect(!workflow.contains("SMARTPDF_UPDATE_KEY"))
        #expect(workflow.contains("workflow_dispatch:"))
        let rustWorkflow = try String(contentsOf: Self.repoRoot.appendingPathComponent(".github/workflows/build-macos.yml"), encoding: .utf8)
        #expect(!rustWorkflow.contains("runs-on: macos-"))
        #expect(!rustWorkflow.contains("gh release ") && !rustWorkflow.contains("action-gh-release"))
        #expect(!rustWorkflow.contains("./build_app.sh"))
        #expect(!rustWorkflow.contains("SMARTPDF_UPDATE_KEY"))
    }
}
