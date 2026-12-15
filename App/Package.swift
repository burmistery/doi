// swift-tools-version: 6.0
//
// Манифест приложения в том виде, который ждёт xtool: библиотечный продукт
// с точкой входа `@main struct SteadApp: App`. xtool собирает из него .app.
// XcodeGen/xcodebuild тот же код собирает как application-таргет.
import PackageDescription

let package = Package(
    // Имя пакета совпадает с каталогом App: SwiftPM сверяет его с именем
    // папки. Приложение называется Stead — это имя продукта.
    name: "App",
    platforms: [.iOS(.v18)],
    products: [
        .library(name: "Stead", targets: ["Stead"])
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
        // CZlib объявлен в корневом пакете (SteadCore) — дублировать нельзя,
        // SwiftPM не допускает одинаковых имён таргетов в графе пакетов.
        .target(
            name: "Stead",
            dependencies: [
                "QEMUShim",
                .product(name: "SteadCore", package: "Stead")
            ],
            path: "Sources/Stead"
        )
    ]
)
