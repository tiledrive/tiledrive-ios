// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "TileDrive",
    platforms: [
        .iOS(.v15),
    ],
    products: [
        .library(name: "TileDrive", targets: ["TileDrive"]),
    ],
    dependencies: [
        .package(url: "https://github.com/maplibre/maplibre-gl-native-distribution", from: "7.1.0"),
    ],
    targets: [
        .target(
            name: "TileDrive",
            dependencies: [
                .product(name: "MapLibre", package: "maplibre-gl-native-distribution"),
            ]
        ),
        .testTarget(
            name: "TileDriveTests",
            dependencies: ["TileDrive"]
        ),
    ]
)
