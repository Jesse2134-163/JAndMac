// swift-tools-version:5.9
// JAndMac host. No dependencies: Apple SDKs only.
import PackageDescription

let package = Package(
    name: "JAndMacHost",
    platforms: [.macOS(.v14)],
    targets: [
        // Declarations for the private CGVirtualDisplay classes (CoreGraphics). Nothing else.
        .target(name: "CGVirtualDisplayPrivate", path: "Sources/CGVirtualDisplayPrivate"),
        .executableTarget(
            name: "jandmac",
            dependencies: ["CGVirtualDisplayPrivate"],
            path: "Sources/JAndMacHost",
            linkerSettings: [
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("ApplicationServices"),
            ]
        ),
        .testTarget(
            name: "JAndMacProtocolTests",
            dependencies: ["jandmac"],
            path: "Tests/JAndMacProtocolTests"
        ),
    ]
)
