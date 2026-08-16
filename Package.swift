// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "TomatoJuice",
    platforms: [.macOS("26.0")],
    targets: [
        .executableTarget(
            name: "TomatoJuice",
            path: "Sources/TomatoJuice",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)
