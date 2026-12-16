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
        .target(
            name: "CSHA256",
            path: "Sources/CSHA256",
            publicHeadersPath: "include",
            cSettings: [.unsafeFlags(["-O2"])]
        ),
        // lwext4 (ext4 rw для образа): C-таргет собирается SwiftPM напрямую.
        .target(
            name: "CLEXT4",
            path: "Sources/CLEXT4",
            publicHeadersPath: "include",
            // lwext4 — вендорный 32-битный код: на arm64 clang ругается на
            // неявные сужения size_t/long → uint32_t. Поведение от этого не
            // меняется, поэтому для библиотеки предупреждение отключаем.
            cSettings: [.unsafeFlags(["-Wno-shorten-64-to-32"])]
        ),
        .target(
            name: "SteadCore",
            dependencies: ["CZlib", "CSHA256", "CLEXT4"],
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
