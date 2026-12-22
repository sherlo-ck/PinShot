// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "PinShot",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "PinShot", targets: ["PinShot"])
    ],
    targets: [
        .executableTarget(
            name: "PinShot",
            path: "Sources/PinShot",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Vision"),
                .linkedFramework("Carbon"),
                .linkedFramework("CoreImage"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("AVKit"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("ImageIO"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("Speech")
            ]
        )
    ]
)
