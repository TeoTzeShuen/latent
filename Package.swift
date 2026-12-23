// swift-tools-version: 6.2
import Foundation
import PackageDescription

// Work around a Swift 6.4 CommandLineTools-only incremental build bug where
// swiftbuild omits libTestingMacros.dylib during incremental test emit-module.
let cltTestingMacroPlugin = "/Library/Developer/CommandLineTools/usr/lib/swift/host/plugins/testing/libTestingMacros.dylib"
let testSwiftSettings: [SwiftSetting] = FileManager.default.fileExists(atPath: cltTestingMacroPlugin)
    ? [.unsafeFlags(["-load-plugin-library", cltTestingMacroPlugin])]
    : []

let package = Package(
    name: "FilmSimulation",
    platforms: [
        // The linker stamps this version as the binary's SDK, and macOS only gives Liquid Glass to apps stamped 26 or later.
        .macOS(.v26)
    ],
    products: [
        .library(name: "FilmSimCore", targets: ["FilmSimCore"]),
        .executable(name: "filmsim-cli", targets: ["filmsim-cli"]),
        .executable(name: "Latent", targets: ["Latent"])
    ],
    targets: [
        .systemLibrary(
            name: "CLibRaw",
            pkgConfig: "libraw",
            providers: [
                .brew(["libraw"])
            ]
        ),
        .target(
            name: "FilmSimCore",
            dependencies: ["CLibRaw"],
            resources: [
                .copy("Shaders"),
                .copy("Profiles")
            ],
            linkerSettings: [
                .linkedFramework("Metal"),
                .linkedFramework("ImageIO"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreImage"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .executableTarget(
            name: "filmsim-cli",
            dependencies: ["FilmSimCore"]
        ),
        .executableTarget(
            name: "Latent",
            dependencies: ["FilmSimCore"],
            resources: [
                .copy("Resources")
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("QuartzCore"),
                .linkedFramework("Metal"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .testTarget(
            name: "FilmSimCoreTests",
            dependencies: ["FilmSimCore"],
            swiftSettings: testSwiftSettings
        ),
        .testTarget(
            name: "LatentTests",
            dependencies: ["Latent", "FilmSimCore"],
            swiftSettings: testSwiftSettings
        ),
        .testTarget(
            name: "CommandLineTests",
            dependencies: ["filmsim-cli", "FilmSimCore"],
            swiftSettings: testSwiftSettings
        )
    ]
)
