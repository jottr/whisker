// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "whisker",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(name: "whisker", swiftSettings: [.swiftLanguageMode(.v5)])
    ]
)
