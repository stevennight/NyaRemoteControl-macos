// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "NyaRemoteControl",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .library(name: "NyaMacCore", targets: ["NyaMacCore"]),
        .executable(name: "NyaRemoteControl", targets: ["NyaRemoteControlApp"]),
        .executable(name: "nya-host-agent", targets: ["NyaHostAgent"]),
    ],
    targets: [
        .systemLibrary(
            name: "CNyaMacCore",
            path: "macos/Bridging"
        ),
        .target(
            name: "NyaMacCore",
            dependencies: ["CNyaMacCore"],
            path: "macos/NyaMacCore",
            linkerSettings: [
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFoundation"),
            ]
        ),
        .executableTarget(
            name: "NyaRemoteControlApp",
            dependencies: ["NyaMacCore", "CNyaMacCore"],
            path: "macos/App",
            linkerSettings: [
                .unsafeFlags(["-Ltarget/release", "-Ltarget/debug", "-lnya_macos_core"]),
                .linkedFramework("AppKit"),
                .linkedFramework("WebKit"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("GameController"),
                .linkedFramework("CoreHaptics"),
                .linkedFramework("Carbon"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("Security"),
                .linkedFramework("LocalAuthentication"),
            ]
        ),
        .executableTarget(
            name: "NyaHostAgent",
            dependencies: ["NyaMacCore"],
            path: "macos/HostAgent",
            linkerSettings: [
                .unsafeFlags(["-Ltarget/release", "-Ltarget/debug", "-lnya_macos_core"]),
                .linkedFramework("AppKit"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("IOKit"),
                .linkedFramework("Security"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Metal"),
            ]
        ),
        .executableTarget(
            name: "nya-mac-tests",
            dependencies: ["NyaMacCore"],
            path: "macos/Tests",
            linkerSettings: [
                .unsafeFlags(["-Ltarget/release", "-Ltarget/debug", "-lnya_macos_core"]),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Security"),
            ]
        ),
    ]
)
