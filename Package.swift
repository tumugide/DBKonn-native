// swift-tools-version: 6.0

import Foundation
import PackageDescription

// MARK: - Command Line Tools workaround for Swift Testing
//
// With only the Command Line Tools installed, SwiftPM's default build system
// finds `Testing.framework` but not the macro plugin that expands `@Test` and
// `#expect`, which CLT ships in a `testing/` subdirectory the compiler does
// not search:
//
//     external macro implementation type 'TestingMacros.TestDeclarationMacro'
//     could not be found for macro 'Test'
//
// So when — and only when — the active developer directory is the CLT, point
// the test targets at that plugin. Under Xcode the list is empty and Xcode's
// own plugin is used. `DEVELOPER_DIR` takes precedence over `xcode-select`,
// exactly as it does for the toolchain itself.
let testingPluginFlags: [String] = {
    let developerDir =
        ProcessInfo.processInfo.environment["DEVELOPER_DIR"]
        ?? (try? FileManager.default.destinationOfSymbolicLink(atPath: "/var/db/xcode_select_link"))
    guard let developerDir, developerDir.hasSuffix("CommandLineTools") else { return [] }
    let pluginDir = "\(developerDir)/usr/lib/swift/host/plugins/testing"
    guard FileManager.default.fileExists(atPath: "\(pluginDir)/libTestingMacros.dylib") else {
        return []
    }
    return ["-plugin-path", pluginDir]
}()

let testSwiftSettings: [SwiftSetting] =
    testingPluginFlags.isEmpty ? [] : [.unsafeFlags(testingPluginFlags)]

// MARK: - Package

let package = Package(
    name: "DBKonn",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "DBKonnCore", targets: ["DBKonnCore"]),
        .library(name: "DBKonnDrivers", targets: ["DBKonnDrivers"]),
        .library(name: "DBKonnUIModel", targets: ["DBKonnUIModel"]),
        .executable(name: "DBKonnApp", targets: ["DBKonnApp"]),
    ],
    dependencies: [
        .package(url: "https://github.com/vapor/postgres-nio.git", from: "1.33.1"),
        // Vendored with a login fix for caching_sha2_password — see Vendor/mysql-nio/VENDORED.md.
        .package(path: "Vendor/mysql-nio"),
        // SQL Server. Vendored with a one-function patch because upstream does
        // not compile against current postgres-nio — see Vendor/tds-nio/VENDORED.md.
        .package(path: "Vendor/tds-nio"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.103.0"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.6.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.37.5"),
        .package(url: "https://github.com/apple/swift-nio-ssh.git", from: "0.15.0"),
        // Zips the XLSX export (see `XLSXWriter`).
        .package(url: "https://github.com/weichsel/ZIPFoundation.git", from: "0.9.19"),
    ],
    targets: [
        // Zero external dependencies. Models, SQL engine, storage, errors.
        // Kept dependency-free so the inner build/test loop stays fast.
        .target(name: "DBKonnCore"),

        // The four wire-protocol drivers. Isolated so the heavy NIO/BoringSSL
        // build only happens for targets that actually need it. SQLite is the
        // system `libsqlite3`, imported as the `SQLite3` module.
        .target(
            name: "DBKonnDrivers",
            dependencies: [
                "DBKonnCore",
                .product(name: "PostgresNIO", package: "postgres-nio"),
                .product(name: "MySQLNIO", package: "mysql-nio"),
                .product(name: "TDSNIO", package: "tds-nio"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
                .product(name: "NIOSSL", package: "swift-nio-ssl"),
                .product(name: "Logging", package: "swift-log"),
            ]
        ),

        // App logic with no view code, so `swift test` can cover it. Must never
        // import AppKit or SwiftUI.
        .target(
            name: "DBKonnUIModel",
            dependencies: [
                "DBKonnCore",
                .product(name: "ZIPFoundation", package: "ZIPFoundation"),
            ]
        ),

        // macOS SwiftUI/AppKit shell.
        .executableTarget(
            name: "DBKonnApp",
            dependencies: ["DBKonnCore", "DBKonnDrivers", "DBKonnUIModel"]
        ),

        .testTarget(
            name: "DBKonnCoreTests",
            dependencies: ["DBKonnCore"],
            swiftSettings: testSwiftSettings
        ),
        .testTarget(
            name: "DBKonnUIModelTests",
            dependencies: ["DBKonnUIModel", .product(name: "ZIPFoundation", package: "ZIPFoundation")],
            swiftSettings: testSwiftSettings
        ),
        .testTarget(
            name: "DBKonnDriversTests",
            dependencies: [
                "DBKonnDrivers",
                "DBKonnUIModel",
                .product(name: "PostgresNIO", package: "postgres-nio"),
                .product(name: "MySQLNIO", package: "mysql-nio"),
                .product(name: "TDSNIO", package: "tds-nio"),
                .product(name: "NIOSSH", package: "swift-nio-ssh"),
            ],
            swiftSettings: testSwiftSettings
        ),
    ]
)
