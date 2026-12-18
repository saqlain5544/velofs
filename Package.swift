// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VeloFS",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "CVeloCore", targets: ["CVeloCore"]),
        .library(name: "VeloCoreSwift", targets: ["VeloCoreSwift"]),
        .executable(name: "VeloApp", targets: ["VeloApp"]),
        .executable(name: "VeloBench", targets: ["VeloBench"])
    ],
    targets: [
        .target(
            name: "CVeloCore",
            path: "Sources/CVeloCore",
            publicHeadersPath: "include",
            cSettings: [
                .headerSearchPath("src"),
                .unsafeFlags([
                    "-std=c17",
                    "-Wall",
                    "-Wextra",
                    "-Wno-unused-parameter",
                    "-D_DARWIN_C_SOURCE"
                ])
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedLibrary("z"),
                .linkedLibrary("bz2"),
                .linkedLibrary("compression"),
                .linkedLibrary("xar"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreServices"),
                .linkedFramework("DiskArbitration"),
                .linkedFramework("Security")
            ]
        ),
        .target(
            name: "VeloCoreSwift",
            dependencies: ["CVeloCore"],
            path: "Sources/VeloCoreSwift",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("AppKit"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("DiskArbitration")
            ]
        ),
        .executableTarget(
            name: "VeloApp",
            dependencies: ["CVeloCore", "VeloCoreSwift"],
            path: "Sources/VeloApp",
            exclude: ["Shaders/VeloShaders.metal"],
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("ImageIO"),
                .linkedFramework("PDFKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("SceneKit"),
                .linkedFramework("ModelIO"),
                .linkedFramework("QuickLookUI"),
                .linkedFramework("QuickLookThumbnailing"),
                .linkedFramework("CoreText"),
                .linkedFramework("Security"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .executableTarget(
            name: "VeloBench",
            dependencies: ["CVeloCore", "VeloCoreSwift"],
            path: "Sources/VeloBench",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .testTarget(
            name: "VeloFSTests",
            dependencies: ["CVeloCore", "VeloCoreSwift", "VeloApp"],
            path: "Tests/VeloFSTests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
