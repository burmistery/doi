// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import XCTest
@testable import SteadCore

/// Ошибка запуска (`t_eedd7ab6`): карточка обязана назвать причину, а
/// контейнер при ошибке не удаляется никогда — лечение идёт «Пересоздать» или
/// «Сбросить состояние» и только по нажатию.
final class StartFailureTests: XCTestCase {
    private func service(
        ports: [String] = ["8080:80"],
        volumes: [String] = ["/data"],
        environment: [String: String] = ["TZ": "UTC", "A": "1"],
        options: ContainerOptions? = nil
    ) -> CatalogService {
        CatalogService(
            id: "custom-nginx-1",
            title: "nginx",
            summary: "веб-сервер",
            image: "nginx:alpine",
            category: .web,
            ports: ports,
            volumes: volumes,
            environment: environment,
            memoryLimitMB: 256,
            options: options
        )
    }

    private func dockerError(_ status: Int, _ message: String) -> DockerClientError {
        .unexpectedStatus(code: status, message: message)
    }

    // MARK: - Причина словами

    /// Занятый порт: демон отвечает 500 и сырым «port is already allocated».
    /// Человеку нужна именно эта причина, а не код ответа.
    func testPortBusyIsNamed() {
        let failure = StartFailureRules.classify(
            dockerError(500, #"{"message":"driver failed programming external connectivity: Bind for 0.0.0.0:8080 failed: port is already allocated"}"#)
        )
        XCTAssertEqual(failure.kind, .portBusy)
        XCTAssertEqual(failure.reason.key, "start.failure.reason.port.busy")
        XCTAssertFalse(failure.blamesEnvironment)
    }

    /// Порт, занятый на телефоне: QEMU-проброс отвечает «address already in use».
    func testHostPortBusyIsNamed() {
        let failure = StartFailureRules.classify(
            QEMULikeError("hostfwd: address already in use on 127.0.0.1:8080")
        )
        XCTAssertEqual(failure.kind, .portBusy)
        XCTAssertEqual(failure.reason.key, "start.failure.reason.port.busy")
    }

    /// Номер занятого порта достаётся из текста отказа: в `Bind for …:5230` он
    /// стоит после двоеточия. Без номера сообщение не может назвать держателя
    /// (`t_b2002cb4`).
    func testBusyPortNumberIsReadFromDockerText() {
        XCTAssertEqual(
            StartFailureRules.busyPort(
                in: dockerError(500, "Bind for 0.0.0.0:5230 failed: port is already allocated")
            ),
            5230
        )
    }

    /// Тот же номер — из текста QEMU про адрес на телефоне.
    func testBusyPortNumberIsReadFromHostfwdText() {
        XCTAssertEqual(
            StartFailureRules.busyPort(in: QEMULikeError("hostfwd: address already in use on 0.0.0.0:5230")),
            5230
        )
    }

    /// Отказ не о порте — номера нет: выдумывать его нельзя.
    func testBusyPortIsNilForOtherFailures() {
        XCTAssertNil(StartFailureRules.busyPort(in: QEMULikeError("no such image: nginx:latest")))
    }

    /// Битый образ: слои не распаковались.
    func testCorruptedImageIsNamed() {
        let failure = StartFailureRules.classify(dockerError(500, #"{"message":"failed to register layer: unexpected EOF"}"#))
        XCTAssertEqual(failure.kind, .imageCorrupted)
        XCTAssertEqual(failure.reason.key, "start.failure.reason.image.corrupted")
    }

    /// Образа нет в госте — это тоже про образ, и текст говорит «не скачался».
    func testMissingImageIsNamed() {
        let failure = StartFailureRules.classify(dockerError(404, #"{"message":"No such image: nginx:alpine"}"#))
        XCTAssertEqual(failure.kind, .imageCorrupted)
        XCTAssertEqual(failure.reason.key, "start.failure.reason.image.not.downloaded")
    }

    /// Docker не поднялся: текст обязан сказать, что дело не в контейнере.
    func testEnvironmentFailureSaysItIsNotTheContainer() {
        let timeout = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        let failure = StartFailureRules.classify(timeout)
        XCTAssertEqual(failure.kind, .environmentUnavailable)
        XCTAssertEqual(failure.reason.key, "start.failure.reason.environment")
        XCTAssertTrue(failure.blamesEnvironment)
        XCTAssertEqual(failure.advice.key, "start.failure.advice.environment", "совет говорит, что дело не в контейнере")
    }

    /// Ответ демона попадает в причину одной строкой, а код ответа, сырой
    /// JSON и журнал попытки остаются в «Подробностях».
    func testDaemonMessageGoesToReasonAndDetails() {
        let error = dockerError(500, #"{"message":"driver failed programming external connectivity"}"#)
        let failure = StartFailureRules.classify(error, log: ["11:20:01 создаю контейнер", "11:20:07 ошибка"])
        XCTAssertEqual(failure.kind, .other)
        XCTAssertEqual(failure.reason.key, "start.failure.reason.daemon")
        XCTAssertEqual(failure.reason.placeholders, ["driver failed programming external connectivity"])
        XCTAssertTrue(failure.details.contains("Docker ответил 500"))
        XCTAssertTrue(failure.details.contains("driver failed"))
        XCTAssertTrue(failure.details.contains("11:20:07"), "журнал попытки обязан попасть в «Подробности»")
    }

    /// Текст причины — одна человеческая строка: переводы строк и лишние
    /// пробелы схлопываются, длинный ответ обрезается.
    func testDaemonMessageIsOneLine() {
        let error = dockerError(500, "{\"message\":\"layer import failed\\n  disk full  \\n retry later\"}")
        let failure = StartFailureRules.classify(error)
        XCTAssertEqual(failure.reason.key, "start.failure.reason.daemon")
        let line = failure.reason.placeholders.first ?? ""
        XCTAssertFalse(line.contains("\n"))
        XCTAssertEqual(line, "layer import failed disk full retry later")
    }

    /// Текстовый ответ без JSON тоже читается словами.
    func testPlainDaemonTextIsUsedWithoutPrefix() {
        let error = DockerClientError.unexpectedStatus(code: 500, message: "Error response from daemon: container create failed")
        XCTAssertEqual(
            StartFailureRules.daemonMessage(from: error),
            "container create failed"
        )
    }

    /// Отказ на общую ошибку всё равно даёт причину, а не пустую строку.
    func testUnknownFailureStillHasReason() {
        let failure = StartFailureRules.classify(QEMULikeError("что-то пошло не так"))
        XCTAssertEqual(failure.kind, .other)
        let catalog = StringsCatalog.bundled()
        XCTAssertNotNil(catalog.entries[failure.reason.key], "причина есть в каталоге")
        XCTAssertNotNil(catalog.entries[failure.advice.key], "совет есть в каталоге")
    }

    // MARK: - Не удалять при ошибке

    /// Главное правило карточки: ошибка запуска не убирает контейнер.
    /// Проверяется для всех родов ошибки, чтобы будущая правка не начала
    /// «лечить» удалением.
    func testFailureNeverRemovesContainerAutomatically() {
        for kind in StartFailure.Kind.allCases {
            let failure = StartFailure(kind: kind, reason: .text("start.failure.reason.details"), advice: .text("start.failure.advice.other"), details: "d")
            XCTAssertFalse(
                StartRecovery.removesContainerAutomatically(after: failure),
                "род ошибки \(kind) не должен удалять контейнер"
            )
            XCTAssertEqual(StartRecovery.automaticSteps(after: failure), [], "род ошибки \(kind): сами ничего не делаем")
        }
    }

    /// Ни один план лечения по ошибке не начинается с удаления без нажатия:
    /// удаление есть только в плане явного действия.
    func testOnlyExplicitActionsCanRemove() {
        for remnant in [ContainerRemnant.running, .stopped, .removing, .absent] {
            XCTAssertEqual(StartRecovery.steps(for: .resetState, remnant: remnant), [.startExisting])
            XCTAssertFalse(
                StartRecovery.steps(for: .resetState, remnant: remnant).contains(.removeRemnant),
                "сброс состояния не убирает контейнер"
            )
        }
    }

    // MARK: - Пересоздание сохраняет конфиг

    func testRecreateKeepsTheSameConfig() {
        let config = ContainerConfig(service: service())
        let plan = StartRecovery.plan(for: .recreate, config: config, remnant: .running)
        XCTAssertEqual(plan.config, config)
        XCTAssertEqual(plan.config.image, "nginx:alpine")
        XCTAssertEqual(plan.config.ports, ["8080:80"])
        XCTAssertEqual(plan.config.volumes, ["/data"])
        XCTAssertEqual(plan.config.environment, ["TZ": "UTC", "A": "1"])
        XCTAssertEqual(plan.config.memoryMB, 256)
        XCTAssertEqual(plan.config.fingerprint, config.fingerprint)
    }

    /// Отпечаток не зависит от порядка ключей env: иначе пересоздание
    /// «замечало» бы изменение настроек там, где его нет.
    func testConfigFingerprintIgnoresDictionaryOrder() {
        let first = ContainerConfig(service: service(environment: ["A": "1", "TZ": "UTC"]))
        let second = ContainerConfig(service: service(environment: ["TZ": "UTC", "A": "1"]))
        XCTAssertEqual(first.fingerprint, second.fingerprint)
    }

    /// Конфиг с другим образом — другой отпечаток: пересоздание не должно
    /// молча подменять образ.
    func testConfigFingerprintChangesWithImage() {
        var changed = ContainerConfig(service: service())
        changed.image = "nginx:1.27"
        XCTAssertNotEqual(changed.fingerprint, ContainerConfig(service: service()).fingerprint)
    }

    /// Расширенные параметры — часть конфига: «Пересоздать» обязано сохранить
    /// DNS, лимиты и capabilities, а их изменение — изменить отпечаток.
    func testRecreateKeepsExtendedOptions() {
        var options = ContainerOptions()
        options.dns = ["1.1.1.1"]
        options.cpus = "0.5"
        let config = ContainerConfig(service: service(options: options))
        XCTAssertEqual(config.options, options, "параметры обязаны дойти до нового контейнера")
        XCTAssertNotEqual(
            config.fingerprint,
            ContainerConfig(service: service()).fingerprint,
            "заданный DNS должен попадать в отпечаток"
        )
    }

    // MARK: - Идемпотентность

    /// Первое нажатие «Пересоздать» и повторное дают один и тот же последний
    /// шаг и тот же конфиг: повтор не ломает сервис.
    func testRecreatePlanIsIdempotent() {
        let config = ContainerConfig(service: service())
        let first = StartRecovery.plan(for: .recreate, config: config, remnant: .running)
        let second = StartRecovery.plan(for: .recreate, config: config, remnant: .running)
        XCTAssertEqual(first, second)
        XCTAssertEqual(first.steps.last, .createContainer)
    }

    /// Остаток уже убран (прошлая попытка дошла до удаления) — план короче, но
    /// заканчивается тем же созданием. Повторное нажатие продолжает, а не
    /// падает на «контейнера нет».
    func testRecreateConvergesFromEveryRemnant() {
        let config = ContainerConfig(service: service())
        for remnant in [ContainerRemnant.running, .stopped, .removing, .absent] {
            let plan = StartRecovery.plan(for: .recreate, config: config, remnant: remnant)
            XCTAssertEqual(plan.steps.last, .createContainer, "остаток \(remnant)")
            XCTAssertEqual(plan.steps.filter { $0 == .createContainer }.count, 1, "создание ровно одно")
            XCTAssertEqual(plan.config, config)
        }
    }

    /// Застрявший демон (409 «removal in progress») не требует остановки:
    /// сначала убираем, потом создаём.
    func testRemovingRemnantSkipsStop() {
        let plan = StartRecovery.plan(
            for: .recreate,
            config: ContainerConfig(service: service()),
            remnant: .removing
        )
        XCTAssertEqual(plan.steps, [.removeRemnant, .createContainer])
    }

    /// Удаление из меню — обычное действие: останавливает и убирает, но нового
    /// контейнера не создаёт.
    func testDeletePlanDoesNotCreate() {
        let plan = StartRecovery.plan(
            for: .delete,
            config: ContainerConfig(service: service()),
            remnant: .running
        )
        XCTAssertEqual(plan.steps, [.stopRemnant, .removeRemnant])
        XCTAssertFalse(plan.steps.contains(.createContainer))
    }

    /// Остаток после каждого шага: повторное нажатие посреди лечения не
    /// начинает всё заново.
    func testRemainingStepsAfterPartialProgress() {
        let plan = StartRecovery.plan(
            for: .recreate,
            config: ContainerConfig(service: service()),
            remnant: .running
        )
        XCTAssertEqual(plan.remaining(after: .stopRemnant), [.removeRemnant, .createContainer])
        XCTAssertEqual(plan.remaining(after: .removeRemnant), [.createContainer])
        XCTAssertEqual(plan.remaining(after: .createContainer), [])
    }
}

/// Ошибка «как от хоста среды»: текст без домена `NSURLError`, как у
/// `HostError.startFailed`.
private struct QEMULikeError: Error, CustomStringConvertible {
    let text: String
    init(_ text: String) { self.text = text }
    var description: String { text }
}
