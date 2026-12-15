// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Superchat",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "Superchat",
            path: "Sources/Superchat"
        )
    ],
    swiftLanguageModes: [.v5]
)
