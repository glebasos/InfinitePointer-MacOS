// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "InfinitePointer",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "InfinitePointer",
            path: "Sources/InfinitePointer",
            swiftSettings: [
                .unsafeFlags(["-Osize"], .when(configuration: .release))
            ]
        ),
        .testTarget(
            name: "InfinitePointerTests",
            dependencies: ["InfinitePointer"],
            path: "Tests/InfinitePointerTests"
        ),
    ]
)
