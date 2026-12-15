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
            dependencies: ["CISO"],
            // Строки интерфейса лежат рядом с каталогом сервисов и едут вместе с
            // ядром: и приложение, и тесты читают один и тот же файл.
            resources: [.copy("Resources/catalog.yaml"), .copy("Resources/Localization")]
        ),
        .target(
            name: "CISO",
            path: "Sources/CISO",
            publicHeadersPath: "."
        ),
        .testTarget(
            name: "SteadCoreTests",
            dependencies: ["SteadCore"]
        )
    ]
)