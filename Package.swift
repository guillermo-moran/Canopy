// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Canopy",
    platforms: [.macOS(.v13), .iOS(.v17)],
    products: [.library(name: "Canopy", targets: ["Canopy"])],
    dependencies: [.package(path: "Dependencies/Pinecone64")],
    targets: [
        .target(name: "CanopyDevices"),
        .target(
            name: "Canopy",
            dependencies: [
                .product(name: "ARM64Interpreter", package: "Pinecone64"),
                "CanopyDevices"
            ]
        ),
        .testTarget(
            name: "CanopyTests",
            dependencies: [
                "Canopy", "CanopyDevices",
                .product(name: "ARM64Interpreter", package: "Pinecone64")
            ]
        )
    ]
)
