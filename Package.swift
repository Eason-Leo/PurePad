// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "PurePad",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .executable(name: "PurePad", targets: ["PurePad"])
    ],
    targets: [
        .target(
            name: "SharedFinderMenu",
            path: "Sources/SharedFinderMenu"
        ),
        .executableTarget(
            name: "PurePad",
            dependencies: ["SharedFinderMenu"],
            path: "Sources/PurePad",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreServices"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("FinderSync"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Carbon"),
                .linkedFramework("Vision"),
                .linkedFramework("ServiceManagement")
            ]
        )
    ]
)
