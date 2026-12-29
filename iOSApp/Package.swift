// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WinRemote",
    platforms: [
        .iOS(.v17)
    ],
    products: [
        .library(name: "WinRemote", targets: ["WinRemote"])
    ],
    targets: [
        .target(
            name: "WinRemote",
            path: "Sources/WinRemote"
        )
    ]
)
