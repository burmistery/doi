// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import SteadCore

/// The seam between the UI and the virtual machine.
///
/// The real implementation lives in `QEMUEngineHost` and binds to the embedded
/// QEMU build; previews and unit tests use ``StubEngineHost``. Everything the UI
/// needs — start, stop, restart with new resources, container operations — goes
/// through this protocol so the rest of the app stays testable on a Mac or on
/// Linux without a device.
protocol EngineHosting: Sendable {
    /// Поднимает среду. `restoreFrom` — файл состояния, из которого надо
    /// продолжить работу вместо загрузки с нуля; `nil` — обычная загрузка.
    ///
    /// Восстановление и загрузка — разные пути, и вызывающий обязан сказать,
    /// какой из них нужен: решает это `SnapshotPolicy`, а не движок.
    func start(budget: SectionBudget, cpus: Int, restoreFrom stateURL: URL?) async throws
    /// Снимает паузу, в которой гость приходит из снимка, и подтверждает, что он
    /// идёт (`query-status` → `running`).
    ///
    /// Обязателен сразу после `start(restoreFrom:)`: `-incoming` поднимает
    /// машину в том состоянии, в каком её сняли, а снимок снимается с паузы —
    /// без явного `cont` гость стоит, и `dockerd` не ответит никогда.
    func resumeAfterRestore() async throws -> RestoreResumeReport
    /// Снимает состояние машины в файл. Следующий запуск приложения продолжит
    /// с этого места: контейнеры и списки на месте, загрузки с нуля нет.
    func saveState(to url: URL) async throws
    /// Что движок умеет с состоянием машины — по факту, а не по замыслу.
    /// По этому диагноз отвечает «почему не восстановилось», не догадываясь,
    /// какой формат дисков и есть ли путь загрузки состояния.
    var snapshotCapability: SnapshotCapability { get }
    func stop() async throws
    /// Ставит гостя на паузу: VCPU стоят, память и контейнеры живы.
    /// Приложение уходит в фон — иначе эмулятор жжёт CPU, телефон троттлит,
    /// а сторож сцен iOS убивает приложение за неотрисованный кадр.
    func pause() async throws
    /// Снимает паузу: возврат из фона не требует холодной загрузки.
    func resume() async throws
    /// Перезагружает гостя, не пересоздавая движок (QMP `system_reset`).
    /// Путь «Перезапустить среду», пока процесс движка жив.
    func reset() async throws
    func containers() async throws -> [ContainerSummary]

    /// Создаёт и запускает контейнер из каталога. Возвращает его id.
    func startService(
        image: String,
        name: String,
        ports: [PortMapping],
        volumes: [String],
        environment: [String: String],
        memoryMB: Int,
        serviceID: String,
        imagePresent: Bool,
        replaceContainerID: String?,
        groupNetwork: String?,
        options: ContainerOptions?
    ) async throws -> String

    /// Создаёт сеть группы, если её ещё нет. Идемпотентно: вызывается при
    /// готовности движка и перед созданием контейнера — так контейнер не может
    /// попасть в несуществующую сеть.
    func prepareNetwork(name: String) async throws

    /// Удаляет сеть группы, когда в ней не осталось участников. Отказ не
    /// ошибка: сеть доудалится при следующей уборке.
    func removeNetwork(name: String) async throws

    /// Пробрасывает порт гостя в loopback приложения: `127.0.0.1:localPort`.
    func publish(localPort: Int, guestPort: Int) async throws

    /// Снимает проброс порта с телефона.
    ///
    /// Без этого удалённый контейнер продолжает держать номер: слушает его
    /// QEMU, а не Docker, и новый сервис на тот же порт получает «порт занят»
    /// (`t_b2002cb4`).
    func unpublish(localPort: Int) async throws

    /// Останавливает и удаляет контейнер вместе с его томами.
    func removeService(containerID: String, dropVolumes: Bool) async throws

    /// Останавливает контейнер, не удаляя его: данные и анонимные тома остаются.
    /// `graceSeconds` — сколько ждать после SIGTERM, прежде чем добить SIGKILL.
    func stopOnly(containerID: String, graceSeconds: Int) async throws
    /// Посылает стоп-сигнал (`SIGTERM` по умолчанию), не добивая контейнер.
    /// Мягкая ступень одной кнопки: дальше ждём и предлагаем принудительную.
    func signal(containerID: String, signal: String) async throws
    /// Убивает контейнер сразу.
    func kill(containerID: String) async throws
    /// Удаляет контейнер даже убитым: `docker rm -f`, без предварительной
    /// остановки и без повторов. Шаг эскалации принудительной остановки.
    func removeContainerForced(containerID: String) async throws
    /// Работает ли контейнер. `false` — его нет или он стоит: для остановки это
    /// одно и то же. Вызов ограничен сроком: по нему ждут кнопку и карточку.
    func isContainerRunning(containerID: String) async throws -> Bool
    /// Отвечает ли демон вообще (`GET /_ping`). Молчащий демон — это отказ
    /// среды, а не контейнера: лечится перезапуском движка.
    func pingDaemon() async throws

    /// Запускает уже существующий контейнер, без пересоздания.
    func startExisting(containerID: String) async throws

    /// Логи контейнера (stdout+stderr, последние `tail` строк).
    func logs(containerID: String, tail: Int) async throws -> String

    /// Установленные образы: что уже скачано в гостя.
    func images() async throws -> [ImageSummary]

    /// Удаляет образ из гостя.
    func removeImage(id: String) async throws

    /// Тома гостя: именованное хранилище, переживающее контейнеры.
    func volumes() async throws -> [VolumeSummary]
    /// Создаёт папку с данными. `labels` — происхождение (`VolumeLabels`):
    /// иначе потом не отличить «создал человек» от «создал образ».
    func createVolume(name: String, labels: [String: String]) async throws -> VolumeSummary
    func removeVolume(name: String) async throws

    /// Размеры папок с данными: `GET /system/df`. Отдельный запрос, потому что
    /// обычный список размеров не отдаёт.
    func volumeUsage() async throws -> [String: Int64]

    /// Пути, которые образ объявляет как `VOLUME` (`docker image inspect`).
    /// На них Docker заводит анонимные тома с именем-хешем, если ничего не
    /// смонтировано, — значит, их нужно закрыть читаемыми папками заранее.
    func imageVolumes(reference: String) async throws -> [String]

    /// Выполняет команду в контейнере.
    func exec(containerID: String, command: [String]) async throws -> (output: String, exitCode: Int)

    /// Импортирует образ из `docker-archive` в демон (`docker load`) и
    /// подтверждает его `docker image inspect`.
    ///
    /// Нужен там, где образ уже лежит в хранилище iPhone: скачивать его заново
    /// нельзя, а без этой операции он в Docker не попадал вовсе (`t_969daa28`).
    /// `onProgress` сообщает, сколько архива ушло и что ответил демон; отмена
    /// задачи обрывает загрузку и соединение с демоном.
    func importImage(
        archive: URL,
        reference: String,
        onProgress: @escaping @Sendable (ImageLoadProgressEvent) -> Void
    ) async throws -> ImageImportLoadTimings

    /// Короткая проба жизни демона во время импорта (`docker load`):
    /// успешный ответ (`/system/df`, размер `/var/lib/docker`) — признак жизни,
    /// даже когда загрузка молчит минутами. `false` — демон не ответил.
    func importLivenessProbe() async -> Bool

    /// Есть ли образ в демоне. `true` — можно запускать контейнер сразу.
    func hasImage(reference: String) async throws -> Bool

    /// Что собрать в журнал, если `create` не уложился в срок (`t_d1bb4b19`):
    /// `docker info`, диск, процессы и следы ядра гостя.
    func createHangReport(seconds: TimeInterval) async -> CreateDiagnosticReport

    /// Архитектура образа по данным реестра — до скачивания. `nil` — спросить
    /// не удалось (старый API движка, закрытый реестр): проверять нечем.
    func imagePlatform(reference: String) async throws -> ImagePlatformInfo?

    /// Жив ли процесс движка. Сторож подъёма спрашивает это перед каждым
    /// вердиктом: мёртвый движок — отказ, а не «медленная загрузка».
    ///
    /// `nil` — движок ещё не запускали, судить не о чем.
    func engineLiveness() async -> EngineLiveness
}

extension EngineHosting {
    /// Папка без меток — для мест, где происхождение не важно.
    func createVolume(name: String) async throws -> VolumeSummary {
        try await createVolume(name: name, labels: [:])
    }

    /// Хост быстрой записи слоёв (заморозка ВМ + запись в vdb с iPhone).
    /// Заглушка и движки без такой возможности возвращают `nil` — вызывающий
    /// честно идёт прежним путём (гость распакует слои сам).
    func offlineLayerFillHost() -> (any OfflineLayerFillHost)? { nil }
}

/// Что известно о процессе движка на момент пробы.
struct EngineLiveness: Equatable, Sendable {
    /// Жив ли поток QEMU.
    var alive: Bool?
    /// Размер `qemu.log`: его рост — признак прогресса, а его хвост — причина.
    var logSize: UInt64?
    /// Движок уже загружался в этом процессе приложения. QEMU не переживает
    /// второй `qemu_init` (`abort` на drive_config_groups), поэтому после
    /// смерти движка среду поднимает только новое приложение.
    var everStarted: Bool = false
}

/// Pretends to boot. Used by previews and by the Linux test suite.
struct StubEngineHost: EngineHosting {
    func start(budget: SectionBudget, cpus: Int, restoreFrom stateURL: URL?) async throws {}
    /// Восстанавливаться заглушке не из чего: честный ответ — «гость уже шёл»,
    /// ведь снимать с паузы нечего.
    func resumeAfterRestore() async throws -> RestoreResumeReport {
        RestoreResumeReport(way: .running)
    }
    func saveState(to url: URL) async throws {}
    /// Заглушка ничего не сохраняет и не восстанавливает: сборка с движком
    /// сюда не попадает (её виджет — `QEMUEngineHost`), а обещать
    /// восстановление без движка нельзя.
    var snapshotCapability: SnapshotCapability {
        SnapshotCapability(disks: [], saveMethod: .none, canRestore: false,
                           restoreUnsupportedReason: L("engine.not.running"))
    }
    func stop() async throws {}
    func pause() async throws {}
    func resume() async throws {}
    func reset() async throws {}
    func containers() async throws -> [ContainerSummary] { [] }
    func startService(
        image: String,
        name: String,
        ports: [PortMapping],
        volumes: [String],
        environment: [String: String],
        memoryMB: Int,
        serviceID: String,
        imagePresent: Bool,
        replaceContainerID: String?,
        groupNetwork: String?,
        options: ContainerOptions?
    ) async throws -> String {
        "stub-\(name)"
    }
    func publish(localPort: Int, guestPort: Int) async throws {}
    func prepareNetwork(name: String) async throws {}
    func removeNetwork(name: String) async throws {}
    func unpublish(localPort: Int) async throws {}
    func removeService(containerID: String, dropVolumes: Bool) async throws {}
    func stopOnly(containerID: String, graceSeconds: Int) async throws {}
    func signal(containerID: String, signal: String) async throws {}
    func kill(containerID: String) async throws {}
    func removeContainerForced(containerID: String) async throws {}
    /// Контейнеров у заглушки нет — значит, и работающих нет.
    func isContainerRunning(containerID: String) async throws -> Bool { false }
    /// Демона нет: «не отвечает» — честный ответ заглушки.
    func pingDaemon() async throws { throw QEMUEngineHost.HostError.engineNotStarted }
    func startExisting(containerID: String) async throws {}
    func logs(containerID: String, tail: Int) async throws -> String { "" }
    func images() async throws -> [ImageSummary] { [] }
    func removeImage(id: String) async throws {}
    func volumes() async throws -> [VolumeSummary] { [] }
    func createVolume(name: String, labels: [String: String]) async throws -> VolumeSummary {
        VolumeSummary(name: name, labels: labels)
    }
    func removeVolume(name: String) async throws {}
    /// Спрашивать не у кого: среды нет, размеров нет.
    func volumeUsage() async throws -> [String: Int64] { [:] }
    /// Образа в заглушке нет — объявленных путей тоже.
    func imageVolumes(reference: String) async throws -> [String] { [] }
    /// Заглушка ничего не импортирует: среды нет, а обещать загрузку нельзя.
    func importImage(
        archive: URL,
        reference: String,
        onProgress: @escaping @Sendable (ImageLoadProgressEvent) -> Void
    ) async throws -> ImageImportLoadTimings {
        let now = Date()
        return ImageImportLoadTimings(
            transferFinishedAt: nil,
            loadFinishedAt: now,
            verifyFinishedAt: now
        )
    }
    /// Демона у заглушки нет: честный ответ — «не ответил».
    func importLivenessProbe() async -> Bool { false }
    /// Спрашивать не у кого — честное «не знаю» здесь выражается `false`:
    /// на этом ответе приложение только решает, импортировать ли образ.
    func hasImage(reference: String) async throws -> Bool { false }

    /// Спрашивать не у кого: честный отчёт — «демон не ответил».
    func createHangReport(seconds: TimeInterval) async -> CreateDiagnosticReport {
        CreateHangDiagnostics.report(
            seconds: seconds,
            info: .failure(CallTimeout(seconds: CreateHangDiagnostics.probeTimeout)),
            disk: .failure(CallTimeout(seconds: CreateHangDiagnostics.probeTimeout)),
            console: ""
        )
    }

    func imagePlatform(reference: String) async throws -> ImagePlatformInfo? { nil }
    func engineLiveness() async -> EngineLiveness { EngineLiveness(alive: true, logSize: 0) }
    func exec(containerID: String, command: [String]) async throws -> (output: String, exitCode: Int) {
        ("", 0)
    }
}

extension EngineHosting {
    /// Обычный старт: без файла состояния и с фиксированным числом ядер.
    func start(budget: SectionBudget, cpus: Int = GuestResources.fixedCPUCount) async throws {
        try await start(budget: budget, cpus: cpus, restoreFrom: nil)
    }
}
