// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Canopy",
    platforms: [.macOS(.v13), .iOS(.v17)],
    products: [
        .library(name: "Canopy", targets: ["Canopy"]),
        .library(name: "CanopyM68", targets: ["CanopyM68", "PineconeM68"]),
        .library(name: "CanopyNetwork", targets: ["CanopyNetwork"])
    ],
    dependencies: [
        .package(path: "Dependencies/Pinecone64"),
        .package(path: "Dependencies/Pinecone32")
    ],
    targets: [
        .target(name: "CanopyDevices"),
        .target(name: "CanopyNetwork"),
        .target(
            name: "PineconeM68",
            dependencies: [.product(name: "CPinecone32", package: "Pinecone32")],
            cSettings: [.headerSearchPath("Board/include")]
        ),
        .target(name: "CanopyM68", dependencies: ["PineconeM68"]),
        .target(
            name: "Canopy",
            dependencies: [
                .product(name: "ARM64Interpreter", package: "Pinecone64"),
                "CanopyDevices", "CanopyNetwork", "CanopyM68"
            ]
        ),
        .testTarget(
            name: "CanopyTests",
            dependencies: [
                "Canopy", "CanopyDevices", "CanopyM68",
                .product(name: "ARM64Interpreter", package: "Pinecone64")
            ]
        )
    ]
)
