// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "ADBBridge",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "ADBBridge", targets: ["ADBBridge"])
    ],
    targets: [
        .executableTarget(name: "ADBBridge")
    ]
)
