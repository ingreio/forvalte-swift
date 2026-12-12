// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Forvalte",
    platforms: [.iOS(.v16), .macOS(.v13)],
    products: [.library(name: "Forvalte", targets: ["Forvalte"])],
    targets: [
        .target(name: "Forvalte"),
        .testTarget(name: "ForvalteTests", dependencies: ["Forvalte"]),
    ]
)
