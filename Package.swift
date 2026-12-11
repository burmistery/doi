// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DoI",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "DoICore", targets: ["DoICore"])
    ],
    targets: [
        .target(
            name: "DoICore",
            resources: [.copy("Resources/catalog.yaml")]
        ),
        .testTarget(
            name: "DoICoreTests",
            dependencies: ["DoICore"]
        )
    ]
)
