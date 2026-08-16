// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "whisker",
    platforms: [.macOS(.v13)],
    dependencies: [.package(url: "https://github.com/LebJe/TOMLKit.git", from: "0.6.0")],
    targets: [
        .executableTarget(
            name: "whisker",
            dependencies: [.product(name: "TOMLKit", package: "TOMLKit")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
