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
        .executable(name: "xyz-axi", targets: ["xyz-axi"]),
    ],
    targets: [
        .target(name: "PrivateTerminal"),
        .target(name: "XYZAXICore", dependencies: ["XiaoyuzhouExporterCore"]),
        .executableTarget(name: "xyz-axi", dependencies: ["XYZAXICore"]),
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
            dependencies: ["XiaoyuzhouExporterCore", "XYZAXICore"]
        ),
    ]
)
