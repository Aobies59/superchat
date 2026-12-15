// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Superchat",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "Superchat",
            path: "Sources/Superchat",
            // Linked explicitly: without it the video player's classes aren't loaded at run
            // time and the app crashes the moment a video starts playing.
            linkerSettings: [.linkedFramework("AVKit"), .linkedFramework("AVFoundation")]
        )
    ],
    swiftLanguageModes: [.v5]
)
