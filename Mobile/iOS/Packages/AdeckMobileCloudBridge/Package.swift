// swift-tools-version: 6.0
import Foundation
import PackageDescription

// Dynamically detect optional non-open-source Private/Cloud Swift client package.
// Open-source builds (no `Private/Cloud/Client/swift` checkout, or with
// `ADECK_OPEN_SOURCE_BUILD=1`) compile cleanly with zero private dependencies.
private let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
private let privateCloudRelativePath = "../../../../Private/Cloud/Client/swift"
private let privateCloudManifest = packageDir
    .appendingPathComponent(privateCloudRelativePath)
    .appendingPathComponent("Package.swift")
    .standardizedFileURL
private let forceOpenSource = ProcessInfo.processInfo.environment["ADECK_OPEN_SOURCE_BUILD"] == "1"
private let hasPrivateCloudPackage = !forceOpenSource
    && FileManager.default.fileExists(atPath: privateCloudManifest.path)

var packageDependencies: [Package.Dependency] = []
var bridgeDependencies: [Target.Dependency] = []
var bridgeSwiftSettings: [SwiftSetting] = []

if hasPrivateCloudPackage {
    packageDependencies.append(.package(path: privateCloudRelativePath))
    bridgeDependencies.append(.product(name: "AdeckCloudCore", package: "swift"))
    bridgeDependencies.append(.product(name: "AdeckCloudIOSUI", package: "swift"))
    bridgeSwiftSettings.append(.define("ADECK_CLOUD_PRIVATE"))
}

let package = Package(
    name: "AdeckMobileCloudBridge",
    platforms: [.iOS(.v18)],
    products: [
        .library(
            name: "AdeckMobileCloudBridge",
            targets: ["AdeckMobileCloudBridge"]
        ),
    ],
    dependencies: packageDependencies,
    targets: [
        .target(
            name: "AdeckMobileCloudBridge",
            dependencies: bridgeDependencies,
            path: "Sources/AdeckMobileCloudBridge",
            swiftSettings: bridgeSwiftSettings
        ),
    ]
)
