// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    // Имя пакета — по каталогу: SwiftPM считает идентичность по имени папки,
    // а продукт и приложение называются Stead.
    name: "Stead",
    platforms: [.macOS(.v14), .iOS(.v18)],
    products: [
        .library(name: "SteadCore", targets: ["SteadCore"])
    ],
    targets: [
        // Правила и модели: только Foundation, собирается и тестируется где угодно.
        .target(
            name: "SteadCore",
            resources: [.copy("Resources/catalog.yaml")]
        ),
        .testTarget(
            name: "SteadCoreTests",
            dependencies: ["SteadCore"]
        )
    ]
)