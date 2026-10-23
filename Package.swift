// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "WinOnMac",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "WinOnMac", targets: ["WinOnMac"])
    ],
    targets: [
        .executableTarget(
            name: "WinOnMac",
            path: "Sources/WinOnMac"
        )
    ]
)
