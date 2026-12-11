// swift-tools-version: 6.0
//
// Манифест приложения: сборка iOS-таргета из SwiftPM (xtool на Linux,
// XcodeGen/Xcode на macOS). Ядро берётся из пакета уровнем выше и тестируется
// отдельно, поэтому здесь только исполняемый таргет и C-шов к движку.
import PackageDescription

let package = Package(
    name: "DoIApp",
    platforms: [.iOS(.v18)],
    dependencies: [
        .package(path: "..")
    ],
    targets: [
        // Шов к QEMU: C-интерфейс и заглушка, пока нет xcframework.
        .target(
            name: "QEMUShim",
            path: "Sources/QEMUShim"
        ),
        .executableTarget(
            name: "DoIApp",
            dependencies: [
                "QEMUShim",
                .product(name: "DoICore", package: "DoI")
            ],
            path: "Sources/DoIApp"
        )
    ]
)
