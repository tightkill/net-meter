// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "NetMeter",
    platforms: [
        .macOS(.v14)
    ],
    targets: [
        .systemLibrary(
            name: "CPcap"
        ),
        .executableTarget(
            name: "NetMeter",
            dependencies: ["CPcap"]
        ),
        .testTarget(
            name: "NetMeterTests",
            dependencies: ["NetMeter"]
        ),
    ],
    swiftLanguageModes: [.v6]
)
