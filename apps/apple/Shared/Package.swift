// swift-tools-version: 5.9
import PackageDescription

// Both apps and their simulator tests link the same viewer implementation.
let package = Package(
    name: "AlreadyOnCore",
    platforms: [.iOS(.v17), .tvOS(.v17)],
    products: [.library(name: "AlreadyOnCore", targets: ["AlreadyOnCore"])],
    targets: [.target(name: "AlreadyOnCore", path: ".", sources: ["Playback", "Server"])]
)
