// swift-tools-version:5.9
// JAndMac GUI. No dependencies: SwiftUI, AppKit and CoreGraphics only.
import PackageDescription

let package = Package(
    name: "JAndMacGUI",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "JAndMacGUI",
            path: "Sources/JAndMacGUI",
            linkerSettings: [
                .linkedFramework("SwiftUI"),
                .linkedFramework("AppKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("Security"),
            ]
        ),
        .testTarget(
            name: "JAndMacGUITests",
            dependencies: ["JAndMacGUI"],
            path: "Tests/JAndMacGUITests"
        ),
    ]
)
