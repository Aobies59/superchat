// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Superchat",
    platforms: [.macOS(.v15)],
    targets: [
        // whisper.cpp for transcribing audio messages, built by scripts/build-whisper.sh.
        .systemLibrary(name: "CWhisper", path: "Sources/CWhisper"),
        .executableTarget(
            name: "Superchat",
            dependencies: ["CWhisper"],
            path: "Sources/Superchat",
            // AVKit and AVFoundation are linked explicitly: without it the video player's
            // classes aren't loaded at run time and the app crashes the moment a video starts.
            linkerSettings: [
                .linkedFramework("AVKit"), .linkedFramework("AVFoundation"),
                .unsafeFlags(["-L\(Context.packageDirectory)/../vendor/whisper/lib"]),
            ]
        )
    ],
    swiftLanguageModes: [.v5]
)
