// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "Quicksnap",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "Quicksnap",
            path: "Sources/Quicksnap",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
