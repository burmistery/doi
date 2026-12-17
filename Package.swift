// swift-tools-version: 6.0
//
// Ядро Stead: чистая логика без UIKit, собирается и тестируется на Linux
// (`./scripts/test.sh`) и на iOS в составе приложения.
// Проверенные инструменты вынесены в отдельные универсальные пакеты:
// CodecKit (SHA-256/zlib), Ext4Kit (ext4-образ), OCIKit (OCI-слои/реестр),
// DockerAPIKit (Docker Engine API), BoltKit (хранилище в формате bbolt), DockerStoreKit (файлы Docker в ext4-образе),
// QEMUKit (обвязка QEMU-движка). Здесь только вызовы, без реализации.
// Пакеты лежат отдельными git-репозиториями (github.com/burmistery/<Name>),
// их копии для сборки кладёт ./scripts/fetch-packages.sh в .packages/.
import PackageDescription

let package = Package(
    name: "Stead",
    platforms: [.iOS(.v18), .macOS(.v14)],
    products: [
        .library(name: "SteadCore", targets: ["SteadCore"]),
        .executable(name: "steadimagetool", targets: ["SteadImageTool"])
    ],
    dependencies: [
        .package(path: ".packages/CodecKit"),
        .package(path: ".packages/Ext4Kit"),
        .package(path: ".packages/OCIKit"),
        .package(path: ".packages/DockerAPIKit"),
        .package(path: ".packages/BoltKit"),
        .package(path: ".packages/DockerStoreKit"),
        .package(path: ".packages/QEMUKit")
    ],
    targets: [
        .target(
            name: "SteadCore",
            dependencies: [
                .product(name: "CodecKit", package: "CodecKit"),
                .product(name: "CZlib", package: "CodecKit"),
                .product(name: "Ext4Kit", package: "Ext4Kit"),
                .product(name: "OCIKit", package: "OCIKit"),
                .product(name: "DockerAPIKit", package: "DockerAPIKit"),
                .product(name: "BoltKit", package: "BoltKit"),
                .product(name: "DockerStoreKit", package: "DockerStoreKit"),
                .product(name: "QEMUKit", package: "QEMUKit")
            ],
            path: "Sources/SteadCore"
        ),
        .executableTarget(
            name: "SteadImageTool",
            dependencies: [
                "SteadCore",
                .product(name: "CodecKit", package: "CodecKit"),
                .product(name: "Ext4Kit", package: "Ext4Kit"),
                .product(name: "OCIKit", package: "OCIKit"),
                .product(name: "DockerStoreKit", package: "DockerStoreKit")
            ],
            path: "Sources/SteadImageTool"
        ),
        .testTarget(
            name: "SteadCoreTests",
            dependencies: [
                "SteadCore",
                .product(name: "CodecKit", package: "CodecKit"),
                .product(name: "Ext4Kit", package: "Ext4Kit"),
                .product(name: "OCIKit", package: "OCIKit"),
                .product(name: "DockerAPIKit", package: "DockerAPIKit"),
                .product(name: "BoltKit", package: "BoltKit"),
                .product(name: "DockerStoreKit", package: "DockerStoreKit"),
                .product(name: "QEMUKit", package: "QEMUKit")
            ],
            path: "Tests/SteadCoreTests"
        )
    ],
    swiftLanguageModes: [.v6]
)
