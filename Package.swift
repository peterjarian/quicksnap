// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "quicksnap",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "quicksnap",
            path: "Sources/quicksnap",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
