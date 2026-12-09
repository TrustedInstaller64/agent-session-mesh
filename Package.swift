// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "agy-session-mesh",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .library(name: "SessionMeshCore", targets: ["SessionMeshCore"]),
        .executable(name: "agy-session-mesh", targets: ["agy-session-mesh"])
    ],
    targets: [
        .target(name: "SessionMeshCore"),
        .executableTarget(
            name: "agy-session-mesh",
            dependencies: ["SessionMeshCore"]
        ),
        .testTarget(
            name: "SessionMeshCoreTests",
            dependencies: ["SessionMeshCore"]
        )
    ],
    swiftLanguageModes: [.v5]
)
