// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "WinOnMac",
    defaultLocalization: "ko",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "WinOnMac", targets: ["WinOnMac"])
    ],
    targets: [
        .executableTarget(
            name: "WinOnMac",
            path: "Sources/WinOnMac",
            resources: [
                // Korean is the source language; English lives alongside it in the catalog
                .process("Resources/Localizable.xcstrings")
            ]
        )
    ]
)
