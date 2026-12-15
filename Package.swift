// swift-tools-version: 6.0
//
// Ядро Stead: чистая логика без UIKit, собирается и тестируется на Linux
// (`./scripts/test.sh`) и на iOS в составе приложения.
import PackageDescription

let package = Package(
    name: "Stead",
    platforms: [.iOS(.v18), .macOS(.v14)],
    products: [
        .library(name: "SteadCore", targets: ["SteadCore"]),
        .executable(name: "steadimagetool", targets: ["SteadImageTool"])
    ],
    targets: [
        // zlib напрямую: Swift-модуля для неё нет, подключаем через system library.
        .systemLibrary(name: "CZlib", path: "Sources/CZlib"),
        // lwext4 (ext4 rw для образа): C-таргет собирается SwiftPM напрямую.
        .target(
            name: "CLEXT4",
            path: "Sources/CLEXT4",
            publicHeadersPath: "include"
        ),
        .target(
            name: "SteadCore",
            dependencies: ["CZlib", "CLEXT4"],
            path: "Sources/SteadCore"
        ),
        .executableTarget(
            name: "SteadImageTool",
            dependencies: ["SteadCore"],
            path: "Sources/SteadImageTool"
        ),
        .testTarget(
            name: "SteadCoreTests",
            dependencies: ["SteadCore"],
            path: "Tests/SteadCoreTests"
        )
    ],
    swiftLanguageModes: [.v6]
)
