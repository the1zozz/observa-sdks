// swift-tools-version:5.7
// The iOS SDK, from this repository's root so Swift Package Manager can install it by the repository's address.
import PackageDescription

let package = Package(
    name: "Observa",
    platforms: [.iOS(.v13), .macOS(.v10_15)],
    products: [
        .library(name: "Observa", targets: ["Observa"]),
    ],
    targets: [
        .target(name: "Observa", path: "ios/Sources/Observa"),
        .testTarget(name: "ObservaTests", dependencies: ["Observa"], path: "ios/Tests/ObservaTests"),
    ]
)
