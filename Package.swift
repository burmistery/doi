// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "DoI",
    platforms: [.macOS(.v14), .iOS(.v18)],
    products: [
        .library(name: "DoICore", targets: ["DoICore"])
    ],
    targets: [
        // Правила и модели: только Foundation, собирается и тестируется где угодно.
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