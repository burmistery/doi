// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

final class ServiceDraftTests: XCTestCase {
    func testMinimalDraftUsesImageAsTitle() throws {
        let service = try ServiceDraft(image: "nginx:alpine").makeService(id: "custom-1")
        XCTAssertEqual(service.title, "nginx")
        XCTAssertEqual(service.image, "nginx:alpine")
        XCTAssertEqual(service.imageReference, "nginx:alpine")
        XCTAssertEqual(service.origin, .custom)
        XCTAssertEqual(service.ports, [])
        XCTAssertEqual(service.memoryLimitMB, 256)
    }

    func testRegistryPrefixIsApplied() throws {
        let service = try ServiceDraft(image: "nginx:alpine", registry: "mirror.gcr.io")
            .makeService(id: "custom-2")
        XCTAssertEqual(service.imageReference, "mirror.gcr.io/nginx:alpine")
    }

    func testEmptyImageFails() {
        XCTAssertThrowsError(try ServiceDraft(image: "   ").makeService(id: "x")) { error in
            XCTAssertEqual(error as? ServiceDraftError, .emptyImage)
        }
    }

    func testPortsAreValidated() throws {
        let service = try ServiceDraft(image: "nginx", ports: ["8082:80", "  ", "9000:9000"])
            .makeService(id: "x")
        XCTAssertEqual(service.ports, ["8082:80", "9000:9000"])

        XCTAssertThrowsError(try ServiceDraft(image: "nginx", ports: ["8080-8090:80"]).makeService(id: "x"))
        XCTAssertThrowsError(try ServiceDraft(image: "nginx", ports: ["abc:80"]).makeService(id: "x"))
    }

    func testVolumesAreValidated() throws {
        let service = try ServiceDraft(image: "nginx", volumes: ["data:/usr/share/nginx/html"])
            .makeService(id: "x")
        XCTAssertEqual(service.volumes, ["data:/usr/share/nginx/html"])

        XCTAssertThrowsError(try ServiceDraft(image: "nginx", volumes: ["/data"]).makeService(id: "x"))
        XCTAssertThrowsError(try ServiceDraft(image: "nginx", volumes: [":/data"]).makeService(id: "x"))
    }

    func testEnvironmentIsParsed() throws {
        let service = try ServiceDraft(image: "nginx", environment: ["TZ=Europe/Moscow", "EMPTY="])
            .makeService(id: "x")
        XCTAssertEqual(service.environment["TZ"], "Europe/Moscow")
        XCTAssertEqual(service.environment["EMPTY"], "")

        XCTAssertThrowsError(try ServiceDraft(image: "nginx", environment: ["NOEQUALS"]).makeService(id: "x"))
    }

    func testShellCharactersAreTakenLiterally() throws {
        // Docker получает значения массивом строк и ничего не подставляет:
        // `$(whoami)` в переменной — это просто текст, а не команда.
        let service = try ServiceDraft(
            image: "nginx",
            ports: ["8082:80"],
            environment: ["PASSWORD=$(whoami)", "QUOTED=`date`"]
        ).makeService(id: "x")
        XCTAssertEqual(service.environment["PASSWORD"], "$(whoami)")
        XCTAssertEqual(service.environment["QUOTED"], "`date`")
    }

    func testContainerNameIsTakenAsIs() throws {
        let service = try ServiceDraft(image: "nginx:alpine", displayName: " my-nginx ")
            .makeService(id: "custom-1")
        XCTAssertEqual(service.resolvedDisplayName, "my-nginx")
        // Docker-имя выдаётся отдельно: четыре знака id, имя пользователя в нём
        // только основа.
        XCTAssertEqual(service.resolvedName, "my-nginx-1")
    }

    func testDefaultContainerNameIsReadable() throws {
        let service = try ServiceDraft(image: "nginx:alpine").makeService(id: "custom-7d2addb4")
        // Четыре знака, а не шесть: короткий id один на весь проект (`ShortID`).
        XCTAssertEqual(service.resolvedName, "nginx-7d2a")
        XCTAssertEqual(service.resolvedName.count, "nginx-7d2a".count)
        XCTAssertFalse(service.resolvedName.hasPrefix("stead-"))
    }

    func testDisplayNameIsFreeFormButDockerNameStaysValid() throws {
        // Пользовательское имя — подпись на экране: кириллица и пробелы можно.
        let ru = try ServiceDraft(image: "nginx", displayName: "Мой Nginx").makeService(id: "custom-7d2addb4")
        XCTAssertEqual(ru.resolvedDisplayName, "Мой Nginx")
        // В docker уходит только имя из допустимых символов.
        XCTAssertEqual(ru.resolvedName, "nginx-7d2a")
        XCTAssertTrue(ServiceDraft.isValidName(ru.resolvedName))

        // Отказ остаётся один — имя, которое не влезет: длиннее 64 символов.
        let long = String(repeating: "я", count: CatalogService.maxDisplayNameLength + 1)
        XCTAssertThrowsError(try ServiceDraft(image: "nginx", displayName: long).makeService(id: "x")) { error in
            XCTAssertEqual(error as? ServiceDraftError, .displayNameTooLong(long.count))
        }
    }

    func testTitleFromImageWithRegistryAndPort() {
        XCTAssertEqual(ServiceDraft.title(from: "ghcr.io/org/app:1.2"), "app")
        XCTAssertEqual(ServiceDraft.title(from: "redis"), "redis")
        XCTAssertEqual(ServiceDraft.title(from: "registry:5000/app"), "app")
    }

    // MARK: - Архитектура образа

    func testDraftWithAMD64ImageIsRejectedBeforeDownload() {
        let draft = ServiceDraft(image: "hello-world:latest")
        let platforms = ImagePlatformInfo(variants: ["linux/amd64"])

        XCTAssertThrowsError(try draft.verifyArchitecture(platforms)) { error in
            guard case .unsupportedArchitecture(let image, let architecture)? = error as? ServiceDraftError else {
                return XCTFail("ожидали отказ по архитектуре, пришло: \(error)")
            }
            XCTAssertEqual(image, "hello-world:latest")
            XCTAssertEqual(architecture, "amd64")
            // Текст для человека: образ, архитектура, что делать. Без сырого
            // Docker и без «no matching manifest».
            let text = "\(error)"
            XCTAssertTrue(text.contains("hello-world:latest"), text)
            XCTAssertTrue(text.contains("amd64"), text)
            XCTAssertTrue(text.contains("arm64"), text)
            XCTAssertFalse(text.lowercased().contains("manifest"), text)
        }
    }

    func testDraftWithARM64ImagePasses() {
        let draft = ServiceDraft(image: "nginx:alpine")
        XCTAssertNoThrow(try draft.verifyArchitecture(ImagePlatformInfo(variants: ["linux/arm64"])))
        // Список вариантов: docker возьмёт arm64-сборку, отказывать не за что.
        XCTAssertNoThrow(
            try draft.verifyArchitecture(ImagePlatformInfo(variants: ["linux/amd64", "linux/arm64"]))
        )
        // Реестр промолчал — не повод запрещать скачивание.
        XCTAssertNoThrow(try draft.verifyArchitecture(ImagePlatformInfo(variants: [])))
    }

    func testPlatformForAnotherOSIsRejected() {
        let draft = ServiceDraft(image: "app:1.0")
        XCTAssertThrowsError(try draft.verifyArchitecture(ImagePlatformInfo(os: "windows", architecture: "arm64")))
    }

    func testPlatformParsesRegistryAnswer() throws {
        let distribution = """
        {
          "Descriptor": {"mediaType": "application/vnd.docker.distribution.manifest.list.v2+json",
                         "platform": {"architecture": "unknown", "os": "unknown"}},
          "Platforms": [{"architecture": "amd64", "os": "linux", "features": []},
                        {"architecture": "arm64", "os": "linux", "variant": "v8"}]
        }
        """
        let info = try XCTUnwrap(ImagePlatformInfo.parse(Data(distribution.utf8)))
        XCTAssertEqual(info.variants, ["linux/amd64", "linux/arm64"])
        XCTAssertEqual(info.runsOnPhone, true)

        let single = try XCTUnwrap(
            ImagePlatformInfo.parse(Data(#"{"Architecture":"amd64","Os":"linux"}"#.utf8))
        )
        XCTAssertEqual(single.runsOnPhone, false)
        XCTAssertEqual(single.foreignArchitecture, "amd64")

        let manifestList = try XCTUnwrap(
            ImagePlatformInfo.parse(Data(#"{"manifests":[{"platform":{"architecture":"arm","os":"linux"}}]}"#.utf8))
        )
        XCTAssertEqual(manifestList.foreignArchitecture, "arm")
    }

    func testPlatformIgnoresAnswersWithoutArchitecture() {
        // Только служебные записи аттестаций — это не архитектура образа.
        XCTAssertNil(
            ImagePlatformInfo.parse(Data(#"{"Platforms":[{"architecture":"unknown","os":"unknown"}]}"#.utf8))
        )
        XCTAssertNil(ImagePlatformInfo.parse(Data("не json".utf8)))
        XCTAssertNil(ImagePlatformInfo.parse(Data(#"{"Descriptor":{"digest":"sha256:abc"}}"#.utf8)))
    }

    // MARK: - Расширенные параметры

    func testOptionsReachTheService() throws {
        let service = try ServiceDraft(
            image: "nginx",
            options: ContainerOptions(hostname: "web.local", dns: ["1.1.1.1"], cpus: "0.5")
        ).makeService(id: "x")

        XCTAssertEqual(service.options?.hostname, "web.local")
        XCTAssertEqual(service.options?.dns, ["1.1.1.1"])
        XCTAssertEqual(service.options?.cpus, "0.5")
    }

    func testEmptyOptionsAreNotStored() throws {
        // Пустая форма параметров не должна оставлять в записи пустой объект.
        let service = try ServiceDraft(image: "nginx", options: ContainerOptions()).makeService(id: "x")
        XCTAssertNil(service.options)
    }

    func testBadOptionNamesTheParameter() {
        let draft = ServiceDraft(image: "nginx", options: ContainerOptions(dns: ["не-адрес"]))
        XCTAssertThrowsError(try draft.makeService(id: "x")) { error in
            guard case .badOption(let option, let reason)? = error as? ServiceDraftError else {
                return XCTFail("ожидали отказ по параметру, пришло: \(error)")
            }
            // Имя параметра и причина (вместе со значением) — ключи каталога:
            // текст выберет приложение.
            XCTAssertEqual(option.key, "container.param.dns.title")
            XCTAssertEqual(reason.key, "container.option.error.value")
            XCTAssertEqual(reason.values.first, .text("не-адрес"))
        }
    }

    /// Отказ параметра приходит формой сообщения: его можно показать на языке
    /// приложения, а не только по-русски, как остальные отказы формы.
    func testBadOptionHasAMessageForTheScreen() {
        let draft = ServiceDraft(image: "nginx", options: ContainerOptions(dns: ["не-адрес"]))
        XCTAssertThrowsError(try draft.makeService(id: "x")) { error in
            guard let message = (error as? ServiceDraftError)?.message else {
                return XCTFail("у отказа параметра нет сообщения: \(error)")
            }
            XCTAssertEqual(message.key, "service.draft.badOption")
            // Параметр и причина (со значением) — вложенные сообщения.
            XCTAssertEqual(message.values.count, 2)
            guard case .message(let option)? = message.values.first,
                  case .message(let detail)? = message.values.last else {
                return XCTFail("ожидали вложенные сообщения: \(message.values)")
            }
            XCTAssertEqual(option.key, "container.param.dns.title")
            XCTAssertEqual(detail.key, "container.option.error.value")
        }
    }

    /// «Запускать сразу» убрано из формы вместе с полем модели: контейнер
    /// создаётся остановленным, а запуск — отдельное действие.
    func testDraftHasNoStartAfterCreateField() throws {
        let service = try ServiceDraft(image: "nginx").makeService(id: "x")
        let json = try JSONEncoder().encode(service)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: json) as? [String: Any])
        XCTAssertNil(object["startAfterCreate"])
    }
}
