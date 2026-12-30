// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "InodePortal",
    defaultLocalization: "en",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "InodePortalCore", targets: ["InodePortalCore"]),
        .executable(name: "inode-portal-probe", targets: ["inode-portal-probe"]),
        .executable(name: "InodePortalApp", targets: ["InodePortalApp"]),
    ],
    targets: [
        .target(name: "InodePortalCore"),
        .executableTarget(name: "inode-portal-probe", dependencies: ["InodePortalCore"]),
        .executableTarget(
            name: "InodePortalApp",
            dependencies: ["InodePortalCore"],
            resources: [.process("Resources")]
        ),
        .testTarget(name: "InodePortalCoreTests", dependencies: ["InodePortalCore"]),
    ]
)
