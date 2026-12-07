// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "XiaoyuzhouExporter",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "XiaoyuzhouExporterCore",
            targets: ["XiaoyuzhouExporterCore"]
        ),
        .executable(
            name: "xyz-export",
            targets: ["xyz-export"]
        ),
    ],
    targets: [
        .target(name: "PrivateTerminal"),
        .target(
            name: "XiaoyuzhouExporterCore",
            dependencies: ["PrivateTerminal"]
        ),
        .executableTarget(
            name: "xyz-export",
            dependencies: ["XiaoyuzhouExporterCore"]
        ),
        .testTarget(
            name: "XiaoyuzhouExporterTests",
            dependencies: ["XiaoyuzhouExporterCore"]
        ),
    ]
)
