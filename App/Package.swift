// swift-tools-version: 6.0
//
// Манифест приложения для xtool: сборка iOS-таргета из SwiftPM на Linux.
// Ядро (DoICore) берётся из пакета уровнем выше и тестируется отдельно,
// поэтому здесь только исполняемый таргет и никаких тестов.
import PackageDescription

let package = Package(
    name: "DoIApp",
    platforms: [.iOS(.v18)],
    dependencies: [
        .package(path: "..")
    ],
    targets: [
        .executableTarget(
            name: "DoIApp",
            dependencies: [.product(name: "DoICore", package: "DoI")],
            path: "Sources/DoIApp"
        )
    ]
)
