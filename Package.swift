// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "DECT",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "OneClickTableExport", targets: ["DECT"])
    ],
    targets: [
        .target(
            name: "CVorbisPreview",
            path: ".",
            exclude: [
                "Assets", "Sources", "dist", "scripts", "HELP.md", "Info.plist",
                "README.md", "build-app.sh", "Tools/inspect-language-workbooks.mjs",
                "Tools/render-icon.swift", "Vendor/stb_vorbis.LICENSE",
                "Vendor/stb_vorbis.c", ".github"
            ],
            sources: ["Tools/VorbisPreview.c"],
            publicHeadersPath: "Tools",
            cSettings: [
                .unsafeFlags(["-Wno-tautological-compare"])
            ]
        ),
        .executableTarget(
            name: "DECT",
            dependencies: ["CVorbisPreview"],
            path: "Sources",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Security")
            ]
        )
    ]
)
