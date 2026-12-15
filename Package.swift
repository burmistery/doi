// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    // Имя пакета — по каталогу: SwiftPM считает идентичность по имени папки,
    // а продукт и приложение называются Stead.
    name: "Stead",
    platforms: [.macOS(.v14), .iOS(.v18)],
    products: [
        .library(name: "SteadCore", targets: ["SteadCore"]),
        .executable(name: "stead-ext4apply", targets: ["SteadExt4Apply"])
    ],
    targets: [
        // Правила и модели: только Foundation, собирается и тестируется где угодно.
        .target(
            name: "SteadCore",
            dependencies: ["CISO", "CLEXT4"],
            // Строки интерфейса лежат рядом с каталогом сервисов и едут вместе с
            // ядром: и приложение, и тесты читают один и тот же файл.
            resources: [.copy("Resources/catalog.yaml"), .copy("Resources/Localization")]
        ),
        .target(
            name: "CISO",
            path: "Sources/CISO",
            publicHeadersPath: "."
        ),
        // lwext4 (ext4 rw для образа): C-таргет собирается SwiftPM напрямую,
        // cmake/Makefile не используются. Конфиг — include/generated/ext4_config.h.
        .target(
            name: "CLEXT4",
            path: "Sources/CLEXT4",
            publicHeadersPath: "include"
        ),
        // CLI iPhone-стороны: дозапись OCI-слоёв в ext4-образ vdb по карте снапшотов.
        .target(
            name: "SteadExt4ApplyKit",
            dependencies: ["SteadCore"]
        ),
        .executableTarget(
            name: "SteadExt4Apply",
            dependencies: ["SteadExt4ApplyKit"]
        ),
        .testTarget(
            name: "SteadCoreTests",
            dependencies: ["SteadCore"]
        ),
        .testTarget(
            name: "SteadExt4ApplyKitTests",
            dependencies: ["SteadExt4ApplyKit", "SteadCore"]
        )
    ]
)