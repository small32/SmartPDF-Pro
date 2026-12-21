// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SmartPDFPro",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "SmartPDFPro", targets: ["SmartPDFPro"])
    ],
    targets: [
        .executableTarget(
            name: "SmartPDFPro",
            path: "Sources/SmartPDFPro",
            resources: [.process("Resources")]
        ),
        .testTarget(
            name: "SmartPDFProTests",
            dependencies: ["SmartPDFPro"],
            path: "Tests/SmartPDFProTests"
        )
    ]
)
