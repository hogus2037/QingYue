// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "BookFormatKit",
    platforms: [
        .iOS(.v17),
        .macOS(.v14)
    ],
    products: [
        .library(name: "BookFormatCore", targets: ["BookFormatCore"]),
        .library(name: "BookFormatTXT", targets: ["BookFormatTXT"]),
        .library(name: "BookFormatEPUB", targets: ["BookFormatEPUB"]),
        .library(name: "BookFormatPDF", targets: ["BookFormatPDF"]),
        .library(name: "BookFormatCBZ", targets: ["BookFormatCBZ"]),
        .library(name: "BookFormatKit", targets: ["BookFormatKit"]),
        .executable(name: "ebook-cli", targets: ["EBookCLI"])
    ],
    targets: [
        .target(
            name: "BookFormatCore",
            dependencies: []
        ),
        .target(
            name: "BookFormatTXT",
            dependencies: ["BookFormatCore"]
        ),
        .target(
            name: "BookFormatEPUB",
            dependencies: ["BookFormatCore"]
        ),
        .target(
            name: "BookFormatPDF",
            dependencies: ["BookFormatCore"]
        ),
        .target(
            name: "BookFormatCBZ",
            dependencies: ["BookFormatCore"]
        ),
        .target(
            name: "BookFormatKit",
            dependencies: [
                "BookFormatCore",
                "BookFormatTXT",
                "BookFormatEPUB",
                "BookFormatPDF",
                "BookFormatCBZ"
            ]
        ),
        .executableTarget(
            name: "EBookCLI",
            dependencies: ["BookFormatKit"]
        ),
        .testTarget(
            name: "BookFormatKitTests",
            dependencies: ["BookFormatKit"]
        )
    ]
)
