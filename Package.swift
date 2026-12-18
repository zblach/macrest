// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "macrest",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "MacrestCore"),
        // The management / status UI. Never runs backups itself.
        .executableTarget(name: "macrest", dependencies: ["MacrestCore"]),
        // Headless runner launched by launchd; owns the toast.
        .executableTarget(name: "macrest-run", dependencies: ["MacrestCore"]),
        // Framework-free checks for machines without XCTest / Swift Testing macros.
        .executableTarget(name: "selfcheck", dependencies: ["MacrestCore"]),
        .testTarget(name: "MacrestCoreTests", dependencies: ["MacrestCore"]),
    ]
)
