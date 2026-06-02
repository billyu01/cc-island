// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "cc-island",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "cc-island", targets: ["cc-island"])
    ],
    targets: [
        .executableTarget(
            name: "cc-island",
            path: "Sources/cc-island"
        )
    ]
)
