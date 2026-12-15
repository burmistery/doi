// swift-tools-version: 6.0
//
// Ядро Stead: чистая логика без UIKit, собирается и тестируется на Linux
// (`./scripts/test.sh`) и на iOS в составе приложения.
import PackageDescription

let package = Package(
    name: "Stead",
    platforms: [.iOS(.v18), .macOS(.v14)],
    products: [
        .library(name: "SteadCore", targets: ["SteadCore"])
    ],
    targets: [
        // zlib напрямую: Swift-модуля для неё нет, подключаем через system library.
        .systemLibrary(name: "CZlib", path: "Sources/CZlib"),
        .target(
            name: "SteadCore",
            dependencies: ["CZlib"],
            path: "Sources/SteadCore"
        ),
        .testTarget(
            name: "SteadCoreTests",
            dependencies: ["SteadCore"],
            path: "Tests/SteadCoreTests"
        )
    ],
    swiftLanguageModes: [.v6]
)
