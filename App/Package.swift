// swift-tools-version: 6.0
//
// Манифест приложения в том виде, который ждёт xtool: библиотечный продукт
// с точкой входа `@main struct DoIApp: App`. xtool собирает из него .app.
// XcodeGen/xcodebuild тот же код собирает как application-таргет.
import PackageDescription

let package = Package(
    name: "DoIApp",
    platforms: [.iOS(.v18)],
    products: [
        .library(name: "DoIApp", targets: ["DoIApp"])
    ],
    dependencies: [
        .package(path: "..")
    ],
    targets: [
        // Шов к QEMU: C-интерфейс и заглушка, пока нет xcframework.
        .target(
            name: "QEMUShim",
            path: "Sources/QEMUShim"
        ),
        // zlib напрямую: libcompression отдавала 76 КБ из 2 ГБ и рапортовала
        // конец потока, поэтому распаковка идёт через проверенную zlib.
        .systemLibrary(
            name: "CZlib",
            path: "Sources/CZlib"
        ),
        .target(
            name: "DoIApp",
            dependencies: [
                "QEMUShim",
                "CZlib",
                .product(name: "DoICore", package: "DoI")
            ],
            path: "Sources/DoIApp"
        )
    ]
)
