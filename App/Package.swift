// swift-tools-version: 6.0
//
// Манифест приложения в том виде, который ждёт xtool: библиотечный продукт
// с точкой входа `@main struct SteadApp: App`. xtool собирает из него .app.
// XcodeGen/xcodebuild тот же код собирает как application-таргет.
// Шов к QEMU и прочие инструменты теперь живут в отдельных пакетах (QEMUKit и др.);
// их локальные копии в .packages/ кладёт ./scripts/fetch-packages.sh.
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
        .package(path: ".."),
        .package(path: "../.packages/QEMUKit"),
        .package(path: "../.packages/Ext4Kit"),
        .package(path: "../.packages/OCIKit"),
        .package(path: "../.packages/DockerAPIKit"),
        .package(path: "../.packages/DockerStoreKit"),
        .package(path: "../.packages/CodecKit")
    ],
    targets: [
        .target(
            name: "Stead",
            dependencies: [
                .product(name: "SteadCore", package: "Stead"),
                .product(name: "QEMUKit", package: "QEMUKit"),
                .product(name: "Ext4Kit", package: "Ext4Kit"),
                .product(name: "OCIKit", package: "OCIKit"),
                .product(name: "DockerAPIKit", package: "DockerAPIKit"),
                .product(name: "DockerStoreKit", package: "DockerStoreKit"),
                .product(name: "CodecKit", package: "CodecKit")
            ],
            path: "Sources/Stead"
        )
    ]
)
