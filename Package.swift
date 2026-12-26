// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "imagera-swift",
    platforms: [.macOS(.v12), .iOS(.v15), .tvOS(.v15), .watchOS(.v8), .visionOS(.v1)],
    products: [.library(name: "Imagera", targets: ["Imagera"])],
    targets: [
        .target(name: "Imagera"),
        .testTarget(name: "ImageraTests", dependencies: ["Imagera"]),
    ]
)
