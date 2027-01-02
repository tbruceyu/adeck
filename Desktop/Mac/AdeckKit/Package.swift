// swift-tools-version: 5.9
import Foundation
import PackageDescription

// Dynamically detect optional non-open-source Private/Cloud Swift client package.
// Open-source builds (no `Private/Cloud/Client/swift` checkout, or with
// `ADECK_OPEN_SOURCE_BUILD=1`) compile cleanly with zero private dependencies.
private let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
private let privateCloudRelativePath = "../../../Private/Cloud/Client/swift"
private let privateCloudManifest = packageDir
    .appendingPathComponent(privateCloudRelativePath)
    .appendingPathComponent("Package.swift")
    .standardizedFileURL
private let forceOpenSource = ProcessInfo.processInfo.environment["ADECK_OPEN_SOURCE_BUILD"] == "1"
private let hasPrivateCloudPackage = !forceOpenSource
    && FileManager.default.fileExists(atPath: privateCloudManifest.path)

var packageDependencies: [Package.Dependency] = [
    // Sparkle — auto-update framework. Adeck also vendors Sparkle through
    // its Xcode project; SwiftPM dedupes the shared dependency.
    .package(url: "https://github.com/sparkle-project/Sparkle.git", from: "2.11.2"),
    .package(url: "https://github.com/jpsim/Yams.git", from: "5.0.0"),
]

var hudDependencies: [Target.Dependency] = [
    "AdeckCore",
    .product(name: "Sparkle", package: "Sparkle"),
    .product(name: "Yams", package: "Yams"),
]

var hudSwiftSettings: [SwiftSetting] = []

if hasPrivateCloudPackage {
    packageDependencies.append(.package(path: privateCloudRelativePath))
    hudDependencies.append(.product(name: "AdeckCloudCore", package: "swift"))
    hudDependencies.append(.product(name: "AdeckCloudMacUI", package: "swift"))
    hudSwiftSettings.append(.define("ADECK_CLOUD_PRIVATE"))
}

// Local SwiftPM package providing Adeck's core agent lifecycle engine (`AdeckCore`)
// and native status HUD / settings / hook management (`AdeckHUD`).
let package = Package(
    name: "AdeckKit",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "AdeckCore", targets: ["AdeckCore"]),
        .library(name: "AdeckHUD", targets: ["AdeckHUD"]),
    ],
    dependencies: packageDependencies,
    targets: [
        .target(
            name: "AdeckCore",
            path: "Sources/AdeckCore"
        ),
        .target(
            name: "AdeckHUD",
            dependencies: hudDependencies,
            path: "Sources/AdeckHUD",
            resources: [
                .copy("Resources")
            ],
            swiftSettings: hudSwiftSettings
        ),
        .testTarget(
            name: "AdeckCoreTests",
            dependencies: ["AdeckCore", "AdeckHUD"],
            path: "Tests/AdeckCoreTests",
            swiftSettings: hudSwiftSettings
        ),
    ]
)
