// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import Observation
import os
import SteadCore
#if canImport(UIKit)
import UIKit
#endif

/// os.Logger, а не NSLog: NSLog пишет в stderr и в syslog не попадает — по
/// логам видно только системные фреймворки.
private let guestLog = Logger(subsystem: "dev.stead.app", category: "guest")

/// Вкладки корневого экрана. Живут в модели, а не только в `RootView`: отказ
/// загрузки «нужны учётные данные» ведёт человека в «Настройки» кнопкой
/// (`t_0a098f2a`).
enum SteadTab: Hashable, Sendable {
    case containers
    case images
    case volumes
    case settings
}

/// App-level state: what the screen shows and what the engine is doing.
///
/// The engine itself is provided by the platform layer (QEMU inside the app).
/// This type talks to it through ``EngineHosting`` so the UI compiles and runs
/// against a stub in previews and tests.
@MainActor
@Observable
final class AppModel {
    /// Вкладка, которую просит открыть нажатие кнопки в интерфейсе. Корневой
    /// экран переключается и обнуляет поле.
    var requestedTab: SteadTab?
    /// Учётные данные реестров: в Keychain на диске, здесь — на время работы.
    /// Токен в журнал не попадает (`RegistryCredentials.masked`).
    private(set) var registryAccounts: [RegistryCredentials] = []
    /// Загрузки, которым нужен вход в реестр: у отказа будет кнопка входа.
    private(set) var downloadSignInTitles: [String: LocalizedMessage] = [:]
    var engineState: EngineState = .stopped
    /// Настройка «HTTPS для контейнеров»: профиль CA, прокси и проверка.
    let https = HttpsController()
    var catalog: Catalog = Catalog(services: [])
    /// Сервисы, добавленные пользователем: хранятся на диске, переживают
    /// перезапуск и запускаются тем же путём, что и каталожные.
    var customServices: [CatalogService] = []
    /// Группы контейнеров: имя, цвет и состав. Хранятся на диске рядом с
    /// пользовательскими сервисами и переживают перезапуск.
    var groups: [ServiceGroup] = []
    /// Состояние подготовки гостевой среды (распаковка образа).
    private var guestStatusText: String?
    /// Статус подготовки среды. Значение по умолчанию берётся из каталога в
    /// момент чтения: снимок строки, сделанный при создании модели до выбора
    /// языка, потом показывался по-русски в английском журнале.
    var guestStatus: String {
        get { guestStatusText ?? L("guest.status.not.prepared") }
        set { guestStatusText = newValue }
    }
    private var unfinishedSnapshotSeen = false
    var isPreparingGuest = false
    /// Строки экрана диагностики: ресурсы бандла, проба декодера, файлы среды.
    var diagnostics: [String] = []
    /// Хвост лога Docker API: что приложение отправило демону и что он ответил.
    var dockerAPILog: [String] = []
    /// Журналы запусков движка: файл на запуск, номера по возрастанию.
    /// Каталог — рядом с образами среды, поэтому `resetGuest` их не касается, а
    /// кнопка «Очистить все логи» не касается образов.
    let runLog: RunLogStore
    /// Сведения о сборке: версия, номер сборки, коммит, дата, ветка, Alpine.
    let buildInfo: BuildInfo
    /// Маркер незавершённого подъёма: переживает jetsam и по нему следующий
    /// запуск понимает, что прошлый завершила система, а не человек.
    private let bootAttempts: BootAttemptStore
    /// Прерванный прошлый подъём, прочитанный при открытии приложения.
    private var pendingAbortedBoot: BootAttempt?
    /// Текущий подъём: в нём копится пик памяти для маркера.
    private var currentBootAttempt: BootAttempt?
    /// Профиль памяти подъёма: старт → пик → конец и рост, без копления строк.
    private var bootMemoryProfile = MemoryProfile()
    /// Следующий подъём — один автоматический повтор после jetsam.
    private var automaticMemoryRetry = false
    /// Сохранённые прежние ресурсы: используются только для тихой миграции
    /// на фиксированную конфигурацию (2048 МБ, 2 vCPU).
    private let resourceStore = GuestResourceStore()
    /// Конфигурация, с которой сейчас работает движок (после готовности).
    private(set) var runningResources: GuestResources?
    /// Конфигурация, с которой затеян текущий подъём: по ней видно, что
    /// именно не поднялось, даже если настройку успели поменять по ходу.
    private var startingResources: GuestResources?
    /// Шлюз готовности при открытии приложения: пока восстановление и сбор
    /// состояния не закончены, операции недоступны.
    private(set) var readinessGate = ReadinessGate()
    /// Когда демон последний раз ответил: по этому числу на диагностике видно,
    /// «молчит давно» или «молчит только что».
    private(set) var dockerLastOKAt: Date?
    private var launchStarted = false
    var loadError: String?
    var budget: SectionBudget
    var device: DeviceProfile
    /// Бюджет памяти устройства: потолок iOS минус резерв приложения и запас.
    var memoryBudget: MemoryBudget { device.memoryBudget }
    /// Текущая рабочая конфигурация для снимка: то, с чем машина реально
    /// запущена (или будет запущена), а не только что сохранённое желание.
    var runningConfig: GuestResources {
        runningResources ?? startingResources ?? budget.resources
    }
    private let host: EngineHosting
    /// Момент старта, который восстановил состояние машины: по нему считается
    /// «до готовности N с» для журнала запусков. `nil` — это была загрузка.
    private var restoreStartedAt: Date?
    /// Среда поднялась из файла состояния: контейнеры после этого надо
    /// остановить (гость продолжил работу с того места, где его сняли).
    private var restoredFromSnapshot = false
    /// Итог проверки «восстановиться или грузиться с нуля»: причина холодного
    /// старта видна в интерфейсе и «Диагностике», а не только в журнале.
    private(set) var snapshotDiagnosis: SnapshotDiagnosis?
    /// Снимки на диске для списка и кнопок сброса: золотой и цепочка временных.
    private(set) var snapshots: [SnapshotRecord] = []
    /// Выбранный для восстановления снимок: имя нужно для журнала (`temp-2 ok`),
    /// вид — чтобы знать, удалять ли его после израсходования (золотой остаётся).
    private struct RestoreChoice {
        let name: String
        let kind: SnapshotKind
        let url: URL
    }
    private var restoringChoice: RestoreChoice?
    /// Был ли прошлый запуск. На первом запуске после установки сообщение
    /// «восстановление недоступно» — шум: восстанавливать было нечего.
    private(set) var hadPreviousRun = false
    /// Менялось ли состояние машины после последнего снимка: по этому флагу
    /// уход в фон либо пишет 350 МБ, либо говорит `пропуск, причина=состояние не
    /// менялось`. Заполняется действиями пользователя (контейнеры, образы, тома,
    /// настройки, команды) — таймера здесь нет намеренно.
    private var snapshotFreshness = SnapshotFreshness()
    /// Среда приостановлена системой: приложение побывало в фоне, и запрос к
    /// демону ещё не подтвердил, что он жив. Пока это так, карточки не пишут
    /// «работает» — приложение этого не знает.
    private(set) var isSuspended = false

    /// Docker хотя бы раз доходил до готовности: настройка пройдена, баннер
    /// «запустить настройку» больше не показывается.
    ///
    /// Хранится на диске (`UserDefaults`) и подтверждается базовой точкой на
    /// диске: приложение могли убить сразу после готовности, и флаг не успел
    /// записаться — тогда баннер настройки врал бы на настроенной среде.
    private(set) var isConfigured: Bool = false

    /// Отсчёт «последний контейнер остановлен → выключить Docker»
    /// (``EngineDemand/idleStopDelay``).
    private var idleStop = IdleStop()
    /// Таймер выключения: `nil` — гасить нечего.
    private var idleStopTask: Task<Void, Never>?

    /// Срок выключения по простою: `nil` — окно не идёт.
    ///
    /// По нему тикает строка «остановлю через N с» в окне «Состояние»: число
    /// считается от срока, а не от обновления списка, поэтому цифра не отстаёт
    /// от настоящего выключения.
    var idleStopDeadline: Date? { idleStop.deadline }

    /// Начало отсчёта простоя: фаза тикающей строки в окне «Состояние».
    var idleStopSince: Date? { idleStop.idleSince }

    /// Сколько секунд осталось до выключения по простою. `nil` — окно не идёт.
    func idleStopRemaining(at now: Date = Date()) -> Int? {
        idleStop.remaining(at: now)
    }

    /// Подъём Docker по требованию: один на всех, кто его просит.
    ///
    /// Пакетный запуск и два быстрых нажатия по карточкам приходят сюда
    /// параллельно, а второй `qemu_init` в том же процессе убивает приложение
    /// (`EngineStop`). Поэтому просители ждут один и тот же подъём.
    private var engineStartTask: Task<Bool, Never>?

    /// Гость поднят из снимка и его работающие контейнеры ещё останавливаются.
    /// Подъём по требованию ждёт этого: иначе запуск пошёл бы параллельно с
    /// остановкой (`stopContainersAfterRestore`).
    private var isSettlingRestore = false

    /// Docker выключается прямо сейчас: пауза, снимок состояния, выход движка.
    private(set) var isStoppingEngine = false

    /// Приложение сейчас на экране. Нужен паузе: она уходит в QMP отдельной
    /// задачей, и за это время пользователь может вернуться. Тогда паузу
    /// снимаем сразу, иначе гость останется стоять при живом экране.
    private var isOnScreen = true

    /// Готовность среды — только по ответу демона (``DaemonReadiness``).
    ///
    /// Единственный источник правды: понизить состояние до `.booting` нельзя,
    /// пока последняя проба получила ответ. Дефект 14.12 (#110): на возврате из
    /// фона состояние ставили «загрузка» намерением, и снимок честно
    /// отказывался словами «Docker не готов (booting)» при живом демоне.
    private var readiness = DaemonReadiness()

    /// Порог отказов демона для строки состояния (``DaemonHealth``).
    ///
    /// Готовность (`readiness`) отвечает на вопрос «можно ли считать среду
    /// загруженной», а этот счётчик — «пора ли говорить человеку, что демон не
    /// отвечает». Один таймаут занятого движка — не повод красит строку в
    /// «Ошибка»: тревога наступает на третьей новой неудаче подряд и снимается
    /// первым же ответом или успехом операции (дефект 14.12, #114).
    private var daemonHealth = DaemonHealth()

    /// Строки гостя о застое ядра (`soft lockup`) уже попали в журнал: повторять
    /// их на каждом шаге опроса — значит утопить причину в повторах.
    private var loggedGuestStalls: Set<String> = []

    init(host: EngineHosting = QEMUEngineHost(), device: DeviceProfile = .current) {
        self.host = host
        self.device = device
        // Ресурсы ВМ фиксированные: 2048 МБ и 2 ядра. Старые сохранённые
        // значения человека игнорируются и молча заменяются при миграции.
        let initial = resourceStore.load(budget: device.memoryBudget)
        self.budget = SectionBudget(
            guestMemoryMB: initial.memoryMB,
            cpuCount: initial.cpuCount
        )
        let guestDirectory = GuestImage.guestDirectory() ?? FileManager.default.temporaryDirectory
        let logsDirectory = guestDirectory.appendingPathComponent("logs", isDirectory: true)
        self.runLog = RunLogStore(directory: logsDirectory, render: coreText)
        self.buildInfo = BuildInfoLoader.load()
        self.lastKnownDockerVersion = UserDefaults.standard.string(forKey: Self.lastDockerVersionDefaultsKey)
        let attemptStore = BootAttemptStore(
            fileURL: guestDirectory.appendingPathComponent("boot-attempt.json")
        )
        self.bootAttempts = attemptStore
        self.isConfigured = Self.dockerConfiguredOnDisk()
        self.customServices = CustomServiceStore.load()
        self.groups = ServiceGroupStore.load()
        // Входы в реестры: токены лежат в Keychain, здесь — только то, что
        // нужно для запроса. Ключ не создаём: без входа всё работает анонимно.
        self.registryAccounts = RegistryCredentialsKeychain.load()
        // Хранилище на телефоне: каталоги, чистка недокачанных хвостов и список
        // образов, скачанных без движка.
        ImageStore.prepare()
        loadCachedImages()
        // Записи загрузок прошлого запуска: после возврата в приложение человек
        // видит «прервано, продолжить», а не пустой список.
        loadDownloads()
        loadCachedContainers()
        loadPorts()
        loadBindings()
        loadAdoptedVolumes()
        // Прошлый процесс мог оставить подъём незавершённым. Если остался
        // маркер — процесс убила система (jetsam) посреди загрузки: закрываем
        // тот запуск кодом BOOT-ABORTED и пиком памяти. Без маркера это был
        // свайп/закрытие приложения, среда не остановлена.
        let previousAttempt = attemptStore.load()
        self.pendingAbortedBoot = previousAttempt
        if let previousAttempt {
            runLog.closeAborted(at: Date(), peakMemoryMB: previousAttempt.peakMemoryMB)
        } else {
            runLog.closeAbandoned()
        }
        // Прошлые запуски есть — значит, этот запуск мог быть восстановлением
        // из состояния, и причина холодного старта должна быть видна.
        hadPreviousRun = !runLog.runs.isEmpty
        // Снимок прежней сборки переносим в золотой, чтобы обновление не
        // обернулось холодной загрузкой; список снимков — для экрана «Состояние».
        if let library = snapshotLibrary {
            _ = library.migrateLegacyIfNeeded()
            if library.cleanupStaging() > 0 { unfinishedSnapshotSeen = true }
            snapshots = library.records()
        }
    }

    /// Все сервисы, которые показывает список: поставляемый каталог плюс
    /// добавленные пользователем.
    var allServices: [CatalogService] { catalog.services + customServices }

    func loadCatalog() {
        do {
            catalog = try Catalog.bundled()
            loadError = nil
            pruneGroups()
            // Каталог загружен — теперь видно, какие сервисы существуют:
            // записи удалённых портов освобождаются сразу.
            prunePorts()
        } catch {
            loadError = "\(error)"
        }
    }

    /// Открытие приложения: каталог и списки — **без** запуска Docker.
    ///
    /// Владелец: «Не делать запуск docker автоматически при открытии
    /// приложения». Здесь только чтение хранилища iPhone: контейнеры, образы и
    /// папки — из кэша, состояние — «Docker не запущен». Подъём ВМ начинается
    /// от действия человека: первый контейнер, баннер настройки или кнопка
    /// «Запустить Docker» в окне «Состояние» (``EngineDemand``).
    func launch() async {
        guard !launchStarted else { return }
        launchStarted = true
        loadCatalog()
        // Диагноз снимка — сразу при открытии: если восстановление невозможно,
        // причина видна до нажатия «Запустить», а не после.
        refreshSnapshotDiagnosis(snapshotLibrary)
        note(L("journal.catalog.count", catalog.services.count))
        // Прошлый подъём прервала система: решаем, повторять ли с меньшей RAM
        // или честно сказать про нехватку памяти.
        if let aborted = pendingAbortedBoot {
            pendingAbortedBoot = nil
            handleAbortedBoot(aborted)
        }
        switch EngineDemand.onLaunch(configured: isConfigured) {
        case .idle:
            note(L("journal.docker.no.autostart"))
        case .setupBanner:
            note(L("journal.docker.not.configured"))
        }
    }

    /// Что делать после прерванного системой подъёма.
    ///
    /// Один повтор с меньшей RAM — исключение из правила «Docker не запускается
    /// сам»: прошлый запуск был начат человеком, а не системой, и без повтора
    /// он остался бы без объяснения. Второй раз вслепую не пробуем: показываем
    /// сообщение и параметр, который надо уменьшить.
    private func handleAbortedBoot(_ attempt: BootAttempt) {
        // После jetsam память только уменьшаем: максимум выбирать запрещено —
        // именно он и упирается в предел системы. Раньше здесь был откат к
        // «последней рабочей» конфигурации, и после 1536 МБ он возвращал 2816 МБ,
        // то есть поднимал память туда, где приложение и убивает (журнал #21,
        // строка «возвращено 2816»).
        let decision = BootRecovery.decide(
            previous: attempt,
            budget: device.memoryBudget
        )
        switch decision {
        case .none:
            break
        case .retry(let previousMB, let newMB, let peak):
            // Страховка после jetsam: этот подъём идёт с меньшей RAM, чтобы
            // не убиться о память снова. Обычный старт всегда использует
            // фиксированные 2048 МБ из `GuestResources.fixed`. В интерфейс об
            // этом не сообщаем — только в журнал.
            budget = SectionBudget(guestMemoryMB: newMB, cpuCount: budget.cpuCount)
            automaticMemoryRetry = true
            note(L("journal.boot.aborted.retry", peak, previousMB, newMB))
            Task { [weak self] in
                guard let self else { return }
                await self.ensureEngineReady()
            }
        case .giveUp(let peak, let guestMB):
            let failure = BootFailure(kind: .outOfMemory(peakMB: peak, guestMB: guestMB))
            bootFailure = failure
            engineState = .failed
            loadError = coreText(failure.message)
            toast = coreText(failure.message)
            note(L("journal.boot.aborted.giveup", guestMB, peak))
            note(L("journal.failure", coreText(failure.headline)))
            bootAttempts.clear()
            automaticMemoryRetry = false
        }
    }

    /// Запоминает конфигурацию, с которой движок дошёл до готовности: она
    /// нужна снимку и журналу. Никакого выбора и откатов по памяти больше нет.
    private func markResourcesWorking(_ resources: GuestResources) {
        runningResources = resources
        startingResources = nil
    }

    /// С какими ресурсами сверять снимок: пока среда жива — с фактическими
    /// (смена настроек на ходу снимок не инвалидирует), когда среда выключена
    /// — с желаемыми (следующий запуск будет новым холодным стартом).
    private var diagnosisRequests: (memoryMB: Int, cpuCount: Int) {
        switch engineState {
        case .ready, .paused:
            let running = runningConfig
            return (running.memoryMB, running.cpuCount)
        case .preparing, .booting, .stopped, .failed:
            return (budget.guestMemoryMB, budget.cpuCount)
        }
    }

    /// Оставляет от больших журналов хвост перед запуском движка: `qemu.log`
    /// дописывается через stdout/stderr всего приложения, `console.log` пишет
    /// гость. Файл на диске — кольцо: начало, которое уже не нужно, отрезается.
    private func trimLargeLogs() {
        let directory = GuestImage.guestDirectory()
        if let url = directory?.appendingPathComponent("qemu.log"),
           let bytes = FileTail.trim(url, limitBytes: 4 * 1024 * 1024, keepBytes: 512 * 1024) {
            note(L("journal.log.trimmed", "qemu.log", Int(bytes / 1000)))
        }
        if let url = directory?.appendingPathComponent("console.log"),
           let bytes = FileTail.trim(url, limitBytes: 8 * 1024 * 1024, keepBytes: 512 * 1024) {
            note(L("journal.log.trimmed", "console.log", Int(bytes / 1000)))
        }
    }

    /// Забывает маркер подъёма: он нужен только незавершённому подъёму.
    private func clearBootAttempt() {
        bootAttempts.clear()
        currentBootAttempt = nil
    }

    /// Начинает маркер подъёма с текущим бюджетом памяти и стартовым замером.
    private func beginBootAttempt() {
        let baseline = GuestLoad.residentMemoryMB() ?? 0
        let attempt = BootAttempt(
            runID: runLog.currentRunID ?? 0,
            startedAt: Date(),
            guestMemoryMB: budget.guestMemoryMB,
            peakMemoryMB: baseline,
            currentMemoryMB: baseline > 0 ? baseline : nil,
            isRetry: automaticMemoryRetry
        )
        automaticMemoryRetry = false
        bootMemoryProfile.reset()
        if baseline > 0 { bootMemoryProfile.record(baseline) }
        bootAttempts.save(attempt)
        currentBootAttempt = attempt
    }

    // MARK: - Docker по требованию

    /// Ключ на диске: «настройка Docker пройдена».
    private static let configuredDefaultsKey = "steadDockerConfigured"

    /// Настройка пройдена — по диску, а не по памяти процесса.
    ///
    /// Два подтверждения: флаг в `UserDefaults` (среда доходила до готовности)
    /// и базовая точка на диске (снимок снимается сразу после готовности).
    /// Одного флага мало: приложение могли убить между готовностью и записью
    /// флага, и баннер настройки висел бы на настроенной среде.
    private static func dockerConfiguredOnDisk() -> Bool {
        if UserDefaults.standard.bool(forKey: configuredDefaultsKey) { return true }
        guard let directory = GuestImage.guestDirectory() else { return false }
        // Отметка на диске — первое подтверждение после флага: она переживает
        // убийство процесса и обновление приложения, а `UserDefaults` — нет.
        if DockerSetupMark.exists(in: directory) { return true }
        // Действующий золотой или цепочка временных — тоже пройденная настройка.
        if SnapshotLibrary(directory: directory).hasValidGolden() { return true }
        return SnapshotStore(directory: directory).isComplete
    }

    /// Docker поднялся и ответил: настройка пройдена.
    private func markConfigured() {
        // Отметка на диске ставится на каждой готовности, а не только на первой:
        // это страховка от потери `UserDefaults` (загрузка #118 — баннер при
        // настроенной среде). Отсутствие отметки не должно зависеть от того,
        // что помнит процесс.
        if let directory = GuestImage.guestDirectory(), !DockerSetupMark.exists(in: directory) {
            if DockerSetupMark.write(in: directory) {
                note(L("journal.docker.setup.marked"))
            } else {
                note(L("journal.docker.setup.mark.failed"))
            }
        }
        guard !isConfigured else { return }
        isConfigured = true
        UserDefaults.standard.set(true, forKey: Self.configuredDefaultsKey)
        note(L("journal.docker.setup.done"))
    }

    /// Что верх экрана говорит про Docker — одно сообщение, а не два.
    ///
    /// ``EngineTopNotice`` решает, какой блок показать: баннер настройки (пока
    /// среда ни разу не поднималась) или строку состояния. Владелец: «Теперь
    /// 2 окна, которые говорят, что Docker не запущен».
    var engineTopNotice: EngineTopNotice {
        EngineTopNotice.of(configured: isConfigured)
    }

    /// Показывать ли баннер «Docker ещё не настроен» вместо строки состояния.
    var showsSetupBanner: Bool { engineTopNotice.showsSetupBanner }

    /// Показывать ли индикатор в панели навигации.
    var showsStatusStrip: Bool { engineTopNotice.showsStatusStrip }

    /// Одна строка состояния Docker для всех вкладок: факт, а не намерение.
    ///
    /// «Работает» — только когда демон ответил и не молчит дольше порога
    /// (`DaemonHealth`): одна медленная проба строку не меняет. Пока идёт
    /// операция (запуск контейнера, подъём среды), молчание занятого движка —
    /// это «Запускается…», а не «Ошибка: Docker не отвечает».
    var engineStatus: EngineStatus {
        let seconds = bootTicker.map { Int($0.timer.elapsed(at: Date())) }
        return EngineStatus.of(
            state: engineState,
            seconds: seconds,
            daemonAnswers: engineState != .ready || !daemonHealth.isDown,
            operationInProgress: !busyServiceIDs.isEmpty || startOperations.hasRunningOperation,
            stoppingEngine: isStoppingEngine,
            failure: bootFailure.map { $0.headline }
                ?? lastErrorLine.map { LocalizedMessage("core.text.as.is", .text($0)) },
            gatePhase: readinessGate.isBlocked ? readinessGate.phaseTitle : nil
        )
    }

    /// Шлюз готовности закрыт: идёт восстановление и сбор состояния.
    var isSyncingState: Bool { readinessGate.isBlocked }
    /// Этап под шлюзом для баннера и окна состояния.
    var syncPhaseTitle: LocalizedMessage? {
        readinessGate.isBlocked ? readinessGate.phaseTitle : nil
    }

    /// Вход в восстановление: один на одно открытие приложения.
    ///
    /// Второй вход при закрытом шлюзе отвергается (никаких «возврат из паузы»
    /// параллельно с «запуск по нажатию»). Строка журнала — одна на вход.
    @discardableResult
    private func beginRecoveryIfNeeded(_ entry: RecoveryEntry) -> Bool {
        if readinessGate.isBlocked { return false }
        guard readinessGate.beginEntry(entry) else { return false }
        note(L("journal.restore.entry", coreText(entry.message)))
        return true
    }

    /// Отказ операции, пришедший в момент восстановления: не запускаем второй
    /// подъём, а громко говорим в журнал и подсказкой на экране.
    private func refuseOperationWhileSyncing() {
        note(L("journal.restore.deferred.start"))
        flash(L("start.blocked.restoring"))
    }

    /// Нажатие «Запустить» дошло до модели в момент восстановления: в журнал
    /// идёт строка «запуск отложен: идёт восстановление», второй подъём не
    /// начинается.
    func noteStartAttemptWhileSyncing() {
        refuseOperationWhileSyncing()
    }

    /// Собирает всё, без чего шлюз не откроется: статус демона, контейнеры,
    /// образы, очередь импорта/загрузок, активные операции.
    private func collectReadinessState() async {
        guard readinessGate.isBlocked else { return }
        readinessGate.startCollecting()
        var daemonAnswered = engineState == .ready && dockerVersion != nil
        if engineState == .ready, !daemonAnswered {
            daemonAnswered = await probeDocker() != nil
        }
        if daemonAnswered {
            readinessGate.collect(.daemon)
        }
        await refreshEngineState()
        // Сверка очереди импорта с фактическим списком Docker — один раз здесь,
        // в рамках шлюза «Получаю состояние…»: после restore очередь должна
        // отражать реальность до открытия операций.
        await importQueuedImagesAtEngineStart()
        // Очередь импорта и активные операции известны по состоянию модели:
        // перед сбором уход в фон уже прервал незавершённые передачи.
        readinessGate.collect(.imports)
        readinessGate.collect(.operations)
        var tries = 0
        while !readinessGate.remainingFacts.isEmpty, tries < 3 {
            let missing = readinessGate.remainingFacts
            if missing.contains(.daemon), await probeDocker() != nil {
                readinessGate.collect(.daemon)
            }
            if missing.contains(.containers) || missing.contains(.images) {
                await refreshEngineState()
            }
            for fact in readinessGate.remainingFacts
            where fact != .daemon && fact != .containers && fact != .images {
                readinessGate.collect(fact)
            }
            tries += 1
            if !readinessGate.remainingFacts.isEmpty {
                try? await Task.sleep(for: .milliseconds(200))
            }
        }
        // Демон так и не ответил — шлюз закрывается аварийно: баннер отказа
        // скажет причину, а «Получаю состояние…» не должно висеть вечно.
        if readinessGate.isBlocked { readinessGate.finish() }
    }

    /// Кнопка «Запустить Docker»: подъём по требованию из окна «Состояние» и из
    /// баннера настройки.
    func startDocker() {
        guard !readinessGate.isBlocked else {
            refuseOperationWhileSyncing()
            return
        }
        guard engineState != .ready else { return }
        Task { [weak self] in
            guard let self else { return }
            await self.ensureEngineReady()
        }
    }

    /// Поднимает Docker по требованию и ждёт, пока демон ответит.
    ///
    /// - Returns: `true` — демон ответил, контейнеры можно запускать.
    @discardableResult
    func ensureEngineReady() async -> Bool {
        guard !readinessGate.isBlocked else {
            refuseOperationWhileSyncing()
            return false
        }
        // Docker выключается после простоя: сначала ждём выхода движка, иначе
        // запуск и снятие состояния пойдут по одной машине одновременно.
        var waited = 0.0
        while isStoppingEngine, waited < 60 {
            do {
                try await Task.sleep(for: .milliseconds(200))
            } catch {
                return false
            }
            waited += 0.2
        }
        switch EngineDemand.beforeStart(engineState) {
        case .reuse:
            return true
        case .resume:
            // Гость стоит после фона: снимаем паузу сами, не дожидаясь возврата.
            beginRecoveryIfNeeded(.resumeFromPause)
            do {
                try await host.resume()
            } catch {
                note(L("journal.start.pause.failed", error))
                readinessGate.finish()
                return false
            }
            holdBootProgressAfterReturn()
            engineState = .booting
            dockerVersion = nil
            note(L("journal.start.pause.resumed"))
            waitForDocker()
            return await waitForEngineReady()
        case .waitForBoot:
            return await waitForEngineReady()
        case .startNow:
            if let running = engineStartTask { return await running.value }
            let task = Task { [weak self] () -> Bool in
                guard let self else { return false }
                self.note(L("journal.docker.on.demand"))
                await self.startIfNeeded()
                return await self.waitForEngineReady()
            }
            engineStartTask = task
            let ready = await task.value
            engineStartTask = nil
            return ready
        }
    }

    /// Ждёт ответа демона после подъёма, но не бесконечно: предел — с запасом
    /// на холодную загрузку на медленном устройстве.
    private func waitForEngineReady(timeout: TimeInterval = 360) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            switch engineState {
            case .ready:
                // Гость из снимка: пока его контейнеры останавливаются, подъём
                // не закончен — запуск по требованию ждёт. И шлюз готовности:
                // пока не собрано всё состояние, операция не начинается.
                guard !isSettlingRestore, !readinessGate.isBlocked else {
                    do {
                        try await Task.sleep(for: .milliseconds(200))
                    } catch {
                        return false
                    }
                    continue
                }
                return true
            case .stopped, .failed:
                return false
            default:
                do {
                    try await Task.sleep(for: .milliseconds(400))
                } catch {
                    // Отмена (уход в фон, отмена запуска) — не ошибка Docker.
                    return engineState == .ready
                }
            }
        }
        note(L("journal.docker.daemon.timeout", Int(timeout)))
        return engineState == .ready
    }

    /// Весь путь подъёма Docker: распаковка среды, движок, ожидание демона.
    ///
    /// Вызывается только действием: первый контейнер (`ensureEngineReady`),
    /// кнопка «Запустить Docker», настройка, «Перезапустить». Каждый шаг
    /// попадает в `launchLog`, поэтому результат виден на экране, а не только в
    /// syslog.
    func startIfNeeded() async {
        // Второй `qemu_init` в том же процессе убивает приложение: поднимать
        // можно только из выключенного состояния (`EngineStop`).
        guard engineState == .stopped || engineState == .failed else { return }
        beginRecoveryIfNeeded(.coldBoot)
        loadCatalog()
        note(L("journal.catalog.count", catalog.services.count))
        note(L("journal.docker.start.on.tap"))

        // Состояние переключается до распаковки: подъём начинается с неё, а
        // человек, нажавший «Запустить» или «Настроить», обязан видеть, что
        // работа идёт, а не «Docker не запущен» всё время распаковки.
        engineState = .preparing
        // Новый движок — новые факты: готовность прошлого к нему не относится.
        readiness.forget()
        daemonHealth.forget()
        bootFailure = nil
        bootTicker = nil
        bootStage = 0
        bootStageSeen = .kernel
        resetGuestBootTracking()
        showBootProgressNow()

        if GuestImage.isPrepared() {
            note(L("journal.docker.already.unpacked"))
        } else {
            note(L("journal.docker.unpacking"))
            await prepareGuest()
        }
        note("Docker: \(guestStatus)")

        guard device.isSupported else {
            engineState = .failed
            note(L("journal.docker.unsupported"))
            return
        }

        // Ресурсы фиксированные (2048 МБ, 2 vCPU) — бюджет устройства больше не
        // отбивает старт и не подбирает RAM: значение одно для любого запуска.
        // После jetsam память уменьшает только страховка `handleAbortedBoot`.
        let budgetInfo = device.memoryBudget
        note(L(
            "journal.boot.budget",
            budgetInfo.appLimitMB,
            budgetInfo.hostReserveMB,
            budgetInfo.safetyMarginMB,
            budgetInfo.maxGuestMemoryMB,
            budget.guestMemoryMB
        ))

        // Восстановимся ли — считаем до журнала прошлого запуска: от этого
        // зависит, ждать ли 8 секунд ради читаемости лога. Требование владельца
        // «до готовности ≤10 с» эта пауза съела бы почти целиком.
        let restoreAhead = restoreReadyForNextStart

        // Движок падал через exit(), поэтому лог прошлого запуска показываем
        // до попытки старта: иначе узнать причину неоткуда.
        if let log = engineLogURL, fileSize(log) > 0 {
            note(L("journal.docker.previous.log"))
            appendEngineLog()
            // Разбор хвоста прошлого запуска: знакомый фатальный отказ значит,
            // что в тех же условиях новый запуск даст тот же `exit()` — и
            // приложение исчезнет снова, не показав ни строки. Честнее сказать
            // причину сразу после открытия и дать кнопку перезапуска.
            if let failure = EngineLogScan.firstFailure(in: QEMUEngineHost.engineLogTail(lines: 60)) {
                note(L("journal.previous.failure.recognized"))
                bootFailed(failure)
                return
            }
            if engineRestartNote == nil {
                if restoreAhead {
                    // Это журнал запуска, который сохранил состояние, а не
                    // улика отказа: новый движок допишет его сам.
                    note(L("journal.docker.log.kept"))
                } else {
                    // Даём время прочитать лог на экране, затем пробуем снова.
                    try? await Task.sleep(nanoseconds: 8_000_000_000)
                    try? FileManager.default.removeItem(at: log)
                    note(L("journal.docker.retry"))
                }
            } else {
                // Автоматический перезапуск: это не лог упавшего движка, а
                // журнал застрявшего — файл открыт им на запись, и в нём
                // единственный след того, почему QMP перестал отвечать.
                // Удаление стёрло бы ровно то, ради чего он нужен.
                note(L("journal.docker.log.saved.qmp"))
            }
        }

        // Проверки до запуска. QEMU при плохом образе вызывает `exit()` и уносит
        // с собой приложение: единственное место, где отказ ещё объясним
        // словами, — здесь, до старта движка.
        if let failure = preflightFailure() {
            note(L("journal.precheck.failed"))
            bootFailed(failure)
            return
        }

        // Восстановление вместо загрузки: снимок состояния снимается при уходе
        // в фон, поэтому следующий подъём продолжает работу, а не грузит
        // систему с нуля девяносто секунд. (Состояние, счётчик и прогресс уже
        // переключены в начале подъёма.)
        // OCI-склад собираем до выбора снимка и старта ВМ: иначе новый образ
        // попадает в отпечаток, а диска образов у гостя ещё нет.
        _ = await Task.detached(priority: .userInitiated) { ImageStore.prepareImageISO() }.value
        let stateURL = prepareRestoreSource()
        // Большие журналы перед стартом не держим целиком: хвост нужен для
        // разбора, а остальное — лишние мегабайты на диске и при чтении.
        trimLargeLogs()
        // Каждый подъём движка — новый номер запуска и новый файл журнала.
        beginRun()
        note(L("journal.docker.starting"))
        // Маркер незавершённого подъёма: если процесс убьёт jetsam, следующий
        // запуск увидит его и закроет журнал кодом BOOT-ABORTED с пиком памяти.
        beginBootAttempt()
        startingResources = budget.resources
        // Прошлый движок обязан уйти до нового запуска: два QEMU в процессе
        // (или второй qemu_init) — это jetsam и abort на drive_config_groups.
        let liveness = await host.engineLiveness()
        if liveness.alive == true {
            note(L("journal.docker.stop.previous"))
            try? await host.stop()
        }
        criticalSections.begin(.engineStart)
        do {
            // Плановый холодный старт: только здесь применяются желаемые RAM и
            // ядра — смена ресурсов на ходу текущий снимок не трогает.
            try await host.start(
                budget: budget,
                cpus: budget.cpuCount,
                restoreFrom: stateURL
            )
            guestStartTimes.append(Date())

            bootStage = 1
            // Восстановленный гость приходит в том состоянии, в каком его сняли,
            // а снимок снимается с поставленной на паузу машины (иначе память
            // меняется, пока её пишут в файл). После `-incoming` это значит
            // «стоит»: VCPU не запускались, и `dockerd` не ответит ни через 90,
            // ни через 135 секунд — запуск #104, 13.12: «состояние поднято» в
            // 23:30:24 и дальше сплошное «нет ответа». Поэтому паузу снимаем
            // сразу и подтверждаем её снятие по `query-status`, и только потом
            // ждём демона.
            if stateURL != nil {
                let report = try await host.resumeAfterRestore()
                note(SnapshotJournal.restoreOK(report))
            }
            // Временной снимок одноразовый: как только гость продолжил работу,
            // память в файле перестала соответствовать дискам, поэтому
            // израсходованный temp-N убираем. Золотой не удаляем никогда — он
            // нужен для сброса к состоянию после первой настройки.
            if stateURL != nil, let choice = restoringChoice {
                if choice.kind == .temporary, let library = snapshotLibrary {
                    library.discard(named: choice.name)
                    snapshots = library.records()
                    note(L("journal.snapshot.consumed"))
                }
            }
            // Пока среда распаковывалась, приложение могли свернуть. Паузу
            // здесь не ставим: загрузка ещё идёт, а пауза посреди неё (запуск
            // #118, 12:02:37) дала второй `OpenRC is starting up` после
            // возврата — гость перезапустился вместо продолжения. Доигрываем
            // подъём; пауза встанет после ответа демона (`canPark` — только
            // `.ready`).
            if isSuspended {
                note(L("journal.pause.skipped.booting"))
            }
            // Гость загружен, но `dockerd` ещё стартует. «Готова» до ответа
            // демона — ложь: в прогоне так набегало 112 секунд из 127, и
            // «Запустить» было доступно при неготовой среде.
            engineState = .booting
            bootStage = 2
            note(L("journal.docker.guest.loaded"))
            waitForDocker()
        } catch {
            // Отказ движка — не текст исключения на экране, а причина с
            // классификацией: у неё есть «что случилось» и «что делать».
            if let choice = restoringChoice {
                // Восстановление не поднялось: этот кандидат непригоден.
                // Оставлять его нельзя — следующий старт упал бы так же.
                let reason = LocalizedMessage.of(error)
                snapshotLibrary?.discard(named: choice.name)
                refreshSnapshots()
                snapshotDiagnosis = SnapshotDiagnosis(
                    restoreBlockers: [.engineRefused(reason)],
                    saveBlockers: snapshotDiagnosis?.saveBlockers ?? []
                )
                if let stall = error as? RestoreStall {
                    // Гость поднялся, но не пошёл: причина с кодом и уликой из
                    // QMP — по ней видно, стоял ли он в паузе (`paused`).
                    note(SnapshotJournal.restoreStalled(stall))
                } else {
                    note(SnapshotJournal.restoreRefused(.engineRefused(reason)))
                }
                restoringChoice = nil
            }
            let kind: BootFailure.Kind = (error as? RestoreStall) != nil
                ? .acceleratorUnavailable("\(error)")
                : .engineExited(code: nil, signal: nil)
            bootFailed(BootFailure(kind: kind, detail: "\(error)"))
        }
    }

    /// Повторный прогон запуска после ошибки.
    ///
    /// - Parameter resetAutomaticBudget: ручной запуск («Перезапустить движок»)
    ///   снова даёт одну автоматическую попытку; автоматический перезапуск
    ///   бюджета не возвращает — иначе получился бы цикл.
    func restart(resetAutomaticBudget: Bool = true) async {
        cancelIdleStop()
        beginRecoveryIfNeeded(.coldBoot)
        // Автоматический перезапуск не должен превращаться в карусель стартов:
        // запуск #4 (14.12) дал пять OpenRC за 45 секунд после неудачного
        // сброса гостя. Ручной тап сбрасывает историю и пробует снова.
        if resetAutomaticBudget {
            automaticRestarts = 0
            engineRestartNote = nil
            guestStartTimes.removeAll()
            // Ручной перезапуск начинает с чистого журнала: прежний мог
            // остаться от упавшего движка. Автоматический, наоборот, журнал
            // сохраняет — в нём единственный след того, почему QMP умер и
            // почему остановка не удалась (файл уже открыт движком, и после
            // удаления строки уходят в никуда).
            //
            // Хвост уходящего файла сначала переносим в журнал текущего запуска:
            // иначе stderr QEMU прошлого запуска исчезал, и в списке запусков
            // оставались только шаги приложения.
            appendEngineLog()
            if let log = engineLogURL { try? FileManager.default.removeItem(at: log) }
        }
        // Прежний экземпляр мог остаться живым (пауза, зависшая загрузка), а
        // `host.start` при живом экземпляре возвращается сразу — без остановки
        // «Перезапустить» не запускал ничего, и среда оставалась мёртвой.
        //
        // Живой движок перезапускаем сбросом машины, а не новым `qemu_init`:
        // второй `qemu_init` в том же процессе QEMU зовёт abort() (крэш 13.12,
        // «ran out of space in drive_config_groups»). Мёртвый движок
        // останавливаем полностью — `stead_qemu_stop` выгружает библиотеку, и
        // следующий запуск начинается с чистых глобальных переменных движка.
        stopDockerWait()
        deferredPark = nil
        guard RestartGuard.allowsAutomaticRestart(starts: guestStartTimes, now: Date())
                || resetAutomaticBudget else {
            note(L("journal.restart.loop.suppressed"))
            engineState = .failed
            bootFailure = BootFailure(kind: .guestRebootLoop(starts: guestStartTimes.count + 1))
            loadError = coreText(bootFailure?.message ?? .text("boot.advice.restart"))
            bootTicker = nil
            return
        }
        let liveness = await host.engineLiveness()
        if liveness.everStarted, liveness.alive != true {
            // Движок уже запускался в этом процессе и умер. Раньше здесь был
            // тупик «закройте приложение»; теперь остановка принудительно
            // освобождает его поток и порты, и подъём пробуется заново.
            note(L("journal.restart.same.process"))
        }
        if liveness.alive == true {
            bootFailure = nil
            bootTicker = nil
            do {
                try await host.reset()
                guestStartTimes.append(Date())
                // Гость мог стоять на паузе после отказа: снимаем её, иначе
                // перезагрузка начнётся и сразу замрёт.
                try? await host.resume()
                note(L("journal.restart.guest.reset"))
                engineRestartNote = nil
                dockerVersion = nil
                engineState = .booting
                // Гость перезапущен: этапы считаются заново, второй OpenRC в
                // консоли — это начало нового подъёма, а не повтор.
                bootStageSeen = .kernel
                resetGuestBootTracking()
                bootStage = 2
                beginRun(L("run.restart.title"))
                beginBootAttempt()
                criticalSections.begin(.engineStart)
                waitForDocker()
                return
            } catch {
                note(L("journal.restart.reset.failed", error))
            }
        }
        do {
            try await host.stop()
            clearBootAttempt()
        } catch {
            // Движок не вышел за предел остановки: аварийный путь шва
            // завершает поток принудительно, но если и это не удалось —
            // следующая попытка снова попробует освободить порты.
            note(L("journal.docker.stop.failed", error))
        }
        parkedInBackground = .none
        launchStarted = false
        engineState = .stopped
        // Движка больше нет: его ответы готовности не значат.
        readiness.forget()
        daemonHealth.forget()
        bootFailure = nil
        bootTicker = nil
        dockerVersion = nil
        // Автоматический перезапуск не стирает журнал запусков: строки «почему
        // QMP не ответил» — то, ради чего человек смотрит «Диагностику».
        criticalSections.forceEnd(.engineStart)
        await startIfNeeded()
    }

    /// Порт, который QEMU пробрасывает на Docker API гостя.
    private let dockerPort = PortPicker.appDockerAPI

    // MARK: - Состояние машины: снимок вместо загрузки с нуля

    /// Строка на экран ровно в том виде, который просил владелец:
    /// «Восстановление недоступно: <причина>». `nil` — восстановление возможно.
    var snapshotNotice: String? {
        guard let diagnosis = snapshotDiagnosis, !diagnosis.isRestorable else { return nil }
        return diagnosis.notice.map(coreText)
    }

    /// Показывать ли причину на главном экране.
    ///
    /// Только когда прошлый запуск был: закрыл и открыл — единственный случай,
    /// когда человек ждёт восстановления. На первом запуске после установки
    /// восстанавливать было нечего, и баннер был бы шумом.
    var showsSnapshotNotice: Bool {
        guard hadPreviousRun, snapshotNotice != nil else { return false }
        // И на выключенной среде — до нажатия «Запустить», а не после: если
        // изменение ресурсов сделало снимок несовместимым, человек узнает об
        // этом заранее (п. 6 карточки t_f203c075).
        switch engineState {
        case .ready, .paused, .stopped: return true
        default: return false
        }
    }

    /// Технические причины — для «Подробностей»: формат, файл, байты.
    var snapshotDetails: String? {
        guard let diagnosis = snapshotDiagnosis, !diagnosis.isRestorable else { return nil }
        var lines = diagnosis.restoreBlockers.map { coreText($0.technical) }
        lines += diagnosis.saveBlockers.map { L("journal.save.blocker", coreText($0.technical)) }
        return lines.joined(separator: "\n")
    }

    /// Строки для экрана «Диагностика»: причина видна без открытия журнала
    /// запусков — в том числе после того, как приложение перезапустили.
    var snapshotDiagnosticLines: [String] {
        guard let diagnosis = snapshotDiagnosis else { return [] }
        var lines = [L("journal.restore.header")]
        if diagnosis.isRestorable {
            lines.append(L("journal.restore.state.present"))
        } else {
            for blocker in diagnosis.restoreBlockers {
                lines.append(L("journal.failure", coreText(blocker.technical)))
            }
        }
        for blocker in diagnosis.saveBlockers {
            lines.append(L("journal.save.blocker", coreText(blocker.technical)))
        }
        return lines
    }

    /// Каталог снимков: золотой и цепочка временных рядом с образами среды.
    private var snapshotLibrary: SnapshotLibrary? {
        guard let directory = GuestImage.guestDirectory() else { return nil }
        return SnapshotLibrary(directory: directory)
    }

    /// Обновить список снимков для экрана «Состояние».
    func refreshSnapshots() {
        snapshots = snapshotLibrary?.records() ?? []
    }

    /// Фоновая задача, под которой идут пауза гостя и съёмка состояния.
    ///
    /// Одна на весь уход в фон: система считает фоновое время по ней, и если
    /// просить его отдельно на паузу и на запись, между ними процесс успевают
    /// усыпить — тогда `.part` остаётся недописанным.
    private var snapshotBackgroundTask: UIBackgroundTaskIdentifier = .invalid

    /// Отпечаток сборки, движка и гостевого образа: по нему решается, можно ли
    /// продолжать снимок или изменилось то, с чем он снят.
    private var currentFingerprint: RuntimeFingerprint {
        RuntimeFingerprint(
            appVersion: (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0",
            qemuVersion: QEMUEngineHost.engineVersion,
            guestImageDigest: Self.guestStamp()
        )
    }

    /// Отпечаток гостя и набора образов: добавление или удаление образа в
    /// `Store/oci` меняет ISO-диск, и старый снимок больше не продолжает
    /// машину с тем же содержимым — его инвалидируем по stamp набора, а не
    /// сбрасываем всё VM.
    private static func guestStamp() -> String {
        let guest = GuestImage.bundleStamp()
        guard let images = ImageStore.imageSetStamp(), !images.isEmpty else { return guest }
        return "\(guest)|images:\(images)"
    }

    /// Логический размер диска данных в гигабайтах — часть отпечатка: снимок
    /// машины с диском другого размера не поднимется.
    private var dataDiskSizeGB: Int {
        guard let url = try? GuestImage.dataDiskURL(),
              let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return 0 }
        return size / (1 << 30)
    }

    /// Решает, восстанавливаться из снимка или грузиться с нуля, и говорит об
    /// этом в журнале запусков.
    ///
    /// Цепочка: последний успешный временный → предыдущий успешный временный →
    /// золотой → холодная загрузка. Каждая попытка и причина отказа пишутся в
    /// журнал (`snapshot.restore: temp-2 отказ (…) → пробую temp-1`).
    private func prepareRestoreSource() -> URL? {
        restoreStartedAt = nil
        restoredFromSnapshot = false
        restoringChoice = nil
        guard let library = snapshotLibrary else {
            note(SnapshotJournal.saveSkipped(.text("guest.dir.missing"), code: "no-directory"))
            return nil
        }
        _ = library.migrateLegacyIfNeeded()
        let removedStaging = library.cleanupStaging()
        var snapshotUnfinished = unfinishedSnapshotSeen || removedStaging > 0
        unfinishedSnapshotSeen = false
        // `.part` в каталоге среды — сирота оборванного снятия прежней сборки.
        // В новом формате недописанный файл живёт в скрытом staging-каталоге и
        // убирается `cleanupStaging()` выше; здесь — только остаток прошлого
        // формата, и его удаление должно быть видно в журнале.
        let legacy = SnapshotStore(directory: library.directory)
        if let partialBytes = legacy.removePartial() {
            note(SnapshotJournal.stalePartialRemoved(bytes: partialBytes))
            snapshotUnfinished = true
        }
        if let invalidation = library.reconcile(guestStamp: currentFingerprint.guestImageDigest) {
            note(SnapshotJournal.goldenInvalidated(
                old: invalidation.oldStamp,
                new: invalidation.newStamp
            ))
        }
        let candidates = library.restoreCandidates()
        if snapshotUnfinished && candidates.isEmpty {
            note(SnapshotJournal.unfinishedSnapshot())
        }
        for (index, candidate) in candidates.enumerated() {
            note(SnapshotJournal.restoreTry(name: candidate.name))
            let diagnosis = diagnoseSnapshot(named: candidate.name, library: library)
            if let blocker = diagnosis.primary {
                let next: LocalizedMessage
                if let nextRecord = candidates.dropFirst(index + 1).first {
                    next = nextRecord.kind == .golden
                        ? SnapshotJournal.restoreNextGolden()
                        : SnapshotJournal.restoreNext(name: nextRecord.name)
                } else {
                    next = SnapshotJournal.restoreNextCold()
                }
                note(SnapshotJournal.restoreRejected(
                    name: candidate.name,
                    reason: blocker.technical,
                    next: next
                ))
                if blocker.warrantsDiscard {
                    library.discard(named: candidate.name)
                }
                snapshotDiagnosis = diagnosis
                snapshots = library.records()
                continue
            }
            restoreStartedAt = Date()
            restoredFromSnapshot = true
            restoringChoice = RestoreChoice(
                name: candidate.name,
                kind: candidate.kind,
                url: library.store(named: candidate.name).stateURL
            )
            snapshotDiagnosis = diagnosis
            note(SnapshotJournal.restored(file: candidate.name))
            return restoringChoice?.url
        }
        let diagnosis = emptySnapshotDiagnosis(library)
        snapshotDiagnosis = diagnosis
        snapshots = library.records()
        if let blocker = diagnosis.primary {
            note(SnapshotJournal.coldBoot(blocker))
            note(SnapshotJournal.restoreRefused(blocker))
        }
        return nil
    }

    /// Восстановимся ли на следующем старте — по фактам, без запуска движка.
    private var restoreReadyForNextStart: Bool {
        guard let library = snapshotLibrary else { return false }
        return library.restoreCandidates().contains { record in
            diagnoseSnapshot(named: record.name, library: library).isRestorable
        }
    }

    /// Проверка одного снимка по фактам на диске.
    private func diagnoseSnapshot(named name: String, library: SnapshotLibrary) -> SnapshotDiagnosis {
        let store = library.store(named: name)
        let manifest = store.loadManifest()
        // Манифест есть, а не читается — это не «снимка нет», а повреждённый
        // отпечаток: разные причины, и обе должны называться по-своему.
        let manifestError: String? = (manifest == nil && store.manifestBytes != nil)
            ? L("journal.snapshot.unreadable")
            : nil
        let requests = diagnosisRequests
        return SnapshotGate.diagnose(
            capability: host.snapshotCapability,
            stateBytes: store.stateBytes,
            partialBytes: store.partialBytes,
            manifest: manifest,
            manifestError: manifestError,
            currentFingerprint: currentFingerprint,
            requestedMemoryMB: requests.memoryMB,
            requestedCPUCount: requests.cpuCount,
            requestedDiskSizeGB: dataDiskSizeGB,
            lastSaveFailure: snapshotAttemptStore(library).loadAttempt()?.failureReason,
            freeMB: Int(Self.freeBytes(at: library.directory) / 1_000_000),
            stateLooksValid: SnapshotStateFormat.looksLikeState(store.stateURL)
        )
    }

    /// Пустой диагноз: снимков нет вовсе — «сохранённого состояния ещё нет».
    private func emptySnapshotDiagnosis(_ library: SnapshotLibrary) -> SnapshotDiagnosis {
        SnapshotGate.diagnose(
            capability: host.snapshotCapability,
            stateBytes: nil,
            partialBytes: nil,
            manifest: nil,
            manifestError: nil,
            currentFingerprint: currentFingerprint,
            requestedMemoryMB: budget.guestMemoryMB,
            requestedCPUCount: GuestResources.fixedCPUCount,
            requestedDiskSizeGB: dataDiskSizeGB,
            lastSaveFailure: snapshotAttemptStore(library).loadAttempt()?.failureReason,
            freeMB: Int(Self.freeBytes(at: library.directory) / 1_000_000),
            stateLooksValid: false
        )
    }

    /// Только причины, мешающие сохранению (формат дисков и место).
    private func snapshotSaveDiagnosis(_ library: SnapshotLibrary) -> SnapshotDiagnosis {
        SnapshotGate.diagnose(
            capability: host.snapshotCapability,
            stateBytes: nil,
            partialBytes: nil,
            manifest: nil,
            manifestError: nil,
            currentFingerprint: currentFingerprint,
            requestedMemoryMB: budget.guestMemoryMB,
            requestedCPUCount: GuestResources.fixedCPUCount,
            requestedDiskSizeGB: dataDiskSizeGB,
            lastSaveFailure: nil,
            freeMB: Int(Self.freeBytes(at: library.directory) / 1_000_000),
            stateLooksValid: false
        )
    }

    private func snapshotAttemptStore(_ library: SnapshotLibrary) -> SnapshotStore {
        SnapshotStore(directory: library.rootURL)
    }

    private func writeSnapshotAttempt(_ attempt: SnapshotAttempt, library: SnapshotLibrary) {
        try? FileManager.default.createDirectory(at: library.rootURL, withIntermediateDirectories: true)
        snapshotAttemptStore(library).writeAttempt(attempt)
    }

    private func refreshSnapshotDiagnosis(_ library: SnapshotLibrary?) {
        guard let library else { return }
        if let first = library.restoreCandidates().first {
            snapshotDiagnosis = diagnoseSnapshot(named: first.name, library: library)
        } else {
            snapshotDiagnosis = emptySnapshotDiagnosis(library)
        }
        snapshots = library.records()
    }

    // MARK: - Кнопки сброса снимков

    /// Состояние кнопок сброса: этап, блокировка и человеческая ошибка.
    private(set) var snapshotReset = SnapshotResetState()

    /// Подпись этапа для строки статуса; `nil` — операция не идёт.
    var snapshotResetStage: String? {
        snapshotReset.stageTitle.map(coreText)
    }

    /// Причина отказа словами для человека под кнопками; `nil` — ошибки нет.
    var snapshotResetError: String? {
        snapshotReset.errorMessage.map(coreText)
    }

    /// Пока операция идёт, обе кнопки сброса недоступны.
    var isResettingSnapshots: Bool { snapshotReset.isRunning }

    /// «Сбросить временные снимки»: удалить все `temp-*` и вернуться к золотому
    /// (или холодно, если золотого нет). Данные в папках не трогаются.
    func resetTemporarySnapshots() async {
        guard snapshotReset.canStart else { return }
        snapshotReset.begin(.resettingTemporaries)
        guard let library = snapshotLibrary else {
            snapshotReset.fail(.noDirectory)
            return
        }
        cancelIdleStop()
        let removed = library.removeTemporaries()
        note(SnapshotJournal.resetTemporaries(removed: removed))
        snapshots = library.records()
        let ready = await restartEngineFromSnapshots()
        guard ready else {
            snapshotReset.fail(.engineNotReady)
            return
        }
        snapshotReset.succeed()
        refreshSnapshots()
    }

    /// «Сбросить всё и создать новый золотой»: удалить все снимки, холодно
    /// поднять Docker и после готовности снять новый золотой.
    func resetAllAndCreateGolden() async {
        guard snapshotReset.canStart else { return }
        snapshotReset.begin(.resettingTemporaries)
        guard let library = snapshotLibrary else {
            snapshotReset.fail(.noDirectory)
            return
        }
        cancelIdleStop()
        _ = library.removeAllSnapshots()
        note(SnapshotJournal.resetAll())
        snapshots = library.records()
        snapshotReset.advance(to: .creatingGolden)
        let ready = await restartEngineFromSnapshots()
        guard ready else {
            snapshotReset.fail(.engineNotReady)
            return
        }
        // Золотой снимается при первой готовности демона, до объявления
        // готовности. Если его нет — съёмка не удалась, и это надо сказать.
        guard library.hasValidGolden(guestStamp: currentFingerprint.guestImageDigest) else {
            snapshotReset.fail(.goldenNotCreated)
            return
        }
        snapshotReset.succeed()
        refreshSnapshots()
    }

    /// Погасить движок без съёмки временного снимка и поднять заново — уже по
    /// новому набору снимков (золотой или холодно).
    private func restartEngineFromSnapshots() async -> Bool {
        stopDockerWait()
        cancelIdleStop()
        let liveness = await host.engineLiveness()
        if liveness.alive == true {
            try? await host.stop()
        }
        appendEngineLog()
        parkedInBackground = .none
        engineState = .stopped
        readiness.forget()
        daemonHealth.forget()
        bootFailure = nil
        bootTicker = nil
        dockerVersion = nil
        enginePhase = nil
        restoringChoice = nil
        restoredFromSnapshot = false
        restoreStartedAt = nil
        await startIfNeeded()
        return await waitForEngineReady(timeout: 420)
    }

    /// Состояние машины изменили действием: следующий уход в фон обязан
    /// перезаписать снимок. Флаг ставится по факту работы в госте, а не по
    /// таймеру: гость пишет логи и без пользователя, и «прошло N секунд» давало
    /// бы запись 350 МБ на каждом уходе в фон.
    private func markGuestChanged(_ change: SnapshotFreshness.Change) {
        snapshotFreshness.changed(change)
    }

    /// Повод снятия временного снимка → слова для строки `snapshot.save`.
    private func snapshotJournalReason(_ reason: SnapshotReason) -> LocalizedMessage {
        switch reason {
        case .background:
            return .text("journal.snapshot.background")
        case .shutdown:
            return .text("journal.snapshot.shutdown")
        case .manual:
            return reason.message
        }
    }

    private func makeSnapshotManifest(
        kind: SnapshotKind,
        status: SnapshotStatus,
        reason: SnapshotReason?,
        bytes: Int64?,
        dockerVersion: String?
    ) -> SnapshotManifest {
        SnapshotManifest(
            // Золотой хранит только образ гостя: пользовательские образы на
            // него не влияют (они в vdc и подключаются отдельно).
            fingerprint: RuntimeFingerprint(
                appVersion: currentFingerprint.appVersion,
                qemuVersion: currentFingerprint.qemuVersion,
                guestImageDigest: kind == .golden
                    ? SnapshotStamp.guestOnly(currentFingerprint.guestImageDigest)
                    : currentFingerprint.guestImageDigest
            ),
            memoryMB: budget.guestMemoryMB,
            cpuCount: GuestResources.fixedCPUCount,
            diskSizeGB: dataDiskSizeGB,
            valid: status == .ok,
            disks: host.snapshotCapability.disks,
            stateBytes: bytes,
            kind: kind,
            status: status,
            reason: reason,
            dockerVersion: dockerVersion
        )
    }

    /// Снимает **временный** снимок: новый `temp-N` не перезаписывает ни
    /// золотой, ни прошлые временные. Запись идёт в скрытый staging-каталог и
    /// становится видимой только после дописанного файла и переименования.
    private func captureTemporarySnapshot(
        reason: SnapshotReason,
        backgroundTimeGranted: Bool,
        phase known: SnapshotCaptureGate.Phase? = nil
    ) async {
        guard let library = snapshotLibrary else {
            note(SnapshotJournal.saveSkipped(.text("guest.dir.missing"), code: "no-directory"))
            return
        }
        // Времени не дали — это не «снимали и не вышло», а «не начинали».
        guard backgroundTimeGranted else {
            let failure = SnapshotSaveFailure.backgroundExpired
            note(SnapshotJournal.saveFailed(failure))
            writeSnapshotAttempt(
                SnapshotAttempt(result: .skipped, reason: failure.technical, code: failure.rawValue),
                library: library
            )
            refreshSnapshotDiagnosis(library)
            return
        }
        let phase: SnapshotCaptureGate.Phase
        if let known {
            phase = known
        } else {
            phase = await capturePhase()
        }
        if let refusal = SnapshotCaptureGate.refusal(for: phase) {
            note(SnapshotJournal.saveSkipped(refusal.reason, code: refusal.code))
            writeSnapshotAttempt(
                SnapshotAttempt(result: .skipped, reason: refusal.reason, code: refusal.code),
                library: library
            )
            refreshSnapshotDiagnosis(library)
            return
        }
        let saveCheck = snapshotSaveDiagnosis(library)
        if let blocker = saveCheck.saveBlockers.first {
            note(SnapshotJournal.saveRefused(blocker))
            writeSnapshotAttempt(
                SnapshotAttempt(result: .skipped, reason: blocker.technical, code: blocker.code),
                library: library
            )
            snapshotDiagnosis = saveCheck
            return
        }

        let started = Date()
        note(SnapshotJournal.saveStarted(snapshotJournalReason(reason)))
        var attempt = 1
        let totalAttempts = 2
        while true {
            // Съёмка — критическая секция: пауза приложения во время `migrate`
            // подождёт её конца, а не оборвёт файл состояния на середине.
            criticalSections.begin(.snapshotSave)
            defer {
                criticalSections.end(.snapshotSave)
                applyDeferredParkIfNeeded()
            }
            let staging = library.beginTemporary(reason: reason)
            do {
                try await host.saveState(to: staging.partialURL)
                var manifest = makeSnapshotManifest(
                    kind: .temporary,
                    status: .ok,
                    reason: reason,
                    bytes: nil,
                    dockerVersion: dockerVersion
                )
                manifest.createdAt = Date()
                let result = try library.commitTemporary(staging: staging, manifest: manifest)
                let bytes = result.record.bytes
                let seconds = Date().timeIntervalSince(started)
                writeSnapshotAttempt(
                    SnapshotAttempt(result: .saved, reason: nil, bytes: bytes, seconds: seconds),
                    library: library
                )
                snapshotFreshness.saved()
                note(SnapshotJournal.saved(file: result.record.name, bytes: bytes, seconds: seconds))
                for evicted in result.evicted {
                    note(SnapshotJournal.temporaryEvicted(name: evicted))
                }
                break
            } catch {
                let typed = error as? SnapshotSaveError
                let failure = typed?.failure
                    ?? (error as? SnapshotCommitError)?.failure
                    ?? .unknown
                let detail: LocalizedMessage = typed?.detail.map { .untranslated($0) } ?? .of(error)
                let failedManifest = makeSnapshotManifest(
                    kind: .temporary,
                    status: .failed,
                    reason: reason,
                    bytes: nil,
                    dockerVersion: dockerVersion
                )
                if let failed = library.abortTemporary(staging: staging, manifest: failedManifest) {
                    note(SnapshotJournal.temporaryFailed(name: failed.name, reason: failure.technical))
                } else {
                    note(SnapshotJournal.saveFailed(failure, detail: detail))
                }
                writeSnapshotAttempt(
                    SnapshotAttempt(
                        result: .failed,
                        reason: failure.technical,
                        code: failure.rawValue,
                        bytes: nil
                    ),
                    library: library
                )
                let elapsed = Date().timeIntervalSince(started)
                if SnapshotRetry.shouldRetry(
                    failure,
                    alreadyRetried: attempt >= totalAttempts,
                    remainingBackgroundSeconds: Self.backgroundTimeRemaining,
                    attemptSeconds: elapsed
                ) {
                    attempt += 1
                    note(SnapshotJournal.saveRetry(failure, attempt: attempt, of: totalAttempts))
                    continue
                }
                note(SnapshotJournal.saveFailed(failure, detail: detail))
                break
            }
        }
        refreshSnapshotDiagnosis(library)
    }

    /// Снимает **золотой** снимок: один раз после первой готовности Docker или
    /// после смены образа гостя. Прежний золотой удаляется только после
    /// успешной записи нового.
    private func captureGoldenSnapshot(
        dockerVersion version: String?,
        phase known: SnapshotCaptureGate.Phase? = nil
    ) async {
        guard let library = snapshotLibrary else {
            note(SnapshotJournal.saveSkipped(.text("guest.dir.missing"), code: "no-directory"))
            return
        }
        let phase: SnapshotCaptureGate.Phase
        if let known {
            phase = known
        } else {
            phase = await capturePhase()
        }
        if let refusal = SnapshotCaptureGate.refusal(for: phase) {
            note(SnapshotJournal.saveSkipped(refusal.reason, code: refusal.code))
            writeSnapshotAttempt(
                SnapshotAttempt(result: .skipped, reason: refusal.reason, code: refusal.code),
                library: library
            )
            refreshSnapshotDiagnosis(library)
            return
        }
        let saveCheck = snapshotSaveDiagnosis(library)
        if let blocker = saveCheck.saveBlockers.first {
            note(SnapshotJournal.saveRefused(blocker))
            writeSnapshotAttempt(
                SnapshotAttempt(result: .skipped, reason: blocker.technical, code: blocker.code),
                library: library
            )
            snapshotDiagnosis = saveCheck
            return
        }

        let started = Date()
        note(SnapshotJournal.saveStarted(.text("journal.snapshot.base.point")))
        let staging = library.beginGolden()
        do {
            try await host.saveState(to: staging.partialURL)
            var manifest = makeSnapshotManifest(
                kind: .golden,
                status: .ok,
                reason: nil,
                bytes: nil,
                dockerVersion: version
            )
            manifest.createdAt = Date()
            try library.commitGolden(staging: staging, manifest: manifest)
            let bytes = library.goldenStore.stateBytes ?? 0
            let seconds = Date().timeIntervalSince(started)
            writeSnapshotAttempt(
                SnapshotAttempt(result: .saved, reason: nil, bytes: bytes, seconds: seconds),
                library: library
            )
            snapshotFreshness.saved()
            note(SnapshotJournal.saved(file: SnapshotLibrary.goldenName, bytes: bytes, seconds: seconds))
            note(SnapshotJournal.goldenCreated(
                stamp: currentFingerprint.guestImageDigest,
                dockerVersion: version
            ))
        } catch {
            let typed = error as? SnapshotSaveError
            let failure = typed?.failure
                ?? (error as? SnapshotCommitError)?.failure
                ?? .unknown
            let detail: LocalizedMessage = typed?.detail.map { .untranslated($0) } ?? .of(error)
            library.cleanupStaging()
            writeSnapshotAttempt(
                SnapshotAttempt(
                    result: .failed,
                    reason: failure.technical,
                    code: failure.rawValue,
                    bytes: nil
                ),
                library: library
            )
            note(SnapshotJournal.saveFailed(failure, detail: detail))
        }
        refreshSnapshotDiagnosis(library)
    }

    /// В каком состоянии движок сейчас — по фактам, а не по флагу.
    ///
    /// `.ready` спрашиваем живьём: `/version` и список контейнеров. Пауза
    /// отвечает по истории (`dockerVersion != nil`), потому что остановленный
    /// гость не ответит ни на что, — но если демон ни разу не отвечал до
    /// паузы, пауза была посреди загрузки, и снимать нечего.
    ///
    /// Всё остальное (`booting`, `preparing`, `stopped`, `failed`) — ещё не
    /// приговор: состояние могло быть понижено намерением, а демон при этом
    /// отвечает (дефект 14.12, #110: «пропущен — код=engine-not-ready; Docker
    /// не готов (booting)» через шесть минут после `docker: 29.10.2`). Поэтому
    /// при подтверждённой когда-либо готовности спрашиваем демона живьём:
    /// отказ называется `docker-not-answering`, а `engine-not-ready` остаётся
    /// только для случая, когда демон не отвечал ни разу за жизнь движка.
    private func capturePhase() async -> SnapshotCaptureGate.Phase {
        switch engineState {
        case .ready:
            let answers = await probeDocker() != nil
            guard answers else { return .ready(dockerAnswers: false, containersReadable: false) }
            let readable = (try? await host.containers()) != nil
            return .ready(dockerAnswers: true, containersReadable: readable)
        case .paused:
            return .paused(wasReady: dockerVersion != nil)
        default:
            guard readiness.everAnswered else {
                return .notReady(state: engineState.rawValue)
            }
            let answers = await probeDocker() != nil
            guard answers else { return .ready(dockerAnswers: false, containersReadable: false) }
            let readable = (try? await host.containers()) != nil
            return .ready(dockerAnswers: true, containersReadable: readable)
        }
    }

    /// Сколько фонового времени осталось. `nil` — система не сообщает (не iOS)
    /// или запас уже посчитан как бесконечный (`backgroundTimeRemaining`).
    ///
    /// Нужно правилу повтора: второй заход имеет смысл только тогда, когда в
    /// остатке помещается целая съёмка, иначе он гарантированно оставит `.part`.
    private static var backgroundTimeRemaining: Double? {
        #if canImport(UIKit)
        let remaining = UIApplication.shared.backgroundTimeRemaining
        return remaining.isFinite ? remaining : nil
        #else
        return nil
        #endif
    }

    /// Просит у системы фоновое время на паузу гостя и запись состояния.
    ///
    /// `false` — времени не дали. Тогда съёмка не начинается вовсе, и в журнале
    /// стоит `код=bg-expired`, а не «не удалось» без причины.
    private func beginSnapshotBackgroundTask() -> Bool {
        #if canImport(UIKit)
        guard snapshotBackgroundTask == .invalid else { return true }
        snapshotBackgroundTask = UIApplication.shared.beginBackgroundTask(
            withName: "stead-park-snapshot"
        ) { [weak self] in
            // Время кончилось: сказать об этом журналу и вернуть просьбу, иначе
            // система добьёт приложение за просроченную фоновую задачу.
            Task { @MainActor in
                self?.note(L("journal.background.time.out"))
                self?.endSnapshotBackgroundTask()
            }
        }
        if snapshotBackgroundTask == .invalid {
            note(L("journal.background.no.time"))
        }
        return snapshotBackgroundTask != .invalid
        #else
        return true
        #endif
    }

    private func endSnapshotBackgroundTask() {
        #if canImport(UIKit)
        guard snapshotBackgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(snapshotBackgroundTask)
        snapshotBackgroundTask = .invalid
        #endif
    }

    /// После восстановления контейнеры обязаны быть остановлены: гость
    /// продолжил работу с того места, где его сняли, и контейнеры в нём
    /// считают себя запущенными. Данные при остановке не теряются.
    private func stopContainersAfterRestore() async {
        guard restoredFromSnapshot else { return }
        restoredFromSnapshot = false
        do {
            let running = try await host.containers().filter { $0.state.isRunning }
            guard !running.isEmpty else {
                note(L("journal.restore.no.containers"))
                return
            }
            note(L("journal.restore.stopping", running.count))
            for container in running {
                try? await host.stopOnly(containerID: container.id, graceSeconds: 5)
            }
        } catch {
            note(L("journal.restore.list.failed", error))
        }
        await refreshEngineState()
    }


    /// Состояние ожидания, которое видно на экране: спиннер и текст.
    var enginePhase: String?

    /// Секундомеры подъёма: пока идёт ожидание демона, здесь опорные метки.
    ///
    /// Цифра на экране считается от них («сейчас − метка») и обновляется своим
    /// таймером во вью. Опрос демона лишь сдвигает метки, а идёт он раз в 3 с:
    /// раньше подпись тикала ровно с его частотой — секундомер шёл рывками
    /// (дефект 13.12).
    private(set) var bootTicker: BootTicker?

    /// Метка для тикающей подписи: `nil` — секунды сейчас не показываются
    /// (нет ожидания демона, среда готова или отказала).
    var bootTickAnchor: Date? { bootTicker?.tickAnchor }

    /// Версия Docker API, которую отдал демон. nil — он ещё не ответил.
    private(set) var dockerVersion: String?
    /// Последняя известная версия Docker: переживает остановку движка и
    /// перезапуск приложения (`UserDefaults`). По ней экран «О программе»
    /// показывает версию, даже когда среда выключена.
    private(set) var lastKnownDockerVersion: String?
    private static let lastDockerVersionDefaultsKey = "steadLastDockerVersion"

    /// Запомнить версию Docker, которую назвал демон.
    private func rememberDockerVersion(_ version: String) {
        guard !version.isEmpty else { return }
        lastKnownDockerVersion = version
        UserDefaults.standard.set(version, forKey: Self.lastDockerVersionDefaultsKey)
    }

    /// Строка баннера над списком, пока среда не готова к работе. В карточках
    /// контейнеров её нет: среда одна на приложение (`t_c2846e49`).
    ///
    /// Секунды считаются на момент показа (`now`), а не берутся из состояния,
    /// которое обновляет опрос: иначе цифра шла бы рывками раз в 3 секунды.
    /// Счётчик не имеет права и молчать до бесконечности: как только прогресса
    /// нет дольше ``BootWatch/Limits/stallLimit``, строка меняется на
    /// «нет ответа N с…» — по ней видно, что приложение не просто «работает».
    func engineLoadingLabel(at now: Date) -> String {
        if engineState == .failed {
            if let failure = bootFailure { return L("error.docker.start.failed", coreText(failure.headline)) }
            return L("engine.not.raised")
        }
        if engineState == .paused { return L("engine.paused") }
        // Пока идёт автоматический перезапуск, секунды загрузки ничего не
        // объясняют: человек должен видеть, что происходит и сколько ждать.
        if let restart = engineRestartNote { return restart }
        guard let ticker = bootTicker else { return L("engine.loading") }
        return coreText(ticker.bannerText(at: now))
    }

    /// Сколько ждём `dockerd`. Гость идёт под интерпретатором TCI: загрузка
    /// ядра и initramfs, монтирование образа, openrc и инициализация dockerd
    /// занимают около двух минут (замеры: 110 с и 127 с), на медленном
    /// устройстве — заметно больше. Предел ожидания и признак вставшей
    /// загрузки считает ``BootWatch``: экран не крутит секунды бесконечно.
    ///
    /// Пороги можно уменьшить аргументами запуска (`-steadBootStallSeconds`,
    /// `-steadBootHardSeconds`): так проверяется срабатывание сторожа на
    /// устройстве без честного трёхминутного зависания. Значения попадают в
    /// журнал запуска — по логу видно, что дело было в проверке, а не в среде.
    private var bootWatchLimits: BootWatch.Limits {
        // Восстановление из снимка ждёт демона иначе: гость уже загружен, но
        // `dockerd` после `-incoming` разбирает своё состояние (51 с в замере
        // 13.12). Пороги по умолчанию сказали бы «нет ответа» на 60-й секунде
        // там, где всё идёт своим ходом.
        var limits = restoreStartedAt != nil ? BootWatch.Limits.restoring : BootWatch.Limits()
        let defaults = UserDefaults.standard
        let stall = defaults.integer(forKey: "steadBootStallSeconds")
        let hard = defaults.integer(forKey: "steadBootHardSeconds")
        if stall > 0 { limits.stallLimit = TimeInterval(stall) }
        if hard > 0 { limits.hardLimit = TimeInterval(hard) }
        return limits
    }

    /// Почему среда не поднялась: причина словами для баннера и «Подробнее».
    /// `nil` — отказа нет (ждём, готово или ещё не начинали).
    private(set) var bootFailure: BootFailure?

    /// Этап подъёма для сторожа: смена этапа — признак прогресса.
    /// 0 — готовим образ, 1 — движок запущен, 2 — ждём демон.
    private var bootStage = 0

    /// Этап загрузки по консоли гостя (ядро → openrc → containerd → dockerd).
    /// Идёт только вперёд и сбрасывается на новый подъём: сторож считает тишину
    /// **этапа**, а подпись называет его словами (``BootStage``).
    private var bootStageSeen: BootStage = .kernel

    /// Идёт ли фоновый импорт образов с ro-диска: dockerd уже может отвечать,
    /// а образ из хранилища ещё подключается — запуск контейнера ждёт его, а не
    /// падает с «нет образа».
    private var backgroundImportRunning = false

    /// Счётчик стартов гостя по консоли: второй старт останавливает цикл
    /// перезагрузок, а не ждёт трёх минут тишины.
    private var guestBoots = GuestBoots()

    /// Смещение прочитанного в `console.log`: старты считаются по новым
    /// строкам, чтобы старые загрузки из окна не давали ложных срабатываний.
    private var consoleDeltaOffset: UInt64 = 0
    /// Недописанная строка консоли между чтениями.
    private var consolePartialLine = ""
    /// Сколько стартов уже имеет записанный в журнал хвост ядра.
    private var kernelTailLoggedStarts = 0

    /// Задача ожидания демона. Держим её, чтобы уход в фон её отменял:
    /// брошенный цикл застывает в запросе и оставляет на экране
    /// «среда загружается · 0 с» навсегда.
    private var dockerWaitTask: Task<Void, Never>?

    /// Что сделали с гостем, пока приложение было в фоне. Возврат решает по
    /// этому: снять паузу, поднять среду заново или ничего не делать.
    private enum BackgroundPark {
        case none
        case paused
        case unloaded
    }

    private var parkedInBackground: BackgroundPark = .none

    /// Что приложение не может паузировать прямо сейчас.
    ///
    /// Залипуха (запуск #4): уход в фон во время `.booting` отдавал `.none`, и
    /// гость продолжал работать без CPU, пока iOS держал процесс — отсюда
    /// `soft lockup` на 393 с. Теперь пауза откладывается до конца критической
    /// секции и применяется, как только секция закрылась.
    private var criticalSections = CriticalSections()

    /// Отложенная пауза: уход в фон (или `.inactive`) пришёлся на критическую
    /// секцию. `nil` — откладывать нечего.
    private enum DeferredPark: Equatable {
        case inactive
        case background
    }

    private var deferredPark: DeferredPark?

    /// Фоновое время, выданное на этот уход: нужно отложенной паузе, чтобы
    /// снимок после неё честно знал, есть ли ещё время.
    private var backgroundTimeGranted = false

    /// Очередь импорта при готовности среды не запускалась, потому что
    /// приложение ушло в фон: запустим при возврате.
    private var importsDeferredWhileBackground = false

    /// Моменты стартов/сбросов гостя в этом запуске приложения — для
    /// ``RestartGuard``: цикл из пяти стартов за 45 с должен быть остановлен.
    private var guestStartTimes: [Date] = []

    /// Сколько автоматических перезапусков движка уже сделано. Предел —
    /// ``BootResume/AutoRestart``: второй дал бы карусель «отказ → перезапуск».
    private var automaticRestarts = 0

    /// Строка на экране, пока идёт автоматический перезапуск.
    private var engineRestartNote: String?

    /// Идёт пауза ``BootBanner`` после возврата из фона: прогресс подъёма не
    /// рисуется, хотя `engineState` уже `.booting`. Без неё баннер мигал на
    /// 301 мс у полностью рабочей среды (замер 13.12, `qemu.log`).
    private(set) var bootProgressQuiet = false
    private var bootProgressQuietTask: Task<Void, Never>?

    /// Показывать ли на экране, что среда поднимается (баннер над списком).
    var engineProgressVisible: Bool {
        BootBanner.isVisible(state: engineState, quiet: bootProgressQuiet)
    }

    /// Прогресс скрыт на время возврата из фона: гость снимается с паузы, а
    /// демон отвечает через десятые доли секунды. Если за паузу он не
    /// ответил — прогресс появляется сам, с секундами: это настоящая загрузка.
    private func holdBootProgressAfterReturn() {
        bootProgressQuietTask?.cancel()
        bootProgressQuiet = true
        note(BootBanner.quietLabel())
        bootProgressQuietTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(BootBanner.quietMilliseconds))
            guard !Task.isCancelled else { return }
            self?.bootProgressQuiet = false
            self?.bootProgressQuietTask = nil
        }
    }

    /// Настоящий подъём среды: прогресс показывается сразу, без паузы.
    private func showBootProgressNow() {
        bootProgressQuietTask?.cancel()
        bootProgressQuietTask = nil
        bootProgressQuiet = false
    }

    /// Запускает ожидание демона одной задачей, не задерживая вызывающего:
    /// `startIfNeeded` больше не висит десятки минут в ожидании ответа.
    private func waitForDocker() {
        stopDockerWait()
        dockerWaitTask = Task { [weak self] in
            await self?.checkDocker()
        }
    }

    private func stopDockerWait() {
        dockerWaitTask?.cancel()
        dockerWaitTask = nil
    }

    /// Замораживает секундомер подъёма на время фона: гость стоит, и цифра
    /// стоит — на накопленном значении, а не на нуле и не рывком потом.
    ///
    /// Тишина тоже замирает: «нет ответа» не должно набегать за погашенный
    /// экран, где прогресса не бывает по определению.
    private func freezeBootTicker() {
        let frozenAt = Date()
        bootTicker?.timer.pause(at: frozenAt)
        bootTicker?.progressAt = frozenAt
    }

    /// Опрос демона отменён уходом в фон, а среда ещё грузится: без новой
    /// задачи `.booting` не может ни стать `.ready`, ни упасть по ``BootWatch``.
    private func restartDockerWaitIfBooting() {
        guard BootResume.shouldRestartWait(
            guest: engineState, waitIsRunning: dockerWaitTask != nil
        ) else { return }
        note(L("journal.return.still.loading"))
        waitForDocker()
    }

    /// Ровно один автоматический холодный перезапуск, когда после возврата на
    /// экран QMP не ожил: пауза `.booting` встала, а снять её нечем (`connect()`
    /// к монитору отбивается мгновенно, три попытки подряд — замер 13.12).
    ///
    /// Второго не будет: карусель «перезапуск → отказ → перезапуск» хуже
    /// честного отказа с кнопкой. Ручной «Перезапустить движок» снова даёт одну
    /// автоматическую попытку (`restart()` сбрасывает бюджет).
    private func restartAutomaticallyIfAllowed() async -> Bool {
        let policy = BootResume.AutoRestart()
        guard policy.mayRestart(used: automaticRestarts) else { return false }
        automaticRestarts += 1
        engineRestartNote = policy.label(attempt: automaticRestarts)
        note(L("journal.return.qmp.dead", automaticRestarts, BootResume.AutoRestart.limit))
        engineState = .preparing
        loadError = nil
        bootTicker = nil
        dockerVersion = nil
        await restart(resetAutomaticBudget: false)
        return true
    }

    /// Спрашивает у гостя версию Docker API, пока она не ответит.
    /// Пока ждём, крутится индикатор: иначе экран выглядит зависшим.
    ///
    /// Кроме ответа демона на каждом шаге спрашиваются признаки жизни: жив ли
    /// поток движка, растут ли `qemu.log` и консоль гостя, не сменился ли этап,
    /// и нет ли в логах известного фатального отказа. Первое же «нет» — это
    /// `failed` с причиной, а не ещё один круг молчаливого счётчика.
    func checkDocker() async {
        let limits = bootWatchLimits
        let resumedAt = Date()
        // Секундомер ожидания живёт в модели: так он переживает паузу в фоне —
        // после возврата счёт продолжается с накопленного, а не с нуля.
        if bootTicker == nil {
            bootTicker = BootTicker(
                timer: Stopwatch(startedAt: resumedAt),
                progressAt: resumedAt,
                stallLimit: limits.stallLimit,
                attempt: 1,
                mode: restoreStartedAt != nil ? .restoring : .loading,
                stage: bootStageSeen
            )
        } else {
            bootTicker?.timer.resume(at: resumedAt)
            bootTicker?.stallLimit = limits.stallLimit
            bootTicker?.mode = restoreStartedAt != nil ? .restoring : .loading
            bootTicker?.stage = bootStageSeen
        }
        // Сторож получает старт, сдвинутый на уже накопленное время: его
        // пределы и цифра на экране обязаны говорить об одном и том же.
        var watch = BootWatch(
            started: resumedAt.addingTimeInterval(-(bootTicker?.timer.elapsed(at: resumedAt) ?? 0)),
            limits: limits
        )
        var attempts = 0
        if limits.stallLimit != BootWatch.Limits().stallLimit
            || limits.hardLimit != BootWatch.Limits().hardLimit {
            note(L("journal.watchdog.thresholds", Int(limits.stallLimit), Int(limits.hardLimit)))
        }
        // Хвост прошлого запуска не считаем: `qemu.log` дописывается, и старая
        // ошибка иначе «опознавалась» бы в каждом новом подъёме.
        let logBaseline = QEMUEngineHost.engineLogSize() ?? 0
        var lastLoggedSilence = -1
        while true {
            if Task.isCancelled {
                // Приложение ушло в фон: гость стоит, и счётчик активной
                // загрузки замирает на накопленном. После возврата он
                // продолжается с этого же значения — не рывком и не с нуля.
                freezeBootTicker()
                return
            }
            attempts += 1
            let now = Date()
            sampleBootMemory(at: now)
            let liveness = await host.engineLiveness()
            // `alive == nil` — движок ещё не заведён; это не смерть.
            let alive = liveness.alive ?? true
            let consoleSize = consoleLogSize()
            updateBootStage(from: consoleLines())
            if let failure = observeGuestBoots() {
                bootFailed(failure)
                return
            }
            watch.observe(
                BootWatch.Sample(
                    engineAlive: alive,
                    progress: BootWatch.Progress(
                        consoleSize: consoleSize,
                        // Рост `qemu.log` НЕ считаем прогрессом: шов движка
                        // перенаправляет в этот файл stdout/stderr всего
                        // приложения, и сетевые жалобы iOS пишут туда строки
                        // каждую секунду. На замерзании гостя (QMP `stop`)
                        // счётчик тогда «видел прогресс» 192 с подряд, а
                        // экран честно не падал. Лог остаётся уликой — его
                        // разбирает `engineTrouble`.
                        engineLogSize: nil,
                        stage: bootStageSeen,
                        dockerAnswered: dockerVersion != nil
                    )
                ),
                at: now
            )

            // Метки для подписи на экране: сколько ждём демона и с какого
            // момента нет прогресса. Цифру по ним считает и тикает вью раз в
            // секунду, а опрос приходит раз в три и метки только сдвигает.
            if var ticker = bootTicker {
                // Тишина считается от возврата на экран, если прогресса после
                // него ещё не было: в фоне прогресса не бывает по определению,
                // и «нет ответа» не должно набегать за погашенный экран.
                ticker.progressAt = max(watch.lastProgressAt, resumedAt)
                ticker.attempt = attempts
                ticker.stage = bootStageSeen
                bootTicker = ticker
            }

            switch watch.verdict(at: now, engineAlive: alive) {
            case .failed(let failure):
                bootFailed(failure)
                return
            case .stalled(let seconds, let silent):
                // Слова и цифру на экране собирает `bootTicker` на момент
                // показа; здесь только журнал — по нему видно историю.
                if silent != lastLoggedSilence {
                    lastLoggedSilence = silent
                    note(L("journal.watchdog.no.progress", silent, seconds))
                }
            case .waiting:
                lastLoggedSilence = -1
            }

            // Пока ждём — показываем последнюю строку консоли гостя: видно,
            // что ядро дошло, OpenRC стартует и на чём всё стоит.
            if attempts % 3 == 0 {
                appendConsoleTail()
                // Застой ядра гостя при загрузке — дефект (карточка
                // `t_23e0fe3e`): называем его в журнале, а не ждём таймаута.
                noteGuestStalls()
            }

            // Известный отказ в логах движка и в консоли гостя разбираем сразу:
            // ждать тайм-аута, когда причина уже написана, — та же тишина.
            if let failure = engineTrouble(sinceLogOffset: logBaseline) {
                bootFailed(failure)
                return
            }

            if let version = await probeDocker() {
                // Восстановление закончилось готовностью демона: это и есть
                // замер «перезаход до ready».
                let cameFromRestore = restoreStartedAt != nil
                let restoredName = restoringChoice?.name
                if let started = restoreStartedAt {
                    restoreStartedAt = nil
                    let seconds = Int(Date().timeIntervalSince(started))
                    note(SnapshotJournal.restoreSucceeded(
                        file: restoredName ?? SnapshotFiles.stateName,
                        seconds: seconds
                    ))
                    if let restoredName {
                        note(SnapshotJournal.restoreNamedOK(name: restoredName))
                    }
                    let record = RunRecord.restore(seconds: seconds)
                    note(record.line(render: coreText))
                    note(record.detailsLine(render: coreText))
                }
                // Золотой снимок создаётся один раз — когда движок впервые
                // ответил, — и временные его не перезаписывают. Нет золотого
                // (первый запуск, сброс или смена образа гостя) — снимаем до
                // объявления готовности: съёмка держит VCPU 4–5 с, и «готово»
                // раньше неё было бы неправдой. Если золотой уже есть, после
                // восстановления писать нечего.
                if let library = snapshotLibrary {
                    let stamp = currentFingerprint.guestImageDigest
                    if library.hasValidGolden(guestStamp: stamp) {
                        if cameFromRestore {
                            note(SnapshotJournal.saveSkippedRestored())
                        } else {
                            note(SnapshotJournal.goldenKept())
                        }
                    } else {
                        let containersReadable = (try? await host.containers()) != nil
                        await captureGoldenSnapshot(
                            dockerVersion: version,
                            phase: .ready(dockerAnswers: true, containersReadable: containersReadable)
                        )
                    }
                }
                logBootMemoryProfile(at: Date())
                clearBootAttempt()
                bootMemoryProfile.reset()
                restoringChoice = nil
                bootTicker = nil
                engineRestartNote = nil
                bootFailure = nil
                dockerVersion = version
                rememberDockerVersion(version)
                dockerLastOKAt = now
                // Гость из снимка: его работающие контейнеры останавливаются
                // сразу после готовности. Флаг держит подъём по требованию, пока
                // они не остановлены, — иначе «Запустить» пошло бы параллельно
                // с этой остановкой (раньше восстановление шло при открытии
                // приложения, до действий человека, и гонки не было).
                if cameFromRestore { isSettlingRestore = true }
                markResourcesWorking(startingResources ?? budget.resources)
                engineState = .ready
                note("docker: \(version)")
                markConfigured()
                criticalSections.end(.engineStart)
                if cameFromRestore {
                    await stopContainersAfterRestore()
                    isSettlingRestore = false
                }
                // Шлюз готовности: демон ответил, но интерфейс откроется только
                // когда собраны контейнеры, образы, очередь импорта и операции.
                if readinessGate.isBlocked {
                    await collectReadinessState()
                }
                // Если приложение ушло в фон, пока шёл подъём, пауза ждала
                // готовности (``ScenePark/Action/deferPause``): ставим её
                // теперь, до снимка и очереди импорта, иначе гость работал бы
                // в фоне без CPU (soft lockup, запуск #4).
                if isSuspended || !isOnScreen {
                    importsDeferredWhileBackground = true
                    applyDeferredParkIfNeeded()
                    return
                }
                // Среда готова: забираем из хранилища iPhone образы, которых в
                // ней нет (скачанные при выключенном движке). Список образов
                // сначала обновляем — иначе очередь импортировала бы то, что
                // уже загружено вчерашней сессией.
                Task { [weak self] in
                    await self?.refreshEngineState()
                    await self?.prepareGroupNetworks()
                    await self?.importQueuedImagesAtEngineStart()
                    self?.resumeInterruptedImports()
                    if self?.importsDeferredWhileBackground == true {
                        self?.importsDeferredWhileBackground = false
                        await self?.importQueuedImagesAtEngineStart()
                    }
                    // Запуск отменили, пока движок ещё поднимался: отсчёт простоя
                    // начинается теперь, когда он готов (окно 60 с).
                    if self?.idleStopWhenReady == true {
                        self?.idleStopWhenReady = false
                        await self?.scheduleIdleStop()
                    }
                }
                return
            }
            do {
                try await Task.sleep(nanoseconds: 3_000_000_000)
            } catch {
                // Отмена — это уход в фон, а не ошибка: цифра замирает, чтобы
                // продолжиться с этого же значения после возврата.
                freezeBootTicker()
                return
            }
        }
    }

    /// Размер `console.log` гостя: по нему видно, что загрузка идёт, а не
    /// встала. `nil` — файла нет, и о молчании судить не по чему.
    private func consoleLogSize() -> UInt64? {
        guard let url = GuestImage.guestDirectory()?.appendingPathComponent("console.log"),
              let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize, size >= 0 else { return nil }
        return UInt64(size)
    }

    /// Один запрос к Docker API. Это же и есть единственная проба готовности:
    /// ответ записывается в ``DaemonReadiness``, отказ — тоже.
    ///
    /// Таймаут короткий: под интерпретатором TCI гость отвечает медленно, но
    /// запрос, который не вернулся за минуты, держит строку «среда
    /// загружается · N с» на одном числе — снаружи это выглядит зависанием.
    /// Неудачный запрос ничего не ломает: следующий пойдёт через 5 с.
    private func probeDocker() async -> String? {
        guard let url = URL(string: "http://127.0.0.1:\(dockerPort)/version") else { return nil }
        var request = URLRequest(url: url)
        // Короткий предел: это запрос к 127.0.0.1 через проброс QEMU, а не в
        // сеть. При 15 с первый же проба висела дольше, чем шёл цикл, и
        // счётчик на экране двадцать секунд показывал «загрузка · 0 с».
        request.timeoutInterval = DockerCallLimits.version
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            let text = String(decoding: data, as: UTF8.self)
            if let range = text.range(of: "\"Version\":\"[^\"]*\"", options: .regularExpression) {
                // `"Version":"1.57"` → `1.57`: бейдж показывает версию API,
                // а не кусок JSON.
                let version = String(text[range])
                    .split(separator: ":")
                    .last
                    .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
                // Ответ демона — единственный факт, который делает среду
                // готовой; запоминаем его до любых решений о состоянии.
                readiness.answered(version: version ?? L("journal.readiness.no.version"))
                if let version { rememberDockerVersion(version) }
                daemonHealth.answered()
                return version
            }
            readiness.answered(version: L("journal.readiness.no.version"))
            daemonHealth.answered()
            return L("journal.readiness.no.version")
        } catch {
            // Демон не ответил. Готовность это ещё не отменяет (отменить её
            // может только следующий ответ), но понизить состояние разрешает.
            readiness.refused()
            recordDaemonRefusal(error)
            return nil
        }
    }

    /// Отказ демона: считается по порогу и называется в журнале попыткой.
    ///
    /// В журнал идёт `docker: проверка не прошла (попытка 1/3, причина)`, а не
    /// мгновенное «не отвечает»: пока порог не пройден, строка состояния
    /// остаётся прежней. Отказ внутри той же неудачи (обновления списка идут
    /// пачкой) не считается вовсе — это одно залипание, а не три.
    private func recordDaemonRefusal(_ error: Error) {
        // Отмена — это уход в фон, а не молчание демона (`-999`): иначе фон
        // набирал бы тревогу за движения, которых не было.
        guard !Self.isCancellation(error) else { return }
        // Пока среда поднимается, демона ещё нет — это «Запускается…» по
        // состоянию движка, а не отказ работающего демона.
        guard engineState == .ready else { return }
        guard let attempt = daemonHealth.refused().journalAttempt else { return }
        note(L("journal.docker.probe.failed", attempt.attempt, attempt.of, Self.daemonFailureCause(error)))
    }

    /// Причина молчания демона словами: таймаут, обрыв связи или техническая
    /// строка ошибки, если назвать её по-человечески нечем.
    private static func daemonFailureCause(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorTimedOut:
                return L("journal.docker.probe.timeout")
            case NSURLErrorNetworkConnectionLost,
                 NSURLErrorCannotConnectToHost,
                 NSURLErrorCannotFindHost:
                return L("journal.docker.probe.connection")
            default:
                break
            }
        }
        return "\(ns.domain) \(ns.code)"
    }

    private var engineLogURL: URL? {
        GuestImage.guestDirectory()?.appendingPathComponent("qemu.log")
    }

    /// Один замер памяти в профиль подъёма и в маркер незавершённого подъёма.
    /// Маркер обновляется на каждом опросе (3 с): пик переживёт jetsam.
    private func sampleBootMemory(at now: Date = Date()) {
        guard let footprint = GuestLoad.residentMemoryMB() else { return }
        bootMemoryProfile.record(footprint, at: now)
        guard var attempt = currentBootAttempt else { return }
        attempt.record(footprintMB: footprint)
        currentBootAttempt = attempt
        bootAttempts.save(attempt)
    }

    /// Итог профиля памяти в журнал: старт, пик, конец и рост в МБ/мин.
    /// Числа позволяют по журналу отличить полку от линейной утечки.
    private func logBootMemoryProfile(at now: Date = Date()) {
        sampleBootMemory(at: now)
        let peak = max(bootMemoryProfile.peakMB, currentBootAttempt?.peakMemoryMB ?? 0)
        guard peak > 0 else { return }
        note(L("journal.boot.peak", peak))
        let start = bootMemoryProfile.firstMB ?? peak
        let end = bootMemoryProfile.lastMB ?? peak
        let growth = bootMemoryProfile.growthMBPerMinute()
            .map { String(format: "%.1f", $0) } ?? "—"
        note(L("journal.boot.memory.profile", start, peak, end, growth))
    }

    /// Строки `qemu.log` с указанного смещения: только этот запуск, без хвоста
    /// прошлого (файл дописывается). Читается не больше последнего окна: при
    /// большом файле весь хвост в памяти не нужен.
    private func engineLogLines(since offset: UInt64) -> [String] {
        guard let url = engineLogURL, let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        guard size > offset else { return [] }
        let window: UInt64 = 128 * 1024
        let from = max(offset, size > window ? size - window : 0)
        try? handle.seek(toOffset: from)
        let data = (try? handle.readToEnd()) ?? Data()
        var lines = String(decoding: data, as: UTF8.self)
            .split(separator: "\n")
            .map(String.init)
        if from > offset && !lines.isEmpty { lines.removeFirst() }
        return Array(lines.suffix(400))
    }

    /// Хвост консоли гостя: последние ~2000 байт. Полная консоль на устройстве
    /// читается дороже, а причина паники видна и в хвосте.
    private func consoleLines() -> [String] {
        consoleTail(maxLines: 200, maxBytes: 2000)
    }

    /// Хвост консоли произвольного размера: для этапов хватает 2 КБ, а хвост
    /// ядра (до 200 строк с метками времени) в них не помещается.
    private func consoleTail(maxLines: Int, maxBytes: UInt64) -> [String] {
        guard let url = GuestImage.guestDirectory()?.appendingPathComponent("console.log"),
              let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let window = maxBytes
        try? handle.seek(toOffset: size > window ? size - window : 0)
        let data = (try? handle.readToEnd()) ?? Data()
        return String(decoding: data, as: UTF8.self).split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .suffix(maxLines)
            .map(String.init)
    }

    /// Сбрасывает счётчик стартов гостя на новом подъёме: старые строки
    /// консоли не относятся к нему (файл дописывается, а не всегда стирается).
    private func resetGuestBootTracking() {
        guestBoots = GuestBoots()
        backgroundImportRunning = false
        consoleDeltaOffset = consoleLogSize() ?? 0
        consolePartialLine = ""
        kernelTailLoggedStarts = 0
    }

    /// Читает новые строки консоли и считает старты гостя.
    ///
    /// Второй старт — гость перезагружается по кругу. Показывать причину
    /// приходится сразу: иначе сторож ещё три минуты считает «нет прогресса»,
    /// хотя настоящая причина уже написана в консоли ядра. Хвост ядра (200
    /// строк) пишется в журнал и здесь, и в `bootFailed` — один раз на старт.
    private func observeGuestBoots() -> BootFailure? {
        let size = consoleLogSize() ?? 0
        if size < consoleDeltaOffset {
            // QEMU пересоздал файл: читаем с начала.
            consoleDeltaOffset = 0
            consolePartialLine = ""
        }
        guard size > consoleDeltaOffset,
              let url = GuestImage.guestDirectory()?.appendingPathComponent("console.log"),
              let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        do {
            try handle.seek(toOffset: consoleDeltaOffset)
        } catch {
            return nil
        }
        let data = (try? handle.readToEnd()) ?? Data()
        guard !data.isEmpty else { return nil }
        consoleDeltaOffset += UInt64(data.count)
        var parts = (consolePartialLine + String(decoding: data, as: UTF8.self))
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map(String.init)
        consolePartialLine = parts.removeLast()
        for raw in parts {
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, let start = guestBoots.feed(line) else { continue }
            guard start.index >= 2 else { continue }
            let tail = consoleTail(maxLines: 200, maxBytes: 256_000)
            let cause = GuestBoots.stopReason(in: tail)
            note(L("journal.guest.restart", start.index))
            if let cause {
                note(L("journal.guest.kernel.cause", cause))
            }
            appendKernelTail(lines: 200)
            kernelTailLoggedStarts = guestBoots.starts
            return BootFailure(
                kind: .guestRebootLoop(starts: guestBoots.starts),
                detail: cause ?? start.line
            )
        }
        return nil
    }

    /// Хвост вывода ядра в журнал запуска (последние `lines` строк консоли,
    /// преимущественно с метками printk). Пишется при перезагрузке гостя и
    /// при любом отказе подъёма — без него панику в журнале не видно.
    private func appendKernelTail(lines count: Int = 200) {
        let all = consoleTail(maxLines: count, maxBytes: 256_000)
        guard !all.isEmpty else { return }
        let kernel = all.filter { GuestBoots.looksLikeKernel($0) }
        let shown = kernel.isEmpty ? all : Array(kernel.suffix(count))
        note(L("journal.kernel.tail", shown.count))
        for line in shown where !line.isEmpty {
            note(L("journal.kernel.prefix") + line)
        }
    }

    /// Известный фатальный отказ в логах текущего запуска: движок или гость уже
    /// написали причину, и ждать тайм-аута незачем.
    private func engineTrouble(sinceLogOffset offset: UInt64) -> BootFailure? {
        if let failure = EngineLogScan.firstFailure(in: engineLogLines(since: offset)) {
            return failure
        }
        return EngineLogScan.firstFailure(in: consoleLines())
    }

    /// Критичный отказ подъёма: остановить попытку и показать причину.
    ///
    /// «Остановить» — буквально: живой, но бесполезный движок держит порты и
    /// очередь, и без остановки «Перезапустить» ничего не запустит (второй QEMU
    /// в том же процессе поднять нельзя).
    private func bootFailed(_ failure: BootFailure) {
        stopDockerWait()
        criticalSections.forceEnd(.engineStart)
        // Подъём не удался: отложенное выключение после отменённого запуска
        // относится к другому, несостоявшемуся движку.
        idleStopWhenReady = false
        bootTicker = nil
        engineRestartNote = nil
        dockerVersion = nil
        bootFailure = failure
        engineState = .failed
        // Шлюз не должен застрять в «Получаю состояние…» при отказе подъёма.
        readinessGate.finish()
        loadError = coreText(failure.message)
        note(L("journal.failure", coreText(failure.headline)))
        if let detail = failure.detail { note(L("journal.failure.detail", detail)) }
        if guestBoots.starts > 0 {
            note(L("journal.guest.starts", guestBoots.starts))
        }
        // Журнал запуска обязан сохранить техническую деталь и хвост: по нему
        // отвечают «Показать логи», и его копируют в разбор.
        appendEngineLog(lines: 20)
        appendLastEngineLines(20)
        // Хвост вывода ядра: паника и причина перезагрузки видны только здесь
        // (консоль ядра больше не подавлена `quiet`).
        if kernelTailLoggedStarts != guestBoots.starts || guestBoots.starts == 0 {
            appendKernelTail(lines: 200)
            kernelTailLoggedStarts = guestBoots.starts
        }
        // Этап подъёма и хвост консоли гостя: без них «Docker упал» не отвечает,
        // где встал запуск. Загрузка #118: `containerd [ok]` в 12:02 и «упал» в
        // 12:05 — причина была в госте, но в журнале её не было видно.
        note(L("journal.boot.stage", bootStage, bootStageName))
        if bootStage >= 1 { appendGuestLogTail() }
        logBootMemoryProfile()
        clearBootAttempt()
        bootMemoryProfile.reset()
        runLog.end(failure.endReason)
        // Попытку останавливаем, но процесс движка НЕ убиваем: загрузку не
        // продолжает никто (VCPU на паузе), а живой QEMU нужен кнопке
        // «Перезапустить среду» — второй `qemu_init` в том же процессе QEMU
        // зовёт abort(), поэтому после уничтожения движка среда в этом
        // приложении не поднимется вовсе.
        let suspended = isSuspended
        Task { [weak self, host, suspended] in
            // Пауза, а не остановка: VCPU стоя́т (CPU не жжётся, сторож iOS
            // доволен), но живой QEMU остаётся — иначе «Перезапустить среду»
            // нечего сбрасывать.
            guard await host.engineLiveness().alive == true else { return }
            do {
                try await host.pause()
            } catch {
                // В фоне гость без паузы — это soft lockup; если пауза не
                // подтвердилась, среду лучше остановить.
                if suspended {
                    try? await host.stop()
                    await MainActor.run {
                        self?.parkedInBackground = .unloaded
                    }
                }
            }
        }
    }

    /// Последние строки `qemu.log` в журнал запуска: когда причину опознать не
    /// удалось, остаётся честное «причина неизвестна» с хвостом, а не тишина.
    private func appendLastEngineLines(_ count: Int) {
        for line in QEMUEngineHost.engineLogTail(lines: count) where !line.isEmpty {
            note("qemu: " + line)
        }
    }

    /// Проверки до запуска: файлы среды на месте и это файловые системы, места
    /// хватает. Возвращает причину отказа или `nil`, если можно запускать.
    private func preflightFailure() -> BootFailure? {
        guard let directory = GuestImage.guestDirectory() else {
            return BootFailure(kind: .unknown(L("guest.dir.missing")))
        }
        // Проверочный крючок: `-steadInjectFailure imageCorrupt` имитирует
        // повреждённый образ, чтобы экран отказа проверялся на устройстве без
        // порчи настоящего диска (данные среды после сегодняшней потери не
        // трогаем). Дальше идёт ровно тот же путь, что и у настоящей проверки.
        if let injected = UserDefaults.standard.string(forKey: "steadInjectFailure"), !injected.isEmpty {
            note(L("journal.precheck.injected", injected))
            switch injected {
            case "imageCorrupt":
                return BootFailure(
                    kind: .imageCorrupt(directory.appendingPathComponent(GuestImage.diskFileName).path),
                    detail: L("journal.simulate.corrupt.image")
                )
            case "imageMissing":
                return BootFailure(
                    kind: .imageMissing(directory.appendingPathComponent(GuestImage.diskFileName).path),
                    detail: L("journal.simulate.missing.image")
                )
            case "noSpace":
                return BootFailure(
                    kind: .noSpace(freeMB: 120, neededMB: 2_800),
                    detail: L("journal.simulate.low.space")
                )
            default:
                break
            }
        }
        var imageBytes: UInt64 = 0
        for name in [GuestImage.diskFileName, GuestImage.dataFileName] {
            let url = directory.appendingPathComponent(name)
            let snapshot = Self.snapshot(of: url)
            if let failure = GuestImageCheck.failure(for: snapshot) {
                return failure
            }
            if name == GuestImage.diskFileName { imageBytes = snapshot.logicalSize }
        }
        // Место: распаковка образа пишется целиком. Уже готовый образ места не
        // требует, поэтому порог разный — иначе телефон с 300 МБ свободных
        // объявлялся бы непригодным при полностью рабочей среде.
        let needed: Int64 = GuestImage.isPrepared()
            ? 256 << 20
            : GuestImageCheck.spaceNeeded(imageBytes: imageBytes, dataDiskUsedBytes: 0)
        let free = Self.freeBytes(at: directory)
        if let failure = GuestImageCheck.spaceFailure(freeBytes: free, neededBytes: needed) {
            return failure
        }
        note(L("journal.precheck.images.present", free / 1_000_000))
        return nil
    }

    private static func snapshot(of url: URL) -> GuestImageCheck.Snapshot {
        let exists = FileManager.default.fileExists(atPath: url.path)
        let logical = UInt64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        var header: Data?
        if exists, let handle = try? FileHandle(forReadingFrom: url) {
            header = try? handle.read(upToCount: 1088)
            try? handle.close()
        }
        return GuestImageCheck.Snapshot(
            path: url.path, exists: exists, logicalSize: logical, header: header
        )
    }

    private static func freeBytes(at url: URL) -> Int64 {
        if let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
           let capacity = values.volumeAvailableCapacityForImportantUsage {
            return capacity
        }
        let values = try? url.resourceValues(forKeys: [.volumeAvailableCapacityKey])
        return Int64(values?.volumeAvailableCapacity ?? 0)
    }

    private func fileSize(_ url: URL) -> Int {
        (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
    }

    /// Последняя строка `console.log` гостя, если она изменилась.
    private var lastConsoleLine = ""

    /// Имя этапа подъёма для журнала: `qemu_init` → `loadvm`/`run`.
    ///
    /// Цифра этапа на экране не значит ничего, а в журнале отказ обязан
    /// отвечать, докуда дошёл запуск: движок не завёлся, гость ещё грузится или
    /// демон уже ждали. Пустая строка — этап ещё не начинался.
    private var bootStageName: String {
        switch bootStage {
        case 0: return "qemu_init"
        case 1: return "guest"
        case 2: return "run"
        default: return "run"
        }
    }

    /// Последние строки консоли гостя в журнал запуска.
    ///
    /// `appendConsoleTail` пишет одну меняющуюся строку, пока идёт ожидание; для
    /// записи об отказе нужен **хвост**: по нему видно, на чём загрузка встала
    /// (загрузка #118: `containerd [ok]` и дальше тишина — `dockerd` не
    /// поднялся).
    ///
    /// Если гость успел напечатать свой блок диагностики (`rc-status --all`,
    /// процессы, хвосты `docker.log`/`containerd.log`, `df -h` — его пишет
    /// `guest/init/stead-status`), в журнал уходит он целиком: разбирать отказ
    /// по одной последней строке — это снова угадывание.
    private func appendGuestLogTail(lines count: Int = 12) {
        let lines = consoleLines()
        if let start = lines.lastIndex(where: { $0.contains("stead: диагностика") }) {
            for line in lines[start...] where !line.isEmpty {
                note(L("journal.guest.prefix") + line)
            }
            return
        }
        for line in lines.suffix(count) where !line.isEmpty {
            note("guest: " + line)
        }
    }

    private func appendConsoleTail() {
        guard let url = GuestImage.guestDirectory()?.appendingPathComponent("console.log"),
              let handle = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let window: UInt64 = 2000
        try? handle.seek(toOffset: size > window ? size - window : 0)
        let data = (try? handle.readToEnd()) ?? Data()
        let text = String(decoding: data, as: UTF8.self)
        guard let line = text.split(separator: "\r").last?.split(separator: "\n").last.map(String.init),
              !line.isEmpty, line != lastConsoleLine else { return }
        lastConsoleLine = line
        note(L("journal.guest.prefix") + line.trimmingCharacters(in: .whitespaces))
    }

    /// Гость сам сказал, что его ядро стояло (`soft lockup`, застой RCU).
    ///
    /// Это не «тормоза»: у нас `-accel tcg,thread=single`, оба vCPU живут в
    /// одном потоке хоста, и такая строка означает, что поток не получал
    /// процессор (приложение приостановлено системой, главный поток движка
    /// занят). В запуске #110 (14.12) обе строки — `CPU#1` и `CPU#0`, по 81 с —
    /// пришли ровно тогда, когда пауза в фоне не встала. Журнал обязан назвать
    /// это дефектом, а не потерять в хвосте консоли.
    private func noteGuestStalls() {
        guard let stall = GuestStall.last(in: consoleLines()) else { return }
        guard !loggedGuestStalls.contains(stall.line) else { return }
        loggedGuestStalls.insert(stall.line)
        note(stall.journalLine)
    }

    /// Этап подъёма по консоли гостя: смена этапа — прогресс и строка журнала.
    ///
    /// Гость печатает явные метки (`stead: этап=dockerd`) и слова служб
    /// (`* containerd ... [ ok ]`); разбирает их ``BootStage``. Второй
    /// `OpenRC is starting up` в окне консоли — улика, что гость перезапустился
    /// (запуск #118, 12:03:02): паузу посреди загрузки мы больше не ставим, но
    /// если перезапуск всё же случился, он обязан быть назван в журнале, а не
    /// выдан за обычную строку загрузки.
    private func updateBootStage(from lines: [String]) {
        backgroundImportRunning = BackgroundImageImport.isRunning(in: lines)
        let stage = BootStage.latest(in: lines)
        if stage > bootStageSeen {
            bootStageSeen = stage
            note(L("journal.boot.guest.stage", coreText(stage.title)))
        }
    }

    /// Хвост `qemu.log`: QEMU пишет туда свои причины отказа, а сам при этом
    /// вызывает exit() без крэш-лога. Читается только конечное окно файла.
    func appendEngineLog(lines: Int = 10) {
        guard let url = GuestImage.guestDirectory()?.appendingPathComponent("qemu.log") else { return }
        for line in FileTail.lines(of: url, lines: lines) where !line.isEmpty {
            note("qemu: " + line)
        }
    }

    /// Пишет строку до начала запуска на диск (`pending.log`): строки не
    /// теряются по количеству и переживают падение приложения.
    private func notePending(_ line: String) {
        runLog.appendPending(line)
    }

    /// Записывает шаг запуска в журнал текущего запуска и в syslog.
    ///
    /// В журнале строка получает номер запуска и время (`#12 10:40:31`): по
    /// скопированному куску видно, к какому подъёму он относится.
    func note(_ line: String) {
        notePending(line)
        NSLog("Stead: %@", line)
    }

    /// Строка журнала, собранная ядром: ключ и аргументы рендерит `coreText`,
    /// поэтому в журнал и в syslog уходит текст на текущем языке.
    func note(_ message: LocalizedMessage) {
        note(coreText(message))
    }

    /// Начинает новый запуск движка: свой номер, свой файл журнала.
    private func beginRun(_ line: String = L("run.start.title")) {
        // Строка приходит готовым текстом (шаг запуска вызывающему известен
        // по-своему): переводить её нечего, но и ключом ей не стать — ключ
        // записи ставит ядро (`RunRecord.start`).
        runLog.begin(
            note: .untranslated(line),
            banner: buildInfo.isKnown ? buildInfo.banner : nil
        )
    }

    // MARK: - Сервисы

    /// Запущенный сервис: контейнер в госте плюс проброшенный порт.
    struct RunningService: Identifiable, Equatable, Sendable {
        var id: String            // id сервиса из каталога
        var title: String
        var containerID: String
        var hostPort: Int?
        var url: URL?

        var shortContainerID: String { String(containerID.prefix(12)) }
    }

    /// Что сейчас запущено из каталога.
    private(set) var running: [RunningService] = []
    /// id сервиса, который стартует прямо сейчас (кнопка показывает спиннер).
    private(set) var busyServiceIDs: Set<String> = []

    /// Операции запуска по сервисам: одна кнопка «Запустить ↔ Отменить» с
    /// секундомером и этапом на всё время операции — от подъёма движка до
    /// запуска контейнера, включая скачивание и импорт образа
    /// (``StartOperationBoard``).
    private var startOperations = StartOperationBoard()

    func isBusy(serviceID: String) -> Bool {
        busyServiceIDs.contains(serviceID) || startOperations.isRunning(serviceID: serviceID)
    }

    /// Кнопка запуска на карточке: `nil` — операции нет, карточка решает по
    /// состоянию контейнера («Запустить» или «Остановить»).
    ///
    /// Ступень отдаётся как есть, без `advanced(at:)`: секунды тикают в карточке
    /// (`TimelineView`), поэтому цифра идёт сама, а итог отмены сменяется
    /// обычным состоянием без ожидания следующего опроса модели.
    func startButton(serviceID: String) -> StartButton? {
        startOperations.button(serviceID: serviceID)
    }
    /// Запуски, которые идут прямо сейчас: по ним работает кнопка «отменить».
    private var startTasks: [String: Task<Void, Never>] = [:]
    /// Чем кончилась попытка запуска: от этого зависит, звать ли «успел,
    /// запущен» или «Запуск отменён» и останавливать ли движок по простою.
    private enum LaunchOutcome {
        /// Контейнер запущен (или уже был запущен).
        case started
        /// Отмена нажата человеком и принята: контейнер не запущен.
        case cancelled
        /// Ошибка запуска: причина уже на карточке (`startFailures`).
        case failed
        /// Образа нет нигде: человеку предложено скачать — операция ждёт ответа.
        case awaitingDownload
        /// Запуск ждёт импорта образа: сессия остаётся живой до конца импорта.
        case importing
    }
    /// Движок поднимался ради отменённого запуска: когда он станет готов,
    /// отсчёт простоя (``EngineDemand/idleStopDelay``) начнётся сам, чтобы
    /// отвергнутая ВМ не осталась висеть включённой.
    private var idleStopWhenReady = false
    /// «Скачать и запустить» из предложения: отдельная задача на сервис, чтобы
    /// удаление сервиса могло её отменить, а не ждать конца загрузки. Раньше она
    /// жила только внутри нажатия на кнопку алерта, и после удаления контейнера
    /// докачивала образ и создавала контейнер заново — «зомби»-карточка
    /// (`t_f41db789`, дефект 2).
    private var offerTasks: [String: Task<Void, Never>] = [:]

    /// Что именно происходит с сервисом: «скачивание образа…», «создаю контейнер…».
    private(set) var servicePhases: [String: String] = [:]
    /// Что приложение делало с сервисом: скачивание, создание, старт, остановка.
    /// Показывается вместе с логами контейнера — по этим строкам видно, на каком
    /// шаге всё встало, даже если сам контейнер молчит.
    private(set) var activity: [String: [String]] = [:]

    func record(_ line: String, for serviceID: String) {
        let stamp = Self.clock.string(from: Date())
        var lines = activity[serviceID] ?? []
        lines.append("\(stamp) \(line)")
        activity[serviceID] = Array(lines.suffix(300))
    }

    /// При таймауте вызова демона собирает диагност-пакет в журнал запуска и
    /// в активности сервиса (`t_cf0c9d8e`): иначе по экрану не понять, почему
    /// «создаю контейнер» сменилось на «демон не отвечает».
    private func noteDaemonHang(_ error: Error, for serviceID: String) async {
        guard let timeout = error as? CallTimeout else { return }
        let report = await host.createHangReport(seconds: timeout.seconds)
        for message in report.journalMessages {
            note(message)
            record(message.logText, for: serviceID)
        }
    }

    /// Демон ответил, что образа нет: только тогда имеет смысл его качать.
    private static func isMissingImage(_ error: Error) -> Bool {
        ImageWaitRules.isMissingImage(error)
    }

    /// Человеческий текст ошибки: что не вышло, почему и что делать.
    ///
    /// Сырой текст (`NSURLErrorDomain Code=-999`, адрес демона, `UserInfo=`)
    /// пользователю ничего не говорит — он уходит в `failureDetails`, то есть на
    /// экран «Подробности». Здесь только слова.
    static func reason(for error: Error) -> String {
        if isCancellation(error) { return L("error.cancelled") }
        // Отказ проверки уже сформулирован словами для человека (например,
        // образ собран для другой архитектуры) — переписывать его незачем.
        // Переведённые отказы приходят сообщением: их рендерим на языке приложения.
        if let draft = error as? ServiceDraftError { return coreText(draft.message) }
        // Значение расширенного параметра не прошло проверку: текст уже
        // называет параметр по-человечески, а язык выбираем здесь.
        if let option = error as? ContainerOptionError { return coreText(option.detail) }
        // Любая ошибка ядра, у которой есть сообщение (реестр, хранилище,
        // импорт, compose): слова выбираются здесь, а не в ядре.
        if let localized = error as? any LocalizedMessageError { return coreText(localized.message) }
        let ns = error as NSError
        // Срок вызова истёк по нашим часам: это «демон молчит», а не «сеть
        // отказала». Слова говорят про срок — по нему видно, что ждать больше
        // нечего (`t_94b07ddc`).
        if let timeout = error as? CallTimeout {
            return L("error.docker.call.timeout", Int(timeout.seconds.rounded()))
        }
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorTimedOut:
                return L("error.docker.no.answer.layers")
            case NSURLErrorNetworkConnectionLost, NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost:
                return L("error.connection.lost")
            case NSURLErrorNotConnectedToInternet:
                return L("error.no.internet")
            case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted:
                return L("error.registry.connection")
            default:
                break
            }
        }
        if isMissingImage(error) {
            return L("error.registry.no.image")
        }
        return L("error.docker.action.failed")
    }

    /// Своя отмена приходит и как `CancellationError`, и как `-999` от URLSession.
    static func isCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled
    }

    /// Показывает ошибку словами, а сырой текст кладёт в «Подробности».
    private func fail(_ message: String, error: Error) {
        failureMessage = message
        failureDetails = "\(error)"
    }

    private static let clock: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter
    }()

    /// Строки журнала Docker API, относящиеся к контейнеру: по id и по имени.
    func dockerActivity(for containerID: String?, name: String) -> [String] {
        dockerAPILog.filter { line in
            if let containerID, !containerID.isEmpty {
                if line.contains(containerID) { return true }
                if line.contains(String(containerID.prefix(12))) { return true }
            }
            return line.contains("name=\(name)") || line.contains("/\(name)")
        }.suffix(80).map { $0 }
    }

    /// Порт на телефоне по id сервиса. Хранится на диске: список контейнеров
    /// приходит асинхронно, и привязывать адрес к нему — терять ссылку при
    /// каждом обновлении.
    ///
    /// Память и файл `ports.json` — один источник (`PortBook`): удаление сервиса
    /// освобождает номер и там, и там. Раньше сервис убирали из памяти, а файл
    /// оставался, и после перезапуска приложения удалённый сервис продолжал
    /// держать свой порт (`t_b2002cb4`).
    private var portBook = PortBook()

    /// Закреплённые порты в том виде, в каком их читают экраны.
    var servicePorts: [String: Int] { portBook.ports }

    /// Порты, которые QEMU слушает на телефоне (проброс в гостя): держатся,
    /// пока мы их не снимем. Нужны, чтобы сообщение о занятости называло службу,
    /// а не «что-то внешнее», и чтобы удаление снимало проброс.
    private var forwardedPorts: Set<Int> = []

    /// Отметки «контейнер удалён»: снимок, пришедший с опозданием, не
    /// возвращает карточку и её порт (`ContainerRemovals`).
    private var removals = ContainerRemovals()

    func phase(for serviceID: String) -> String? {
        servicePhases[serviceID]
    }
    /// id сервисов, которые останавливаются прямо сейчас.
    var stoppingServiceIDs: Set<String> { Set(stopSessions.keys) }
    /// Сервисы, чей порт уже отвечает. Пока контейнер не начал принимать
    /// соединения, показывать «работает» и давать ссылку нельзя: сайт ещё не
    /// открывается.
    private(set) var reachableServiceIDs: Set<String> = []
    /// Проверки готовности, которые уже идут, — чтобы не плодить запросы.
    private var probingIDs: Set<String> = []

    /// Остановка сервиса: одна кнопка и две ступени. Пока сессия жива, ступень
    /// (`button`) называют подпись кнопки и статус карточки; второй кнопки
    /// рядом нет — раньше «стоп» и «молния» стояли вместе, и было непонятно,
    /// какая за что.
    private struct StopSession {
        let containerID: String
        let startedAt: Date
        var button: StopButton
    }

    private var stopSessions: [String: StopSession] = [:]

    /// Контейнеры, которые уже убираются как «без сервиса»: не трогаем повторно.
    private var pruningIDs: Set<String> = []
    /// Контейнеры в госте — так, как их видит демон.
    private(set) var containers: [ContainerSummary] = []
    /// Образы, уже скачанные в гостя.
    private(set) var images: [ImageSummary] = []
    /// Образы, скачанные на сам iPhone (`Store/oci`). Их видно и без движка:
    /// это и есть смысл хранилища.
    private(set) var storedImages: [StoredImage] = []
    /// Итог последнего явного сброса диска контейнеров для экрана «Состояние».
    private(set) var containerResetStatus: String?
    /// Тома гостя.
    private(set) var volumes: [VolumeSummary] = []
    /// Размеры папок с данными (`docker system df`). Спрашиваются только на
    /// экране «Данные»: в каждом обновлении списка это лишний дорогой запрос.
    private(set) var volumeSizes: [String: Int64] = [:]

    /// Строки раздела «Данные»: имя, происхождение, хозяин и размер. Разбор
    /// живёт в ядре (`VolumeInventory`), экран только показывает готовые строки.
    var volumeInventory: VolumeInventory {
        VolumeInventory.build(
            volumes: volumes,
            containers: containers,
            sizes: volumeSizes,
            // Хозяин папки назван так, как его видит человек: пользовательским
            // именем. Docker-имя здесь не нужно — экран «Данные» не про `docker ps`.
            services: allServices.map { VolumeServiceOwner(id: $0.id, title: $0.resolvedDisplayName) }
        )
    }

    /// Папки, которые человек может выбрать в форме контейнера: безымянные
    /// тома Docker с именем-хешем сюда не попадают — выбирать их бессмысленно,
    /// и имя-хеш в меню только путает (`t_68dbd0bf`).
    var selectableVolumes: [VolumeSummary] {
        volumeInventory.named.map(\.volume)
    }

    /// Одна карточка на главном экране: сервис и его контейнер вместе.
    ///
    /// Раньше это были два разных списка, и один и тот же nginx выглядел как
    /// «свой сервис» и как «контейнер». Карточка отвечает на вопрос «что у меня
    /// есть и работает ли оно» один раз.
    struct ServiceCard: Identifiable {
        let id: String
        let title: String
        let subtitle: String
        let service: CatalogService?
        let containerID: String?
        let state: ContainerStatus?
        /// Строка состояния от докера (`Exited (1) 5 seconds ago`): из неё берётся
        /// код выхода для причины вместо «мёртвой» кнопки.
        let status: String?
        let url: URL?
        /// Порт, опубликованный на телефоне.
        let hostPort: Int?
        /// `http://127.0.0.1:<порт>` — адрес для «открыть в браузере» на этом
        /// iPhone. Отдельно от `url`, потому что loopback нельзя отдавать ни
        /// «поделиться», ни QR, ни другому устройству.
        let localURL: URL?
        /// Адреса сервиса по единому правилу (`ServiceEndpoints`): из них
        /// «поделиться» берёт сетевой адрес, а QR — он же. nil — порта нет.
        let shareEndpoints: ServiceEndpoints?
        /// Имя контейнера в docker — то, что видно в `docker ps`.
        ///
        /// Отдельно от `name`: пользователь правит только то, что видит, а
        /// docker-имя живёт своей жизнью и в списке не показывается — иначе
        /// человек правит одно, а видит другое.
        let name: String
        /// Docker-имя контейнера: пользователь его не видит в списке, но оно
        /// нужно «Подробностям» и журналу — по нему ищут контейнер в `docker ps`.
        let dockerName: String?
        /// Можно ли запускать контейнер: среда одна на приложение, и до её
        /// готовности кнопке «Запустить» нечего делать. Вместе с ответом
        /// приходит причина (`StartBlock.hint`) — карточка не выдумывает текст
        /// и не пересказывает состояние среды.
        let startBlock: StartBlock
        /// Порт уже отвечает — только тогда показываем ссылку и статус «работает».
        let reachable: Bool
        /// Контейнер останавливается прямо сейчас.
        let stopping: Bool
        /// Среда была приостановлена системой, и это ещё не опровергнуто
        /// запросом к демону: «работает» показывать нельзя.
        let suspended: Bool
        /// Группа, в которую входит сервис. nil — карточка в общем списке.
        let groupID: String?
        /// Краткая причина последней неудачи запуска: «порт уже занят».
        /// nil — запуск не падал (или причина уже отработана).
        let failure: String?
        /// Род неудачи. Отказ Docker (`environmentUnavailable`) лечится не
        /// контейнером, а подъёмом среды — карточка предлагает «Повторить».
        let failureKind: StartFailure.Kind?
        /// Сервис ждёт свой образ: в Docker его ещё нет. Это не ошибка —
        /// карточка говорит «ждёт образ»/«образ подготавливается» и не
        /// предлагает «Пересоздать»/«Сбросить состояние». nil — ожидания нет.
        let imageWait: ImageWait?
        /// Строка «задано: DNS 1.1.1.1 · ещё 2»: только заданные параметры,
        /// пустые не занимают место в карточке. nil — параметров нет.
        let optionsSummary: String?
        /// Сеть группы и адреса — только когда общая сеть включена. nil — у
        /// контейнера обычная сеть, и обещать имена соседей нечего.
        let network: ServiceNetworkInfo?

        var isRunning: Bool { !stopping && (state?.isRunning ?? false) }
        /// Работает и уже отвечает на запросы.
        var isServing: Bool { isRunning && reachable && !suspended }
        /// Почему контейнер не работает: «завершился, код 0», «упал, код 1».
        /// nil — работает (или ещё не создан).
        var stoppedReason: LocalizedMessage? {
            ContainerDiagnosis.stoppedReason(state: state, status: status)
        }
        /// Есть что открывать в браузере: контейнер работает и порт опубликован.
        ///
        /// Иконка раньше появлялась у работающего контейнера без порта — нажать
        /// её было можно, открывать нечего.
        var canOpenBrowser: Bool {
            guard !stopping, !suspended else { return false }
            return ContainerDiagnosis.browserUnavailability(state: state, hostPort: hostPort) == nil
        }
        var isOrphan: Bool { service == nil }
        /// «Поделиться» ссылкой: готово или причина, по которой нельзя.
        ///
        /// Раньше пункт меню просто исчезал, когда адреса не было, и человек
        /// видел пустое место. Теперь отказ — такое же состояние карточки, как
        /// «готово», и меню может его назвать.
        var share: ShareAvailability {
            // Порт не публикуется режимом сети — адреса для другого устройства
            // нет вовсе, независимо от состояния контейнера.
            let publishes = service.map {
                ContainerNetworkPlan(network: $0.options?.network).mode.publishesPorts
            } ?? true
            return ShareAvailability.make(
                serviceName: title,
                endpoints: shareEndpoints,
                isRunning: isRunning,
                publishesPorts: publishes,
                hasPort: hostPort != nil
            )
        }
        /// Карточка в состоянии «Не удалось запустить».
        var hasFailed: Bool { failure != nil }
        /// Карточка ждёт образ: не ошибка, лечения не требует.
        var hasImageWait: Bool { imageWait != nil }
        /// «Повторить» вместо лечения контейнера: виноват Docker, а не сервис.
        var offersRetry: Bool { EngineDemand.offersRetry(failureKind) }
    }

    /// Сеть группы в карточке: только когда человек включил общую сеть.
    ///
    /// Показываем три вещи, которые нельзя вывести из одной строки: где контейнер
    /// в сети (`сеть`), как к нему обращаться из соседа по группе и какой у него
    /// адрес снаружи. Если порты не публикуются (сеть среды), внешнего адреса нет —
    /// и карточка не обещает открыть сервис в браузере.
    struct ServiceNetworkInfo: Equatable {
        /// Имя группы: «сеть: Заметки».
        var groupTitle: String
        /// Имя сети в docker: `stead-g1a2b3c4d`.
        var networkName: String
        /// `http://memos-1a2b:80` — из другого контейнера группы.
        var internalAddress: String?
        /// `http://192.168.1.5:8082` — с другого устройства. nil — порты не
        /// публикуются или адреса телефона нет.
        var externalAddress: String?

        /// Одна строка для карточки: «сеть: Заметки · внутри http://…».
        var note: String {
            var parts = [L("journal.network", groupTitle)]
            if let internalAddress { parts.append(L("journal.network.inside", internalAddress)) }
            return parts.joined(separator: " · ")
        }
    }

    /// Сеть контейнера по правилам группы: включена ли общая сеть и состоит ли
    /// сервис в этой группе.
    func networkName(for serviceID: String) -> String? {
        guard let groupID = groupID(for: serviceID),
              let group = groups.first(where: { $0.id == groupID }) else { return nil }
        return group.networkName
    }

    /// Что писать в карточке про сеть. nil — общая сеть группы выключена.
    func networkInfo(for service: CatalogService) -> ServiceNetworkInfo? {
        let plan = ContainerNetworkPlan(
            network: service.options?.network,
            groupNetwork: networkName(for: service.id),
            containerName: service.resolvedName
        )
        guard let network = plan.name, plan.resolvesNames else { return nil }
        let groupTitle = groupID(for: service.id)
            .flatMap { id in groups.first { $0.id == id }?.name } ?? L("group.fallback")
        let containerPort = service.ports
            .compactMap { try? PortMapping.parse($0) }
            .first(where: { $0.proto == .tcp })?
            .containerPort
        let hostPort = runningService(for: service)?.hostPort ?? servicePorts[service.id]
        return ServiceNetworkInfo(
            groupTitle: groupTitle,
            networkName: network,
            internalAddress: containerPort.flatMap { plan.address(port: $0) },
            externalAddress: hostPort.flatMap { port in
                LocalNetwork.endpoints(port: port).shareURL
            }
        )
    }

    /// Что показать в карточке из расширенных параметров: не больше двух
    /// значений и счётчик остальных. Сырые флаги и пустые параметры — не
    /// показываем: карточка отвечает на вопрос «что задано», а не «что есть».
    static func optionsSummary(_ options: ContainerOptions?) -> String? {
        guard let options else { return nil }
        // Подписи ядро отдаёт сообщениями: слова выбираются на текущем языке.
        let labels = options.assignedKeys.compactMap { options.shortLabel(for: $0) }.map(coreText)
        guard !labels.isEmpty else { return nil }
        let shown = labels.prefix(2).joined(separator: ", ")
        let rest = labels.count - min(labels.count, 2)
        return rest > 0 ? L("journal.options.shown.more", shown, rest) : L("journal.options.shown", shown)
    }

    /// Карточки: все сервисы плюс контейнеры, у которых сервиса нет.
    var cards: [ServiceCard] {
        // Один разбор на весь список: контейнер достаётся ровно одному сервису,
        // и карточка второго сервиса с тем же образом больше не показывает
        // чужой контейнер.
        let owners = ownership
        var result: [ServiceCard] = []
        for service in allServices {
            let container = owners.containerByService[service.id].flatMap { id in
                containers.first { $0.id == id }
            }
            let hostPort = runningService(for: service)?.hostPort ?? servicePorts[service.id]
            // Адреса считаются один раз и одним правилом: «открыть в браузере»
            // получает loopback, «поделиться» и QR — адрес телефона в сети.
            let endpoints = hostPort.map { LocalNetwork.endpoints(port: $0) }
            result.append(
                ServiceCard(
                    id: service.id,
                    title: service.resolvedDisplayName,
                    subtitle: service.imageReference,
                    service: service,
                    containerID: container?.id,
                    // Docker не запущен — «работает» из кэша неправда: гость
                    // стоит, контейнер не живёт. До первого ответа демона
                    // карточка показывает «остановлен», а не память о прошлом.
                    state: engineState == .ready ? container?.state : nil,
                    status: container?.status,
                    url: runningService(for: service)?.url ?? self.url(for: service),
                    hostPort: hostPort,
                    localURL: hostPort.flatMap { URL(string: ServiceAddress.loopback(port: $0)) },
                    shareEndpoints: endpoints,
                    name: service.resolvedDisplayName,
                    dockerName: container?.displayName ?? service.resolvedName,
                    startBlock: StartBlock.of(engineState, syncing: readinessGate.isBlocked),
                    reachable: reachableServiceIDs.contains(service.id)
                        || servicePorts[service.id] == nil,
                    stopping: stoppingServiceIDs.contains(service.id),
                    suspended: isSuspended,
                    groupID: groupID(for: service.id),
                    failure: startFailures[service.id].map { coreText($0.reason) },
                    failureKind: startFailures[service.id]?.kind,
                    imageWait: imageWaits[service.id],
                    optionsSummary: Self.optionsSummary(service.options),
                    network: networkInfo(for: service)
                )
            )
        }
        // Контейнеры, у которых нет записи сервиса, тоже показываем: они живут
        // и ими нужно управлять, иначе они становятся невидимыми.
        for container in containers where owners.serviceByContainer[container.id] == nil {
            result.append(
                ServiceCard(
                    id: container.id,
                    title: container.displayName,
                    subtitle: Self.imageTitle(container.image),
                    service: nil,
                    containerID: container.id,
                    // Кэш помнит контейнер живым, а Docker не запущен: см.
                    // выше — до ответа демона показываем «остановлен».
                    state: engineState == .ready ? container.state : nil,
                    status: container.status,
                    url: nil,
                    hostPort: nil,
                    localURL: nil,
                    shareEndpoints: nil,
                    name: container.displayName,
                    dockerName: container.displayName,
                    startBlock: StartBlock.of(engineState, syncing: readinessGate.isBlocked),
                    reachable: true,
                    stopping: false,
                    suspended: isSuspended,
                    groupID: nil,
                    // У контейнера без сервиса нет и записи о запуске: причина
                    // живёт на сервисе, а его здесь нет.
                    failure: nil,
                    failureKind: nil,
                    imageWait: nil,
                    optionsSummary: nil,
                    network: nil
                )
            )
        }
        return CardOrdering.sorted(
            result,
            running: { $0.isRunning },
            name: { $0.name },
            id: { $0.id }
        )
    }

    /// Снимок списка образов на диске: пока гость грузится, вкладка показывает
    /// прошлый список, а не «образов нет». Сами образы живут в госте — здесь
    /// только их имена и размеры.
    func loadCachedImages() {
        if let url = Self.imagesCacheURL,
           let data = try? Data(contentsOf: url),
           let cached = try? JSONDecoder().decode([ImageSummary].self, from: data) {
            if images.isEmpty { images = cached }
            // Снимок с диска — это последнее подтверждение демона. Пока среда
            // грузится, список из него и считается правдой: иначе предложение
            // «скачать» появлялось бы для образов, которые никуда не пропадали.
            // Наборы «образ есть» хранят канонические ссылки (`ImageName.key`),
            // а не то, как образ набрали: `nginx` и `nginx:latest` — один образ
            // (`t_322a4e89`).
            knownImages.formUnion(cached.flatMap { $0.repoTags }.map(ImageName.key))
            // Снимок смешанный: в нём и строки движка, и строки хранилища
            // (`oci:`). Движку принадлежат только первые — иначе скачанный на
            // iPhone образ считался бы уже загруженным в Docker.
            engineImageTags.formUnion(
                cached.filter { !ImageCatalog.isStoredID($0.id) }.flatMap { $0.repoTags }.map(ImageName.key)
            )
        }
        // Образы на самом телефоне читаются без движка и дополняют снимок.
        reloadStoredImages()
    }

    /// Перечитывает `Store/oci` и подмешивает скачанное на iPhone к строкам
    /// движка. Источник правды для этих строк — индекс хранилища; в Docker такой
    /// образ попадает через импорт (`ImageImport`, `DockerArchive`).
    func reloadStoredImages() {
        guard let catalog = ImageStore.catalog() else { return }
        let loaded: [StoredImage]
        do {
            loaded = try catalog.load()
        } catch {
            // Битый индекс — ошибка, а не «образов нет»: говорим вслух, но
            // список движка не трогаем.
            note(L("journal.images.list.failed", error))
            return
        }
        storedImages = loaded
        let engineRows = images.filter { !ImageCatalog.isStoredID($0.id) }
        images = ImageCatalog.merge(stored: loaded, engine: engineRows)
        knownImages.formUnion(loaded.map(\.canonical))
    }

    private func saveCachedImages() {
        // Запись на диск — не дело главного потока: при уходе в фон он в этот
        // момент обслуживает снимок сцены, и любая задержка здесь стоит кадра.
        // Строки идущих загрузок сюда не попадают вовсе (они выводятся из
        // модели загрузок), а «pending-» в снимке не нужны: после перезапуска
        // загрузки нет, и строка «скачивается» осталась бы навсегда.
        let settled = images.filter { !$0.id.hasPrefix("pending-") }
        guard let url = Self.imagesCacheURL,
              let data = try? JSONEncoder().encode(settled) else { return }
        Task.detached(priority: .utility) { try? data.write(to: url, options: .atomic) }
    }

    /// Последний известный список контейнеров: после перезапуска приложения
    /// (iOS может выгрузить его из памяти, пока открыт Safari) карточки не
    /// показывают «не запущен» до того, как гость ответит.
    func loadCachedContainers() {
        guard let url = Self.containersCacheURL,
              let data = try? Data(contentsOf: url),
              let cached = try? JSONDecoder().decode([ContainerSummary].self, from: data) else { return }
        let visible = removals.filter(cached: cached)
        if containers.isEmpty { containers = visible }
    }

    private func saveCachedContainers() {
        guard let url = Self.containersCacheURL,
              let data = try? JSONEncoder().encode(containers) else { return }
        Task.detached(priority: .utility) { try? data.write(to: url, options: .atomic) }
    }

    private static var containersCacheURL: URL? {
        GuestImage.guestDirectory()?.appendingPathComponent("containers.cache.json")
    }

    private static var imagesCacheURL: URL? {
        GuestImage.guestDirectory()?.appendingPathComponent("images.cache.json")
    }

    /// Создаёт том. Тома живут в госте и переживают контейнеры: сюда кладут
    /// данные, которые должны остаться после пересоздания.
    func createVolume(name raw: String) async {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        do {
            // Метка «создана вами»: по ней список объясняет происхождение и не
            // путает папку человека с той, что завёл образ (`t_68dbd0bf`).
            _ = try await host.createVolume(
                name: name,
                labels: [VolumeLabels.origin: VolumeLabels.originUser]
            )
            note(L("journal.volume.created", name))
            markGuestChanged(.volumes)
        } catch {
            fail(L("error.volume.create", name, Self.reason(for: error)), error: error)
        }
        await refreshEngineState()
    }

    /// Убирает контейнеры, у которых нет записи сервиса. Действие по кнопке:
    /// сами по себе такие контейнеры живут, пока пользователь их не уберёт.
    ///
    /// Владелец считается теми же правилами, что и на карточках: контейнер
    /// прошлой сборки, который разбор отдал сервису по образу, остаётся.
    func removeContainersWithoutService() async {
        guard !readinessGate.isBlocked else {
            refuseOperationWhileSyncing()
            return
        }
        let owners = ownership
        let victims = containers.filter { owners.serviceByContainer[$0.id] == nil }
        guard !victims.isEmpty else {
            note(L("journal.orphan.none"))
            return
        }
        for container in victims {
            try? await host.removeService(containerID: container.id, dropVolumes: false)
            markGuestChanged(.containers)
            // Отметка и кэш — как при обычном удалении: контейнер без сервиса
            // тоже не имеет права всплыть снимком или из кэша (t_b2002cb4).
            removals.mark(container.id)
            note(L("journal.orphan.removed", container.displayName))
        }
        containers.removeAll { container in victims.contains { $0.id == container.id } }
        saveCachedContainers()
        await refreshEngineState()
        // Убрали последние работающие контейнеры — Docker гасится после паузы.
        await scheduleIdleStop()
    }

    /// Убирает образы, которые не нужны ни одному сервису и не используются
    /// контейнерами.
    func removeUnusedImages() async {
        // Сравнение — по канонической ссылке: `nginx` у сервиса и `nginx:latest`
        // в движке это один образ, и удалять его нельзя (`t_322a4e89`).
        let wanted = Set(allServices.map(\.imageCanonical))
        let inUse = Set(containers.map { ImageName.key($0.image) })
        let victims = images.filter { image in
            guard !image.id.hasPrefix("pending-") else { return false }
            // Скачанные на iPhone убираются по одной: здесь чистка движка.
            guard !ImageCatalog.isStoredID(image.id) else { return false }
            let tags = Set(image.repoTags.map(ImageName.key))
            if !tags.isDisjoint(with: wanted) { return false }
            if !tags.isDisjoint(with: inUse) { return false }
            if inUse.contains(image.id) { return false }
            return true
        }
        guard !victims.isEmpty else {
            note(L("journal.unused.images.none"))
            return
        }
        let before = images
        images.removeAll { image in victims.contains { $0.id == image.id } }
        saveCachedImages()
        var failed: Error?
        for image in victims {
            do {
                try await host.removeImage(id: image.id)
                markGuestChanged(.images)
                // Убранный образ больше не «есть в госте» — иначе предложение
                // скачать его не вернулось бы (дефект 1).
                knownImages.subtract(image.repoTags.map(ImageName.key))
                engineImageTags.subtract(image.repoTags.map(ImageName.key))
                note(L("journal.unused.image.removed", image.repoTags.first ?? image.id))
            } catch {
                failed = error
            }
        }
        if let failed {
            images = before
            saveCachedImages()
            fail(L("error.image.prune", Self.reason(for: failed)), error: failed)
        }
        await refreshEngineState()
    }

    /// Сбрасывает том: удаляет и создаёт пустой. Данные внутри пропадают.
    func resetVolume(name: String) async {
        try? await host.removeVolume(name: name)
        _ = try? await host.createVolume(name: name)
        note(L("journal.volume.data.reset", name))
        markGuestChanged(.volumes)
        await refreshEngineState()
    }

    /// Убирает тома, которые не указаны ни в одном сервисе и не нужны ни одному
    /// контейнеру: остатки от удалённых контейнеров и безымянные папки Docker.
    ///
    /// Папки, созданные автоматически для живого сервиса, не трогаем даже без
    /// контейнера: сервис запустят снова, и данные должны быть на месте.
    func removeUnusedVolumes() async {
        var used = Set<String>()
        for service in allServices {
            for raw in service.volumes {
                let name = raw.split(separator: ":").first.map(String.init) ?? raw
                if !name.isEmpty { used.insert(name) }
            }
        }
        for container in containers {
            for mount in container.mounts {
                if let name = mount.name, !name.isEmpty { used.insert(name) }
            }
        }
        let victims = volumeInventory.unnamed
            .filter { $0.owners.isEmpty && !used.contains($0.volume.name) }
        guard !victims.isEmpty else {
            note(L("journal.unused.volumes.none"))
            return
        }
        for row in victims {
            try? await host.removeVolume(name: row.volume.name)
            note(L("journal.unused.volume.removed", coreText(row.title)))
            markGuestChanged(.volumes)
        }
        let removed = Set(victims.map(\.volume.name))
        volumes.removeAll { removed.contains($0.name) }
        await refreshEngineState()
    }

    /// Удаляет том. Данные внутри него пропадают навсегда.
    func deleteVolume(_ volume: VolumeSummary) async {
        do {
            try await host.removeVolume(name: volume.name)
            note(L("journal.volume.removed", volume.name))
            markGuestChanged(.volumes)
        } catch {
            fail(L("error.volume.remove", volume.name, Self.reason(for: error)), error: error)
        }
        await refreshEngineState()
    }

    /// Удаляет набор томов — режим выбора на вкладке томов. Ошибка одного тома
    /// не останавливает остальные: иначе один занятый том оставлял бы выбранными
    /// все, и пользователю пришлось бы удалять их по одному.
    func deleteVolumes(names: [String]) async {
        guard !names.isEmpty else { return }
        var failed: (name: String, error: Error)?
        for name in names {
            do {
                try await host.removeVolume(name: name)
                note(L("journal.volume.removed", name))
                markGuestChanged(.volumes)
            } catch {
                if failed == nil { failed = (name, error) }
            }
        }
        if let failed {
            fail(L("error.volume.remove", failed.name, Self.reason(for: failed.error)), error: failed.error)
        }
        await refreshEngineState()
    }

    /// Удаляет образ из гостя.
    ///
    /// Контейнеры из этого образа остаются жить: docker позволяет снять образ
    /// силой, а работающий контейнер продолжает работать на уже распакованных
    /// слоях. Так «удалить образ» не убивает сервис неожиданно.
    func deleteImage(_ image: ImageSummary) async {
        // Строка идущей загрузки — не образ в хранилище: «удалить» её значит
        // отменить скачивание, а не выкинуть файл.
        if let download = download(rowID: image.id) {
            cancelDownload(download.reference)
            return
        }
        guard !image.id.hasPrefix("pending-") else {
            images.removeAll { $0.id == image.id }
            saveCachedImages()
            return
        }

        let inStore = image.inStore || ImageCatalog.isStoredID(image.id)
        // Строка только в хранилище iPhone: движок её не знает (id `oci:`).
        // Хранилище — источник правды; если в движке всё же остался тег этого
        // образа, следующая сверка уберёт его (`t_71caa17a`).
        if ImageCatalog.isStoredID(image.id) {
            if let reference = storedReference(for: image) ?? image.repoTags.first {
                deleteStoredImage(reference: reference)
            }
            await reconcileImagesWithStore()
            return
        }

        let storeReference = inStore
            ? (storedReference(for: image) ?? image.repoTags.first)
            : nil
        let imagesBefore = images
        let tags = Set(image.repoTags)
        deletingImageIDs.insert(image.id)
        tags.forEach { deletingImageIDs.insert("tag:\($0)") }
        images.removeAll { $0.id == image.id }
        saveCachedImages()

        var failed: Error?
        var engineRemoved = false
        if engineState == .ready {
            do {
                try await host.removeImage(id: image.id)
                engineRemoved = true
                markGuestChanged(.images)
                note(L("journal.image.removed", tags.first ?? image.id))
            } catch {
                failed = error
            }
        } else {
            failed = QEMUEngineHost.HostError.engineNotStarted
        }

        // Движок не готов или соединение потеряно (-1005): удаление из движка
        // откладываем в сохраняемую очередь, а не теряем. Хранилище iPhone —
        // источник правды, поэтому чистим его сразу; журнал «удалён с iPhone»
        // напишем только после фактического удаления из обоих мест.
        let unavailable: Bool
        if let failed {
            unavailable = ImageDeletionRules.shouldQueue(engineReady: engineState == .ready, error: failed)
                || Self.isHostNotStarted(failed)
        } else {
            unavailable = false
        }
        if let failed, unavailable {
            let reference = storeReference ?? image.repoTags.first ?? image.id
            enqueuePendingDeletion(
                reference: reference,
                engineID: image.id,
                repoTags: Array(tags)
            )
            note(L("journal.image.remove.queued", reference))
            if let storeReference {
                _ = deleteStoredImage(reference: storeReference, announce: false)
            }
            deletingImageIDs.remove(image.id)
            tags.forEach { deletingImageIDs.remove("tag:\($0)") }
            knownImages.subtract(tags.map(ImageName.key))
            engineImageTags.subtract(tags.map(ImageName.key))
            await refreshEngineState()
            return
        }

        deletingImageIDs.remove(image.id)
        tags.forEach { deletingImageIDs.remove("tag:\($0)") }

        if let failed {
            note(L("journal.image.remove.failed", failed))
            images = imagesBefore
            saveCachedImages()
            fail(L("error.image.remove", Self.reason(for: failed)), error: failed)
            return
        }
        // Образ лежал в двух местах — убираем и копию в хранилище телефона:
        // иначе строка осталась бы в списке после «удалено» (и заняла бы место).
        var storeRemoved = false
        if let storeReference {
            storeRemoved = deleteStoredImage(reference: storeReference, announce: false)
            if ImageDeletionRules.logsRemovedFromPhone(storeRemoved: storeRemoved, engineRemoved: engineRemoved) {
                note(L("journal.image.removed.from.phone", storeReference))
            }
        }
        // Образа в госте больше нет — и «мы точно знаем, что он есть» тоже нет:
        // иначе сервис, которому он нужен, никогда не получит предложения
        // скачать его заново.
        knownImages.subtract(tags.map(ImageName.key))
        engineImageTags.subtract(tags.map(ImageName.key))
        await refreshEngineState()
    }

    /// Движок в этом процессе не запущен/не готов: это не отказ удаления, а
    /// повод отложить его до готовности.
    private static func isHostNotStarted(_ error: Error) -> Bool {
        guard let hostError = error as? QEMUEngineHost.HostError else { return false }
        switch hostError {
        case .engineNotStarted, .notReady: return true
        case .guestImageMissing, .startFailed: return false
        }
    }

    /// Строка хранилища, которая соответствует этой строке списка: по digest
    /// манифеста, а если движок digest'а не знает — по имени образа.
    private func storedReference(for image: ImageSummary) -> String? {
        let digests = image.manifestDigests
        if let match = storedImages.first(where: { digests.contains($0.digest) }) {
            return match.reference
        }
        return storedImages.first { stored in
            image.repoTags.contains { ImageName.same($0, stored.reference) }
        }?.reference
    }

    /// Удаляет образ из хранилища iPhone вместе с его блобами (общие с другими
    /// образами слои остаются — это считает `ImageLayout`). Возвращает `true`,
    /// если хранилище действительно очищено.
    @discardableResult
    private func deleteStoredImage(reference: String, announce: Bool = true) -> Bool {
        guard !reference.isEmpty, let layout = ImageStore.layout() else { return false }
        do {
            try layout.removeImage(reference: reference)
            if announce {
                note(L("journal.image.removed.from.phone", reference))
            }
        } catch {
            fail(L("error.image.remove.ref", reference, error), error: error)
            return false
        }
        reloadStoredImages()
        saveCachedImages()
        return true
    }

    // MARK: - Очередь отложенных удалений и сверка iPhone↔docker (t_71caa17a)

    private func pendingDeletionQueue() -> PendingImageDeletions? {
        ImageStore.root().map(PendingImageDeletions.init(storeRoot:))
    }

    private func enqueuePendingDeletion(reference: String, engineID: String?, repoTags: [String]) {
        guard let queue = pendingDeletionQueue() else { return }
        do {
            try queue.add(PendingImageDeletion(reference: reference, engineID: engineID, repoTags: repoTags))
        } catch {
            note(L("journal.image.remove.failed", error))
        }
    }

    /// Выполняет отложенные удаления, когда движок снова готов (и при старте).
    func processPendingImageDeletions() async {
        guard engineState == .ready, let queue = pendingDeletionQueue() else { return }
        let items = queue.load()
        guard !items.isEmpty else { return }
        for item in items {
            let id = item.engineID ?? item.reference
            do {
                try await host.removeImage(id: id)
            } catch {
                if ImageDeletionRules.shouldQueue(engineReady: engineState == .ready, error: error)
                    || Self.isHostNotStarted(error) {
                    return
                }
                if case DockerClientError.unexpectedStatus(404, _) = error {
                    // Образа в движке уже нет — считаем удаление выполненным.
                } else {
                    note(L("journal.image.remove.failed", error))
                    continue
                }
            }
            _ = try? queue.remove(reference: item.reference)
            let keys = item.repoTags.map(ImageName.key)
            knownImages.subtract(keys)
            engineImageTags.subtract(keys)
            markGuestChanged(.images)
            note(L("journal.image.removed.from.phone", item.reference))
        }
    }

    /// Сверка «docker ↔ хранилище iPhone»: iPhone — источник правды.
    /// Образы, которых нет в хранилище, удаляются из движка; образы из
    /// хранилища, которых нет в движке, импортируются по одному.
    func reconcileImagesWithStore() async {
        guard engineState == .ready else { return }
        let importsActive = importStates.values.contains { state in
            switch state {
            case .buildingArchive, .transferring, .extracting, .importing: return true
            case .idle, .queued, .loaded, .failed, .cancelled, .interrupted: return false
            }
        }
        guard !importsActive else { return }
        guard let live = try? await host.images() else { return }
        let queue = pendingDeletionQueue()
        let pending = Set((queue?.load() ?? []).map(\.reference))
        let busy = Set(importStates.compactMap { key, state -> String? in
            switch state {
            case .queued, .buildingArchive, .transferring, .extracting, .importing: return key
            case .idle, .loaded, .failed, .cancelled, .interrupted: return nil
            }
        }).union(importQueue)
        let plan = ImageReconcile.plan(
            stored: storedImages,
            engine: live,
            pendingDeletions: pending,
            busy: busy
        )
        var removedAny = false
        for row in plan.imagesToRemove {
            guard !deletingImageIDs.contains(row.id) else { continue }
            do {
                try await host.removeImage(id: row.id)
                removedAny = true
                note(L("journal.image.reconciled.removed", row.repoTags.first ?? row.id))
            } catch {
                continue
            }
        }
        if removedAny {
            markGuestChanged(.images)
            engineImageTags = Set(live.filter { row in
                !plan.imagesToRemove.contains { $0.id == row.id }
            }.flatMap { $0.repoTags }.map(ImageName.key))
        }
        for reference in plan.referencesToImport {
            importStoredImage(reference)
        }
        if removedAny {
            await refreshEngineState()
        }
    }

    /// Контейнеры, которые живут из этого образа (по тегу или по id).
    ///
    /// Нужно перед удалением образа: docker снимает образ даже под живыми
    /// контейнерами, и молчать об этом нельзя — перезапустить их без образа
    /// не получится.
    func containerNames(using image: ImageSummary) -> [String] {
        // «Живёт из этого образа» — по канонической ссылке: контейнер помнит
        // `codercom/code-server:latest`, строка может быть названа иначе
        // (`t_322a4e89`).
        let keys = Set(image.repoTags.map(ImageName.key))
        return containers
            .filter { keys.contains(ImageName.key($0.image)) || $0.image == image.id }
            .map(\.displayName)
    }

    /// Подпись образа на карточке: сырой `sha256:…` ничего не говорит, и это
    /// признак того, что образа в госте больше нет.
    static func imageTitle(_ reference: String) -> String {
        reference.hasPrefix("sha256:") ? L("journal.image.removed.by.id") : reference
    }

    /// Сколько ждём ответа демона, прежде чем сказать «среда не отвечает».
    ///
    /// Молчащий движок не должен держать человека у экрана: причина и
    /// «Повторить» появляются за эти секунды. Замер идёт по одному запросу к
    /// демону, а не по самому удалению: под TCI stop+remove честно идут
    /// десятки секунд, и это не повод называть удаление провалившимся.
    static let removalSilenceLimit: Duration = .seconds(5)

    /// Чем закончилась попытка удаления.
    private enum RemovalStep: Sendable, Equatable {
        case removed
        case failed(LocalizedMessage)
    }

    /// Чем закончилось ожидание удаления: ответ или молчание дольше предела.
    private enum RemovalWait: Sendable {
        case step(RemovalStep)
        case silent
    }

    /// Ждёт удаление не дольше `silence`, но саму задачу не отменяет.
    ///
    /// Нужно, чтобы «среда молчит» и «среда думает долго» были разными
    /// ответами: человек получает причину и «Повторить», а запрос продолжает
    /// идти и может ещё успеть убрать контейнер.
    private static func waitForRemoval(
        _ removal: Task<RemovalStep, Never>,
        silence: Duration
    ) async -> RemovalWait {
        await withTaskGroup(of: RemovalWait.self) { group in
            group.addTask { .step(await removal.value) }
            group.addTask {
                try? await Task.sleep(for: silence)
                return .silent
            }
            let first = await group.next() ?? .silent
            group.cancelAll()
            return first
        }
    }

    /// Останавливает и удаляет контейнер.
    ///
    /// Три правила, без которых карточка «залипала» (`t_f41db789`, дефект 2):
    /// - **идемпотентность**: «нет такого контейнера» — успех, а не ошибка;
    /// - **причина словами**: неудача не прячется в журнал, а называется на
    ///   карточке и в диалоге с кнопкой «Повторить»;
    /// - **никакой «зомби»-карточки**: пока удаление не удалось, контейнер
    ///   остаётся видимым с подписью, а не исчезает молча.
    ///
    /// Возвращает `true`, если контейнера больше нет.
    @discardableResult
    func removeContainer(
        id: String,
        title: String? = nil,
        serviceID: String? = nil,
        dropVolumes: Bool = true
    ) async -> Bool {
        guard !readinessGate.isBlocked else {
            refuseOperationWhileSyncing()
            return false
        }
        // Убираем карточку сразу: ответ демона под TCI идёт десятки секунд, и
        // держать человека у «удаляется…» незачем. Не вышло — вернём ниже.
        let before = containers
        containers.removeAll { $0.id == id }
        running.removeAll { $0.containerID == id }
        // Отметка «удалён» и запись кэша — сразу: иначе опрос, отправленный до
        // удаления, вернёт карточку вместе с её портом, а после перезапуска
        // приложения она всплывёт ещё и из `containers.cache.json`
        // (`t_b2002cb4`). Порт на телефоне освобождается тем же движением.
        removals.mark(id)
        saveCachedContainers()
        await releaseForward(serviceID: serviceID)

        // Удаление начинаем сразу, без предварительного опроса «среда
        // отвечает»: под TCI живая, но занятая среда отвечает на список
        // контейнеров за 5–18 с, и короткий опрос объявлял её мёртвой —
        // удаление не начиналось, контейнер оставался жить, сервис
        // возвращался в список с «среда не отвечает». Замер 13.12 14:50:
        // опрос дал отказ, а через секунду демон ответил 200. Поэтому
        // опрашиваем не «до», а само удаление: молчание дольше
        // `removalSilenceLimit` показываем человеку, но запрос не отменяем —
        // среда может просто долго думать, и запоздавший успех снимает ошибку.
        markGuestChanged(.containers)
        let removal = Task { [host] () -> RemovalStep in
            do {
                try await host.removeService(containerID: id, dropVolumes: dropVolumes)
                return .removed
            } catch {
                note(L("journal.container.remove.failed", String(id.prefix(12)), error))
                switch ContainerRemovalRules.outcome(for: error) {
                case .removed, .alreadyGone:
                    // Повторный вызов на уже удалённом контейнере — успех.
                    return .removed
                case .failed(let reason):
                    return .failed(reason)
                }
            }
        }

        let step: RemovalStep
        switch await Self.waitForRemoval(removal, silence: Self.removalSilenceLimit) {
        case .step(let value):
            step = value
        case .silent:
            // Человеку — причина и «Повторить» за `removalSilenceLimit`, а сам
            // запрос продолжает идти: «зомби»-карточки не будет ни в одну
            // сторону. Успех с опозданием снимет ошибку и не вернёт сервис.
            note(L("journal.container.remove.no.answer", String(id.prefix(12))))
            failDelete(
                id: id,
                title: title,
                reason: .text("container.removal.no.answer"),
                serviceID: serviceID,
                dropVolumes: dropVolumes
            )
            let late = await removal.value
            if case .removed = late {
                deleteFailure = nil
                note(L("journal.container.removed.late", String(id.prefix(12))))
                if let serviceID { servicePhases[serviceID] = nil }
                await refreshEngineState()
                // Удаление последнего контейнера гасит Docker после паузы.
                await scheduleIdleStop()
                return true
            }
            // Контейнер жив: снимаем отметку, иначе опрос его больше не покажет
            // никогда — а удалять надо именно его.
            removals.unmark(id)
            saveCachedContainers()
            return false
        }

        switch step {
        case .removed:
            note(L("journal.container.removed", String(id.prefix(12))))
            deleteFailure = nil
            if let serviceID { servicePhases[serviceID] = nil }
            await refreshEngineState()
            // Удаление последнего контейнера гасит Docker после паузы.
            await scheduleIdleStop()
            return true
        case .failed(let reason):
            // Демон ответил отказом — контейнер в госте остался: вернуть строку
            // списка, иначе исчезнувшая карточка врёт, что его нет.
            containers = before
            removals.unmark(id)
            saveCachedContainers()
            note(L("journal.container.remove.reason", String(id.prefix(12)), coreText(reason)))
            failDelete(id: id, title: title, reason: reason, serviceID: serviceID, dropVolumes: dropVolumes)
            return false
        }
    }

    /// Запоминает неудачу удаления: причина на карточке + диалог с «Повторить».
    private func failDelete(
        id: String,
        title: String?,
        reason: LocalizedMessage,
        serviceID: String?,
        dropVolumes: Bool
    ) {
        if let serviceID {
            servicePhases[serviceID] = L("status.remove.failed", coreText(reason))
        }
        deleteFailure = DeleteFailure(
            id: id,
            title: title ?? String(id.prefix(12)),
            reason: reason,
            containerID: id,
            serviceID: serviceID,
            dropVolumes: dropVolumes
        )
    }

    /// Неудачное удаление: что именно не удалилось, почему и чем повторить.
    ///
    /// Отдельный тип, а не строка: диалог должен уметь повторить **ту же**
    /// операцию, а не «удалить вообще всё».
    struct DeleteFailure: Identifiable, Equatable {
        var id: String
        var title: String
        var reason: LocalizedMessage
        var containerID: String
        var serviceID: String?
        var dropVolumes: Bool

        /// Строка диалога: подпись карточки (имя как есть) и причина словами.
        var message: String { "«\(title)»: \(coreText(reason))" }
    }

    /// Последняя неудача удаления — показывается диалогом с «Повторить».
    private(set) var deleteFailure: DeleteFailure?

    func dismissDeleteFailure() {
        deleteFailure = nil
    }

    /// Повтор удаления после неудачи: та же операция, тот же контейнер.
    ///
    /// Сервис возвращался в список после неудачи — значит, перед повтором его
    /// надо снова убрать, а если не выйдет опять, вернуть обратно: карточка не
    /// должна исчезать, пока контейнер жив.
    func retryDelete(_ failure: DeleteFailure) async {
        deleteFailure = nil
        let service = failure.serviceID.flatMap { id in
            allServices.first { $0.id == id }
        }
        if let service { forgetService(service) }
        let removed = await removeContainer(
            id: failure.containerID,
            title: failure.title,
            serviceID: failure.serviceID,
            dropVolumes: failure.dropVolumes
        )
        if !removed, let service { restoreService(service) }
    }

    /// Запущенные контейнеры сверху, остальные — по имени.
    var sortedContainers: [ContainerSummary] {
        containers.sorted { lhs, rhs in
            if lhs.state.isRunning != rhs.state.isRunning { return lhs.state.isRunning }
            return lhs.displayName < rhs.displayName
        }
    }

    /// Фактическое состояние контейнера сервиса: то, что видно в настройках.
    ///
    /// Не путать с «у сервиса есть контейнер»: остановленный контейнер — это
    /// тоже контейнер, но назвать его запущенным нельзя, и настройки у него
    /// менять можно. Раньше настройки отвечали именно на второй вопрос, и
    /// владелец видел «запущен» у остановленного контейнера.
    func runtimeState(serviceID: String) -> ContainerRuntimeState {
        let containerID = ownership.containerByService[serviceID]
        let container = containerID.flatMap { id in containers.first { $0.id == id } }
        let launched = running.contains { $0.id == serviceID }
        return ContainerRuntime.state(
            engineReady: engineState == .ready,
            containerExists: container != nil || launched,
            containerIsRunning: (container?.state.isRunning ?? false) || launched
        )
    }

    /// Контейнер сервиса жив прямо сейчас — та же правда, что на карточке.
    func isContainerLive(serviceID: String) -> Bool {
        runtimeState(serviceID: serviceID) == .running
    }

    /// Кто чей контейнер: разбор текущего снимка гостя (правила — в
    /// `ContainerOwnership`). Считается на месте, а не хранится: иначе карта
    /// расходилась бы с `containers` после каждого обновления.
    private var ownership: ContainerOwnership.Resolution {
        ContainerOwnership.resolve(
            services: allServices,
            containers: containers,
            bindings: ContainerBindings.live(bindings.mapValues { $0.containerID }, containers: containers)
        )
    }

    /// Контейнер сервиса, если он есть в госте.
    func containerID(for service: CatalogService) -> String? {
        ownership.containerByService[service.id]
    }

    func isStopping(serviceID: String) -> Bool {
        stopSessions[serviceID] != nil
    }

    /// Кнопка остановки сервиса: `nil` — остановка не идёт, и карточка решает
    /// по состоянию контейнера («Запустить» или «Остановить»).
    ///
    /// Отдаём ступень как есть, без `advanced(at:)`: секунды тикают в карточке
    /// (`TimelineView`), поэтому на десятой секунде кнопка становится
    /// принудительной без ожидания следующего опроса модели.
    func stopButton(serviceID: String) -> StopButton? {
        stopSessions[serviceID]?.button
    }

    /// Размеры папок с данными. Отдельно от общего обновления: `system/df`
    /// дороже списка и нужен только на экране «Данные».
    func refreshVolumeSizes() async {
        guard engineState == .ready else { return }
        if let sizes = try? await host.volumeUsage() {
            volumeSizes = sizes
        }
    }

    /// Перечитывает контейнеры и образы. Вызывается после каждого действия и по
    /// кнопке «обновить»: под эмуляцией состояние меняется медленно и асинхронно.
    func refreshEngineState() async {
        guard engineState == .ready else { return }
        guard let fetched = try? await host.containers() else {
            // Демон не ответил: проба `/version` обновит готовность
            // (`DaemonReadiness`), и строка состояния скажет «Ошибка», а не
            // «Docker работает» по прошлому ответу. Один отбитый список под TCI
            // — ещё не смерть (13.12: отказ, а через секунду ответ 200).
            _ = await probeDocker()
            return
        }
        // Удалённый контейнер не возвращается снимком, отправленным до удаления:
        // его карточка и порт остаются скрытыми, пока демон не подтвердит, что
        // контейнера нет (`t_b2002cb4`).
        containers = removals.filter(fetched)
        noteStaleBindingsIfNeeded()
        if readinessGate.isCollecting { readinessGate.collect(.containers) }
        // Отказ принудительной остановки не вечен: контейнер мог встать сам или
        // его сняли извне. Демон ответил — правда известна, и держать на
        // карточке «Не удалось остановить» незачем (`t_94b07ddc`).
        clearSettledStopFailures()
        // Демон ответил — значит среда жива, и «на паузе» больше не правда.
        isSuspended = false
        // Список пришёл от демона — это ответ, даже если `/version` отдельно не
        // спрашивали: счётчик молчания начинается заново.
        daemonHealth.answered()
        saveCachedContainers()
        // Записи удалённых сервисов выбрасываются: порт считается по
        // актуальному состоянию, а не по памяти о прошлом.
        prunePorts()
        if let fetchedVolumes = try? await host.volumes() {
            volumes = fetchedVolumes.sorted { $0.name < $1.name }
        }
        // Папки, которые Docker завёл сам, запоминаем под читаемыми именами:
        // иначе они навсегда останутся хешами (`t_68dbd0bf`).
        adoptAutomaticVolumes()
        let importsActive = importStates.values.contains { state in
            switch state {
            case .buildingArchive, .transferring, .extracting, .importing: return true
            case .idle, .queued, .loaded, .failed, .cancelled, .interrupted: return false
            }
        }
        // Шлюз готовности обязан увидеть список образов: прерванный импорт не
        // мешает опросу, а активный импорт — мешает и вне шлюза.
        let pollImages = readinessGate.isCollecting
            ? !importsActive
            : ImageImport.shouldPollImages(states: importStates)
        var imageError: Error?
        if pollImages {
            do {
                let fetchedImages = try await host.images()
                imagesFetchNoteThrottle.reset()
                let fromEngine = fetchedImages.filter { image in
                    !deletingImageIDs.contains(image.id)
                        && !image.repoTags.contains(where: { tag in
                            deletingImageIDs.contains("tag:\(tag)")
                        })
                }
                // Строки движка — его правда; скачанные на iPhone дополняют список:
                // образ может лежать в хранилище и ещё не быть в движке. Идущие
                // загрузки движок не знает вовсе, поэтому их строки здесь не
                // хранятся, а считаются из модели загрузок (`imageRows`): ни
                // обновление списка, ни смена вкладки не могут стереть строку
                // качающегося образа.
                images = ImageCatalog.merge(stored: storedImages, engine: fromEngine)
                engineImageTags = Set(fromEngine.flatMap { $0.repoTags }.map(ImageName.key))
                knownImages = engineImageTags.union(storedImages.map(\.canonical))
                saveCachedImages()
                if readinessGate.isCollecting { readinessGate.collect(.images) }
            } catch {
                imageError = error
                do {
                    let retry = try await host.images()
                    imagesFetchNoteThrottle.reset()
                    images = ImageCatalog.merge(stored: storedImages, engine: retry)
                    engineImageTags = Set(retry.flatMap { $0.repoTags }.map(ImageName.key))
                    knownImages = engineImageTags.union(storedImages.map(\.canonical))
                    saveCachedImages()
                    if readinessGate.isCollecting { readinessGate.collect(.images) }
                    imageError = nil
                } catch {
                    imageError = error
                }
            }
        }
        // Пока идёт импорт, список образов Docker не опрашиваем: запросы к
        // демону конкурируют с `docker load`, а ответ «только хранилище»
        // каждые 15 секунд давал спам «список образов Docker не прочитался»
        // (`t_b821febb`). Состояние импорта уже показывает `imageStatus`.
        // Список движка не прочитался — это не «образов нет», а «мы их не
        // видим»: молчать нельзя, но и спамить каждые 15 с незачем — не чаще
        // раза в 60 с. Если демон ещё запускается — говорим это словами.
        if let imageError, !importsActive,
           imagesFetchNoteThrottle.shouldNote(at: Date()) {
            if imageError is DockerDaemonInitializing {
                note(L("journal.images.list.initializing"))
            } else {
                note(L("journal.images.list.unreadable"))
            }
        }
        // Образы перечитаны: кому он больше не нужен ждать — тот запускается
        // сам, без пересоздания контейнера.
        resumeImageWaits()
        let alive = Set(fetched.map { $0.id })
        // Записи о запущенном держим только пока контейнер существует.
        running.removeAll { item in
            !alive.contains(item.containerID) && !stoppingServiceIDs.contains(item.id)
        }
        refreshReachability()
        syncHttpsProxies()
    }

    /// Запущенные контейнеры, которым нужен https-адрес.
    var httpsContainers: [HttpsContainer] {
        cards.compactMap { card in
            guard card.state?.isRunning == true, let port = card.hostPort else { return nil }
            return HttpsContainer(id: card.id, name: card.name, hostPort: port)
        }
    }

    /// Приводит https-прокси в соответствие с запущенными контейнерами.
    ///
    /// Зовётся после каждого обновления списка и при переключении настройки:
    /// контейнер запустили — прокси появился, остановили — исчез. Порт и
    /// сертификат при этом не меняются, пока контейнер жив.
    func syncHttpsProxies() {
        https.sync(containers: httpsContainers)
    }

    /// Удаляет контейнеры, которым больше не соответствует ни один сервис.
    ///
    /// Ручного удаления таких контейнеров в интерфейсе нет: если сервиса нет
    /// (его удалили или он не сохранился), контейнер — мусор, и приложение
    /// убирает его само. Ограничение обязательное: трогаем только контейнеры с
    /// нашей меткой или историческим именем `stead-*`.
    /// Последняя ошибка запуска — показывается на экране сервиса.
    var serviceError: String?
    /// Всплывающее уведомление о неудачном запуске: короткий текст ошибки.
    var failureMessage: String?
    /// Сырой текст ошибки для экрана «Подробности»: код, домен, адрес.
    var failureDetails: String?
    /// Короткое сообщение внизу экрана: итог действия, который не ошибка
    /// («Запуск отменён»). Сам гаснет через несколько секунд.
    var toast: String?
    private var toastTask: Task<Void, Never>?

    /// Почему не удался запуск — по сервисам.
    ///
    /// Это состояние карточки, а не общий алерт: человек лечит его оттуда же,
    /// где увидел, — «Пересоздать» или «Сбросить состояние». Удаления среди
    /// этих выходов нет никогда: ошибка запуска не повод терять контейнер.
    private(set) var startFailures: [String: StartFailure] = [:]

    /// Сервисы, которые ждут свой образ: образа нет в Docker, и это не ошибка.
    ///
    /// Пока ожидание висит, карточка говорит «ждёт образ»/«образ
    /// подготавливается», а не просто «остановлен» (и тем более не «Не удалось
    /// запустить» с «Пересоздать»). Когда образ появился в Docker
    /// (`resumeImageWaits`), сервис запускается сам — без пересоздания.
    private(set) var imageWaits: [String: ImageWait] = [:]

    /// Сервис ждёт образ прямо сейчас.
    func imageWait(for serviceID: String) -> ImageWait? {
        imageWaits[serviceID]
    }

    /// Почему не удался запуск конкретного сервиса: причина словами.
    func startFailure(for serviceID: String) -> StartFailure? {
        startFailures[serviceID]
    }

    /// Сервис сейчас лечат: «Пересоздать» или «Сбросить состояние» идёт.
    /// Второе нажатие по тем же кнопкам ничего не делает — иначе два лечения
    /// шли бы по одному контейнеру наперегонки.
    private var recoveringServiceIDs: Set<String> = []

    func isRecovering(serviceID: String) -> Bool {
        recoveringServiceIDs.contains(serviceID)
    }

    /// Текст для «Подробностей»: причина, совет и журнал попытки целиком.
    func startFailureDetails(for serviceID: String) -> String? {
        guard let failure = startFailures[serviceID] else { return nil }
        return "\(coreText(StartFailure.cardTitle)): \(coreText(failure.reason))\n\n\(coreText(failure.advice))\n\n\(failure.details)"
    }

    /// Показывает короткое сообщение и снимает его через три секунды.
    func flash(_ text: String) {
        toast = text
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard !Task.isCancelled else { return }
            self?.toast = nil
        }
    }
    /// Запрос на скачивание образа: показывается окно «Нет образа. Скачать?».
    struct DownloadOffer: Identifiable, Equatable {
        var reference: String
        var serviceID: String
        var serviceTitle: String
        var id: String { "\(serviceID)|\(reference)" }
    }

    /// Очередь предложений скачать отсутствующий образ.
    ///
    /// Очередь, а не одно поле: пакетный запуск упирается в несколько образов
    /// сразу, и одиночное поле молча теряло все предложения, кроме последнего —
    /// так же, как при двух быстрых нажатиях на разные карточки.
    private(set) var downloadOffers: [DownloadOffer] = []

    /// Первое предложение — то, что показывает алерт.
    var downloadOffer: DownloadOffer? { downloadOffers.first }

    /// Ставит предложение в конец очереди, без дублей.
    func offerDownload(_ offer: DownloadOffer) {
        guard !downloadOffers.contains(where: { $0.id == offer.id }) else { return }
        downloadOffers.append(offer)
    }

    /// Закрывает текущее предложение; следующее покажется само.
    func dismissDownloadOffer() {
        guard !downloadOffers.isEmpty else { return }
        downloadOffers.removeFirst()
    }

    func runningService(for service: CatalogService) -> RunningService? {
        running.first { $0.id == service.id }
    }

    /// Запускает сервис в отдельной задаче, чтобы запуск можно было отменить.
    func start(_ service: CatalogService) {
        guard !readinessGate.isBlocked else {
            refuseOperationWhileSyncing()
            return
        }
        guard !busyServiceIDs.contains(service.id), startTasks[service.id] == nil else { return }
        // Уже идёт операция (например, скачивание или импорт): второй сессии и
        // второго запуска не надо.
        guard !startOperations.isRunning(serviceID: service.id) else { return }
        let stage: StartStage = engineState == .ready ? .starting : .engine
        startOperations.begin(serviceID: service.id, stage: stage, at: Date())
        launchStartTask(service)
    }

    /// Продолжение запуска, который ждал импорта образа: та же сессия и тот же
    /// секундомер, новый запуск не начинается.
    private func continueStartAfterImport(_ service: CatalogService) {
        guard !busyServiceIDs.contains(service.id), startTasks[service.id] == nil else { return }
        startOperations.advance(serviceID: service.id, to: engineState == .ready ? .starting : .engine)
        launchStartTask(service)
    }

    /// Одна задача запуска на сервис: её итог закрывает сессию и кнопку.
    private func launchStartTask(_ service: CatalogService) {
        startTasks[service.id] = Task { [weak self] in
            guard let self else { return }
            let outcome = await self.startService(service)
            await MainActor.run {
                self.completeStart(serviceID: service.id, outcome: outcome)
                self.startTasks[service.id] = nil
            }
        }
    }

    /// Отменяет запуск: пользователь передумал, пока шло скачивание, импорт
    /// или создание контейнера.
    ///
    /// Кнопка одна и та же на всех этапах: состояние операции решает, что
    /// именно прервать (``StartCancelTarget``). Отмена останавливает только
    /// работу приложения и не удаляет папки с данными; итог «Запуск отменён»
    /// приходит, когда этап действительно встал, а не в момент нажатия.
    func cancelStart(_ service: CatalogService) {
        let serviceID = service.id
        switch startOperations.requestCancel(serviceID: serviceID, at: Date()) {
        case .none:
            return
        case .queued:
            // Участник ещё в очереди пакетного запуска: убираем его до старта,
            // освобождать слот не нужно — он его не занимал.
            if let queued = batchQueue.firstIndex(of: serviceID) {
                batchQueue.remove(at: queued)
                batchServices[serviceID] = nil
            }
            completeCancelledStart(serviceID)
        case .launchTask:
            startTasks[serviceID]?.cancel()
            // Задачи уже нет (операция вернулась между этапами) — итог сразу.
            if startTasks[serviceID] == nil { completeCancelledStart(serviceID) }
        case .download:
            var references = downloads.records
                .filter { $0.serviceID == serviceID && $0.isRunning }
                .map(\.reference)
            // Загрузка могла быть начата кнопкой (без сервиса), а запуск
            // ждал её через `imageWaiters` — отменяем и её.
            for (key, waiter) in imageWaiters where waiter == serviceID {
                if let record = downloads.records.first(where: {
                    ImageName.key($0.reference) == key && $0.isRunning
                }), !references.contains(record.reference) {
                    references.append(record.reference)
                }
            }
            guard !references.isEmpty else {
                // Этап «проверка образа» идёт внутри задачи запуска, активной
                // загрузки нет: отменяем задачу, как обычный этап запуска.
                startTasks[serviceID]?.cancel()
                if startTasks[serviceID] == nil { completeCancelledStart(serviceID) }
                return
            }
            let hadTask = references.contains { downloadTasks[$0] != nil }
            for reference in references { cancelDownload(reference, quiet: true) }
            if !hadTask { completeCancelledStart(serviceID) }
        case .importImage:
            cancelImportWaiting(on: serviceID)
        }
    }

    /// Задача запуска закончилась: кнопка получает итог, операция закрывается.
    private func completeStart(serviceID: String, outcome: LaunchOutcome, at date: Date = Date()) {
        switch outcome {
        case .importing:
            // Операция продолжается импортом: сессия и секундомер живут дальше.
            return
        case .awaitingDownload:
            // Ожидание образа остаётся: карточка говорит «ждёт образ», пока
            // человек не согласится скачать или образ не появится в Docker.
            startOperations.clear(serviceID: serviceID)
        case .started:
            imageWaits.removeValue(forKey: serviceID)
            _ = startOperations.finish(serviceID: serviceID, running: true, failed: false, at: date)
        case .failed:
            imageWaits.removeValue(forKey: serviceID)
            _ = startOperations.finish(serviceID: serviceID, running: false, failed: true, at: date)
        case .cancelled:
            imageWaits.removeValue(forKey: serviceID)
            let result = startOperations.finish(serviceID: serviceID, running: false, failed: false, at: date)
            if result == .cancelled { announceStartCancelled(serviceID, at: date) }
        }
    }

    /// Отмена завершилась вне задачи запуска (очередь, скачивание, импорт).
    private func completeCancelledStart(_ serviceID: String, at date: Date = Date()) {
        imageWaits.removeValue(forKey: serviceID)
        let result = startOperations.finishCancelled(serviceID: serviceID, at: date)
        guard result == .cancelled else { return }
        announceStartCancelled(serviceID, at: date)
    }

    /// Итог отмены: журнал, лента, тост и возврат движка к обычному правилу
    /// простоя. Ровно один раз на операцию — зовётся из завершения.
    private func announceStartCancelled(_ serviceID: String, at date: Date) {
        servicePhases[serviceID] = nil
        record(L("journal.start.cancelled"), for: serviceID)
        if let service = allServices.first(where: { $0.id == serviceID }) {
            note(L("journal.service.start.cancelled", service.resolvedDisplayName))
        }
        flash(L("toast.start.cancelled"))
        // Итог «Запуск отменён» держится недолго: сообщение об уже случившемся
        // не должно висеть на карточке до следующего действия.
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(StartButton.cancelledGrace))
            self?.startOperations.clearIfExpired(serviceID: serviceID, at: Date())
        }
        Task { [weak self] in
            await self?.armIdleStopAfterCancelledStart()
        }
    }

    /// Движок, поднятый только ради отменённого запуска, выключается по
    /// обычному правилу — окно простоя 60 с (``EngineDemand/idleStopDelay``).
    /// Если движок ещё поднимается, отсчёт начнётся, когда он станет готов.
    private func armIdleStopAfterCancelledStart() async {
        switch engineState {
        case .ready:
            await scheduleIdleStop()
        case .preparing, .booting, .paused:
            idleStopWhenReady = true
        case .stopped, .failed:
            break
        }
    }

    /// Папки для путей, объявленных в образе как `VOLUME`, если человек их не
    /// закрыл своей папкой.
    ///
    /// Имя читаемое — `<контейнер>-<куда>-<id4>`. При повторном запуске того же
    /// сервиса находится прежняя папка по меткам: данные переживают пересоздание
    /// контейнера, а мусор из одинаковых папок не копится. Ошибка создания не
    /// превращается в отказ запуска: контейнер важнее, а зaведённый Docker'ом
    /// безымянный том потом покажется в «остатках» с кнопкой удаления.
    private func automaticVolumeBindings(
        for service: CatalogService,
        containerName: String,
        explicit: [String]
    ) async -> [String] {
        let declared = (try? await host.imageVolumes(reference: service.imageReference)) ?? []
        guard !declared.isEmpty else { return [] }
        let covered = Set(explicit.compactMap { VolumePlan.destination(of: $0) })
        var bindings: [String] = []
        for path in declared {
            let destination = path.hasPrefix("/") ? path : "/\(path)"
            guard !covered.contains(destination) else { continue }
            if let existing = VolumePlan.existingVolume(
                for: service.id,
                destination: destination,
                in: volumes
            ) {
                adoptRecord(
                    serviceID: service.id,
                    dockerName: existing.name,
                    destination: destination,
                    containerName: containerName
                )
                bindings.append("\(existing.name):\(destination)")
                continue
            }
            do {
                let name = automaticVolumeName(
                    container: containerName,
                    destination: destination,
                    taken: volumes.map(\.name) + bindings
                )
                let created = try await host.createVolume(
                    name: name,
                    labels: VolumePlan.labels(
                        serviceID: service.id,
                        container: containerName,
                        destination: destination
                    )
                )
                volumes.append(created)
                bindings.append("\(name):\(destination)")
                adoptRecord(
                    serviceID: service.id,
                    dockerName: name,
                    destination: destination,
                    containerName: containerName
                )
                note(L("journal.volume.autocreated", name, containerName))
            } catch {
                note(L("journal.volume.create.failed", destination, Self.reason(for: error)))
            }
        }
        return bindings
    }

    /// Читаемое имя свободной папки: `<контейнер>-<куда>-<id4>`. Хвост из
    /// четырёх знаков нужен только чтобы папки разных контейнеров не совпали.
    private func automaticVolumeName(container: String, destination: String, taken: [String]) -> String {
        let used = Set(taken)
        for _ in 0..<8 {
            let name = VolumeNaming.automaticName(
                container: container,
                destination: destination,
                id4: Self.shortID()
            )
            if !used.contains(name) { return name }
        }
        return VolumeNaming.automaticName(container: container, destination: destination, id4: Self.shortID())
    }

    /// Четыре hex-символа: хвост имени папки. Полный id человеку ничего не
    /// говорит, а папки разных контейнеров так не сталкиваются.
    private static func shortID() -> String {
        let hex = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        return String(hex.prefix(4))
    }

    /// Запускает сервис: контейнер в госте и проброс порта в loopback.
    ///
    /// Два шага обязательны оба: docker публикует порт внутри гостя (`-p`),
    /// QEMU — на телефоне (`hostfwd`). Пока не сделан второй, `http://127.0.0.1`
    /// отвечает отказом, поэтому адрес появляется только после публикации.
    private func startService(_ service: CatalogService) async -> LaunchOutcome {
        // Запусков может быть несколько сразу: каждый контейнер — своя
        // последовательность запросов к демону, и ждать чужой pull бессмысленно.
        guard !readinessGate.isBlocked else {
            refuseOperationWhileSyncing()
            return .cancelled
        }
        guard !busyServiceIDs.contains(service.id) else { return .started }
        serviceError = nil
        // Новая попытка — новая причина: старое «не удалось» на карточке
        // висело бы, пока идёт запуск.
        startFailures[service.id] = nil
        imageWaits.removeValue(forKey: service.id)
        busyServiceIDs.insert(service.id)
        // Фаза ставится сразу: между нажатием и первым запросом проходит время,
        // и карточка успевала показать «остановлен».
        servicePhases[service.id] = L("status.starting")
        startOperations.advance(serviceID: service.id, to: engineState == .ready ? .starting : .engine)
        defer {
            busyServiceIDs.remove(service.id)
        }

        // Docker по требованию: первый контейнер поднимает движок и ждёт, пока
        // демон ответит (`EngineDemand`). Выключенный Docker — не повод отказать
        // в запуске: именно нажатие «Запустить» и есть вход в подъём ВМ.
        cancelIdleStop(reason: L("journal.idle.cancelled.container"))
        if engineState != .ready {
            // Образ из хранилища iPhone при подъёме среды подключается гостём
            // из `oci.iso`: пока идёт этап образов, карточка говорит об этом,
            // а не просто «запускаю Docker».
            let booting = ImagePreparationRules.state(
                reference: service.imageDisplay,
                engine: engineReferences,
                stored: storedReferences,
                downloading: false,
                importing: false,
                engineReady: false
            )
            servicePhases[service.id] = booting == .importing
                ? L("status.preparing.image")
                : L("status.docker.starting")
            startOperations.advance(serviceID: service.id, to: .engine)
            record(L("journal.docker.off.starting"), for: service.id)
            note(L("journal.service.docker.off.starting", service.resolvedDisplayName))
            let ready = await ensureEngineReady()
            guard ready else {
                servicePhases[service.id] = nil
                if Task.isCancelled { return .cancelled }
                // Отказ среды — не отказ контейнера: карточка получает причину
                // и «Повторить» (`EngineDemand.offersRetry`), а не «Пересоздать».
                // Молчаливой очереди нет: человек видит, что Docker не поднялся.
                let reasonMessage = bootFailure?.headline
                    ?? .text("start.failure.reason.environment.no.answer")
                let reason = coreText(reasonMessage)
                startFailures[service.id] = EngineDemand.environmentFailure(
                    reason: reasonMessage,
                    details: L("error.start.container.docker.down", service.resolvedName, reason)
                )
                serviceError = "\(service.resolvedDisplayName): \(reason)"
                flash(L("error.docker.start.failed", reason))
                record(L("journal.docker.not.raised", reason), for: service.id)
                note(L("journal.service.docker.not.raised", service.resolvedDisplayName, reason))
                return .failed
            }
            // Отмена могла прийти в тот же миг, когда движок уже ответил:
            // запускать контейнер человек передумал, движок уйдёт по простою.
            if Task.isCancelled { return .cancelled }
            record(L("journal.docker.ready.starting"), for: service.id)
            servicePhases[service.id] = L("status.starting")
            startOperations.advance(serviceID: service.id, to: .starting)
        }

        do {
            try Task.checkCancellation()
            // Свежий снимок гостя: он нужен и для портов, и для имён. Один
            // запрос на запуск, а не по одному на каждый порт.
            // Удалённый контейнер в этом снимке тоже не участвует: иначе номер,
            // который он держал, снова покажется занятым (`t_b2002cb4`).
            let live = removals.filter((try? await host.containers()) ?? containers)
            try Task.checkCancellation()
            let livePorts = Set(live.flatMap { $0.publicPorts })
            // «80» значит «порт внутри контейнера 80»: на телефоне ему достаётся
            // первый свободный от 1024 (ниже — порты системы), а занятый номер
            // получает следующий свободный. Явно заданный «8080:80» уважаем как
            // есть, но только если 8080 не ниже порога: «80:80» на телефоне
            // невозможно, и вместо ошибки привилегий номер поднимается до 1024.
            var allocated = Set<Int>()
            var ports: [PortMapping] = []
            for raw in service.ports {
                var mapping = try PortMapping.parse(raw)
                let explicit = raw.contains(":")
                if !explicit || mapping.hostPort < PortPicker.deviceFloor {
                    mapping.hostPort = hostPort(
                        preferring: explicit ? mapping.containerPort : mapping.hostPort,
                        avoiding: allocated,
                        serviceID: service.id,
                        alsoOccupied: livePorts
                    )
                }
                allocated.insert(mapping.hostPort)
                ports.append(mapping)
            }
            let owners = ContainerOwnership.resolve(
                services: allServices,
                containers: live,
                bindings: ContainerBindings.live(bindings.mapValues { $0.containerID }, containers: live)
            )
            let ownContainer = owners.containerByService[service.id].flatMap { id in
                live.first { $0.id == id }
            }
            // Чужие имена заняты: контейнер другого сервиса переименовывать или
            // удалять нельзя, поэтому сервис получает свободное имя.
            var taken = Set(allServices.filter { $0.id != service.id }.map { $0.resolvedName })
            for container in live where owners.serviceByContainer[container.id] != service.id {
                taken.insert(container.displayName)
            }
            // Своё прежнее имя сохраняем, если оно ни с кем не конфликтует:
            // иначе в `docker ps` заводился бы новый контейнер, а старый повисал
            // сиротой.
            let name = (ownContainer?.displayName).flatMap { taken.contains($0) ? nil : $0 }
                ?? ContainerName.unique(service.resolvedName, taken: taken)
            // Пересоздаём только свой контейнер: чужой с этим именем не трогаем.
            let replaceContainerID = ownContainer?.id
            // Сеть группы: только если человек включил её у группы и сервис в
            // этой группе состоит. Контейнер вне группы — обычная сеть docker.
            let groupNetwork = networkName(for: service.id)
            let networkPlan = ContainerNetworkPlan(network: service.options?.network)
            // Одно согласованное написание для docker, журнала и подписей:
            // `codercom/code-server:latest`, а не `codercom/code-server`
            // (`t_322a4e89`). Сравнения при этом идут по `imageCanonical`.
            let reference = service.imageDisplay
            let print = fingerprint(service)

            // Тот же контейнер, те же настройки — просто запускаем его. Иначе
            // терялись анонимные тома: аккаунты и данные внутри сервиса.
            if let binding = bindings[service.id],
               binding.fingerprint == print,
               ContainerBindings.isLive(binding.containerID, in: containers) {
                servicePhases[service.id] = L("status.starting.container")
                startOperations.advance(serviceID: service.id, to: .starting)
                record(L("journal.container.existing", String(binding.containerID.prefix(12))), for: service.id)
                try Task.checkCancellation()
                do {
                    try await host.startExisting(containerID: binding.containerID)
                } catch {
                    // Таймаут `start` — тот же диагност-пакет, что и для `create`.
                    await noteDaemonHang(error, for: service.id)
                    throw error
                }
                markGuestChanged(.containers)
                if let mapping = ports.first, networkPlan.mode.publishesPorts {
                    // Порт берём из подобранных выше — там уже учтён порог 1024.
                    // Сохранённый за сервисом номер главнее: контейнер мог быть
                    // создан раньше, и его адрес уже известен человеку.
                    let hostPort = servicePorts[service.id] ?? mapping.hostPort
                    // Проброс запоминаем: если он не снимется, порт держит
                    // служба приложения, и сообщение обязано это назвать.
                    if (try? await host.publish(localPort: hostPort, guestPort: hostPort)) != nil {
                        forwardedPorts.insert(hostPort)
                    }
                    storePort(hostPort, for: service.id)
                    running.removeAll { $0.id == service.id }
                    running.append(
                        RunningService(
                            id: service.id,
                            title: service.resolvedDisplayName,
                            containerID: binding.containerID,
                            hostPort: hostPort,
                            // Адрес для показа в журнале: сетевой, тем же
                            // правилом, что «поделиться».
                            url: URL(string: LocalNetwork.endpoints(port: hostPort).shareURL
                                       ?? ServiceAddress.loopback(port: hostPort))
                        )
                    )
                }
                await refreshEngineState()
                // Контейнер запущен — это ответ демона делом: строка состояния
                // становится «работает» сейчас, а не на следующем опросе.
                daemonHealth.operationSucceeded()
                servicePhases[service.id] = nil
                return .started
            }

            try Task.checkCancellation()
            // Образ ещё готовится (качается или импортируется): запуск не
            // пытается создать контейнер и не пишет ошибку, а ждёт готовности
            // и продолжится сам — одной операцией с той же кнопкой «Отменить».
            let preparing = imagePreparation(for: reference)
            if preparing.isPreparing {
                await waitForImage(service: service, reference: reference, preparation: preparing)
                return .importing
            }
            servicePhases[service.id] = L("status.creating.container")
            startOperations.advance(serviceID: service.id, to: .creating)
            record(L("journal.container.creating", name, reference), for: service.id)
            note(L("journal.service.creating.container", service.resolvedDisplayName, reference))

            // Образ мог объявить `VOLUME` (у memos это /var/opt/memos): тогда
            // Docker завёл бы на нём анонимный том с именем-хешем, которого
            // человек не создавал. Заводим папки сами — с читаемыми именами и
            // метками, — и контейнер монтирует уже их (`t_68dbd0bf`).
            servicePhases[service.id] = L("status.preparing.volumes")
            let automaticVolumes = await automaticVolumeBindings(
                for: service,
                containerName: name,
                explicit: service.volumes
            )
            try Task.checkCancellation()

            // Сначала просто создаём: образ может уже лежать в госте, и тогда в
            // сеть не идём вовсе. Если демон ответил «нет образа» — скачиваем и
            // повторяем. Кэш образов для этого решения не используется: он
            // бывает устаревшим и приводил к «образ не скачан» при живом образе.
            var containerID: String
            // Контейнер в госте — изменение состояния: снимок, снятый до него,
            // помнил бы среду без этого контейнера.
            markGuestChanged(.containers)
            do {
                containerID = try await host.startService(
                    image: reference,
                    name: name,
                    ports: ports,
                    volumes: VolumePlan.binds(
                        spec: service.volumes + automaticVolumes,
                        adopted: adoptedVolumeRecords[service.id] ?? []
                    ),
                    environment: service.environment,
                    memoryMB: service.memoryLimitMB,
                    serviceID: service.id,
                    imagePresent: true,
                    replaceContainerID: replaceContainerID,
                    groupNetwork: groupNetwork,
                    options: service.options
                )
            } catch {
                // Демон не ответил на `create` за 20 с: собираем причину сразу
                // в журнал (`docker info`, df, dmesg/ps гостя), чтобы следующий
                // раз не гадать по скриншотам (`t_d1bb4b19`).
                await noteDaemonHang(error, for: service.id)
                // Образ мог исчезнуть из Docker, пока готовился (удаление,
                // сброс) — это не отказ запуска: ждём ту же подготовку.
                let latePreparation = imagePreparation(for: reference)
                if Self.isMissingImage(error), latePreparation.isPreparing {
                    await waitForImage(service: service, reference: reference, preparation: latePreparation)
                    return .importing
                }
                guard Self.isMissingImage(error) else { throw error }
                // Демон сказал «нет образа» — но это не значит «нет нигде».
                // Скачанный на iPhone образ импортируется, и контейнер
                // запускается сам: предлагать скачивание для него нельзя
                // (`t_969daa28`).
                let plan = ImageImport.plan(
                    reference: reference,
                    engine: engineReferences,
                    stored: storedReferences
                )
                // Импорт ищет архив в индексе по тому написанию, под которым
                // образ скачали: `nginx` в настройках против `nginx:latest` в
                // хранилище — один образ, но имя другое (`t_322a4e89`).
                if plan == .importFromStore,
                   let stored = ImageImport.storedSpelling(
                       of: reference,
                       in: storedImages.map(\.reference)
                   ) {
                    record(L("journal.image.import.from.phone", reference), for: service.id)
                    note(L("journal.service.importing.image", service.resolvedDisplayName, reference))
                    // Образ есть на телефоне, но не в Docker — это ожидание
                    // («образ подготавливается»), а не отказ запуска.
                    imageWaits[service.id] = ImageWait(reference: reference, stage: .preparing, since: Date())
                    imageWaiters[ImageName.key(reference)] = service.id
                    // Фазу не пишем в `servicePhases`: карточка показывает тот же
                    // статус импорта, что и раздел «Образы» (`imageStatus`), без
                    // второго источника истины.
                    servicePhases[service.id] = nil
                    startOperations.advance(serviceID: service.id, to: .importing)
                    importStoredImage(stored, thenStart: service.id)
                    return .importing
                }
                // Образа нет нигде: не качаем молча, а спрашиваем. Пользователь
                // мог ошибиться в имени — тогда скачивание только добавит мусор.
                record(L("journal.image.not.in.guest", reference), for: service.id)
                // Ожидание образа — состояние карточки («ждёт образ»), а не
                // ошибка запуска: «Пересоздать»/«Сбросить состояние» не нужны.
                imageWaits[service.id] = ImageWait(reference: reference, stage: .downloading, since: Date())
                imageWaiters[ImageName.key(reference)] = service.id
                record(L("journal.image.waiting", reference), for: service.id)
                // Архитектуру узнаём ещё до вопроса о скачивании: `amd64`-образ
                // тянется сотнями мегабайт и падает на старте сырым текстом
                // Docker. Отказ — словами и сразу, без похода в реестр за слоями.
                startOperations.advance(serviceID: service.id, to: .digest)
                do {
                    try await ensureImageRunsOnPhone(reference: reference)
                } catch {
                    // Не та архитектура — настоящая ошибка, а не ожидание.
                    imageWaits.removeValue(forKey: service.id)
                    imageWaiters.removeValue(forKey: ImageName.key(reference))
                    throw error
                }
                guard !Task.isCancelled else {
                    imageWaits.removeValue(forKey: service.id)
                    imageWaiters.removeValue(forKey: ImageName.key(reference))
                    throw CancellationError()
                }
                offerDownload(DownloadOffer(
                    reference: reference,
                    serviceID: service.id,
                    serviceTitle: service.resolvedDisplayName
                ))
                servicePhases[service.id] = nil
                return .awaitingDownload
            }

            // Пока качался образ и создавался контейнер, сервис могли удалить
            // или человек мог нажать «Отменить». Контейнер только что создан и
            // запущен — его надо убрать, иначе он «всё равно запустился» и
            // висел бы в списке работающим вопреки отмене. Папки с данными при
            // отмене не трогаем: «передумал ждать» не значит «удали данные».
            if Task.isCancelled {
                try? await host.removeService(containerID: containerID, dropVolumes: false)
                return .cancelled
            }
            if !allServices.contains(where: { $0.id == service.id }) {
                try? await host.removeService(containerID: containerID, dropVolumes: true)
                record(L("journal.service.removed.during.start"), for: service.id)
                note(L("journal.service.removed.during.start.service", service.resolvedDisplayName))
                return .cancelled
            }
            // Контейнер уже создан и запущен: дальше — публикация порта и
            // ожидание ответа сервиса. С этой точки запуск считается успевшим:
            // отмена, пришедшая сейчас, даёт честное «успел, запущен».
            startOperations.advance(serviceID: service.id, to: .starting)
            var hostPort: Int?
            var url: URL?
            if let mapping = ports.first(where: { $0.proto == .tcp }), networkPlan.mode.publishesPorts {
                // Порт публикуется дважды: docker слушает его в госте, QEMU
                // пробрасывает в телефон на всех интерфейсах.
                try await host.publish(localPort: mapping.hostPort, guestPort: mapping.hostPort)
                forwardedPorts.insert(mapping.hostPort)
                hostPort = mapping.hostPort
                url = URL(string: LocalNetwork.endpoints(port: mapping.hostPort).shareURL
                          ?? ServiceAddress.loopback(port: mapping.hostPort))
                storePort(mapping.hostPort, for: service.id)
                record(L("journal.port.forwarded", mapping.hostPort), for: service.id)
                servicePhases[service.id] = L("status.waiting.service")
                startOperations.advance(serviceID: service.id, to: .waiting)
                if await probeReachability(serviceID: service.id, port: mapping.hostPort) {
                    record(L("journal.service.responding", mapping.hostPort), for: service.id)
                } else {
                    record(L("journal.service.no.answer", mapping.hostPort), for: service.id)
                }
            }

            if !networkPlan.mode.publishesPorts {
                // Режим `host`: порт живёт внутри среды, пробрасывать нечего.
                // Об этом говорим и в журнале, и в ленте — иначе «не открывается
                // в браузере» выглядело бы поломкой.
                record(L("journal.network.host"), for: service.id)
                note(L("journal.service.network.docker", service.resolvedDisplayName))
            }

            bindings[service.id] = ContainerBinding(containerID: containerID, fingerprint: print)
            saveBindings()
            running.removeAll { $0.id == service.id }
            running.append(
                RunningService(
                    id: service.id,
                    title: service.resolvedDisplayName,
                    containerID: containerID,
                    hostPort: hostPort,
                    url: url
                )
            )
            await refreshEngineState()
            // Контейнер создан и запущен — операция закончилась успехом. Строка
            // состояния перестаёт сомневаться сразу, без ожидания опроса: демон
            // только что ответил делом (дефект 14.12, #114).
            daemonHealth.operationSucceeded()
            servicePhases[service.id] = nil
            return .started
        } catch is CancellationError {
            servicePhases[service.id] = nil
            return .cancelled
        } catch {
            // Отмена своей же операции — не ошибка: молчим, тост покажет итог.
            guard !Self.isCancellation(error) else {
                servicePhases[service.id] = nil
                return .cancelled
            }
            // Ошибка становится состоянием карточки, а не только тостом:
            // причина словами и журнал попытки остаются на месте, пока
            // человек не нажмёт «Пересоздать» или «Сбросить состояние».
            // Контейнер при этом не удаляется ни при какой ошибке.
            var failure = StartFailureRules.classify(error, log: activity[service.id] ?? [])
            // «Порт занят» называет держателя: демон говорит только номер, а
            // человеку нужно знать, кто держит — контейнер, сервис или служба
            // приложения (`t_b2002cb4`).
            if failure.kind == .portBusy,
               let port = StartFailureRules.busyPort(in: error),
               let holder = occupancy(serviceID: service.id).holder(of: port) {
                failure.reason = LocalizedMessage(
                    "start.failure.reason.port.holder",
                    .number(port),
                    .message(holder.culprit)
                )
            }
            startFailures[service.id] = failure
            serviceError = "\(service.resolvedDisplayName): \(coreText(failure.reason))"
            record(L("journal.error", error), for: service.id)
            note(L("journal.service.start.failed", service.resolvedDisplayName, coreText(failure.reason)))
            fail("\(service.resolvedDisplayName): \(coreText(failure.reason))", error: error)
            servicePhases[service.id] = nil
            return .failed
        }
    }

    /// Ставит запуск в ожидание готовности образа: запоминает сервис, чтобы
    /// после загрузки/импорта он продолжился сам, и показывает прогресс вместо
    /// «не удалось запустить».
    private func waitForImage(
        service: CatalogService,
        reference: String,
        preparation: ImagePreparation
    ) async {
        let key = ImageName.key(reference)
        imageWaiters[key] = service.id
        // Ожидание — состояние карточки («ждёт образ» / «образ
        // подготавливается»), а не ошибка запуска.
        imageWaits[service.id] = ImageWait(
            reference: reference,
            stage: preparation == .downloading ? .downloading : .preparing,
            since: Date()
        )
        // Фазу не пишем в `servicePhases`: карточка берёт прогресс загрузки и
        // импорта из тех же записей, что и вкладка «Образы».
        servicePhases[service.id] = nil
        // Сброс состояния зовёт запуск напрямую, без `begin`: операция должна
        // существовать, иначе карточка предложит «Запустить» поверх ожидания.
        if !startOperations.isRunning(serviceID: service.id) {
            startOperations.begin(
                serviceID: service.id,
                stage: preparation == .downloading ? .digest : .importing,
                at: Date()
            )
        }
        if preparation == .downloading {
            if let snapshot = downloads.record(reference)?.snapshot {
                startOperations.advance(serviceID: service.id, to: Self.startStage(for: snapshot))
            } else {
                startOperations.advance(serviceID: service.id, to: .digest)
            }
        } else {
            if let jobKey = importJobKey(for: reference) {
                importThenStart[jobKey] = service.id
            }
            startOperations.advance(serviceID: service.id, to: .importing)
        }
        record(L("journal.service.waiting.image", reference), for: service.id)
        note(L("journal.service.waiting.image", service.resolvedDisplayName, reference))
    }

    /// Образ появился в Docker — сервисы, ждавшие его, запускаются сами, без
    /// пересоздания контейнера. Зовётся после каждого чтения списка образов
    /// движка (опрос, конец импорта, старт среды).
    private func resumeImageWaits() {
        guard !imageWaits.isEmpty else { return }
        for (serviceID, wait) in Array(imageWaits) {
            guard ImageWaitRules.isReady(wait, engine: engineImageTags) else { continue }
            guard let service = allServices.first(where: { $0.id == serviceID }) else {
                imageWaits.removeValue(forKey: serviceID)
                imageWaiters.removeValue(forKey: ImageName.key(wait.reference))
                continue
            }
            guard !busyServiceIDs.contains(serviceID), startTasks[serviceID] == nil,
                  !startOperations.isRunning(serviceID: serviceID) else { continue }
            imageWaits.removeValue(forKey: serviceID)
            imageWaiters.removeValue(forKey: ImageName.key(wait.reference))
            note(L("journal.service.image.appeared", service.resolvedDisplayName, wait.reference))
            record(L("journal.service.image.appeared", service.resolvedDisplayName, wait.reference), for: serviceID)
            start(service)
        }
    }

    /// Образы, которые скачиваются прямо сейчас: имя образа → название сервиса.
    /// Показываются во вкладке «Образы» до того, как появятся в госте.
    /// Образ, который нужен сервису, но в госте его нет.
    struct MissingImage: Identifiable, Equatable {
        var reference: String
        var serviceTitle: String
        var id: String { reference }
    }

    /// Единственная модель загрузок: запись на образ, из которой рисуются строка
    /// списка образов, блок прогресса и статус на карточке контейнера.
    ///
    /// Раньше запись и строка списка жили отдельно: строку вставляли в `images`
    /// руками и убирали руками, и обновление списка могло стереть её, пока
    /// загрузка шла. Отсюда «пропала на 31 %, потом появилась скачанной»
    /// (`t_f9169416`). Теперь строка — производная от записи.
    private(set) var downloads = DownloadBoard()

    /// Строки списка образов: правда движка и хранилища плюс идущие загрузки.
    /// Считается на месте, поэтому переключение вкладок и опрос движка не могут
    /// «потерять» качающийся образ.
    var imageRows: [ImageSummary] {
        images + downloads.rows(present: images)
    }

    /// Запись загрузки по имени образа.
    func download(for reference: String) -> ImageDownload? {
        downloads.record(reference)
    }

    /// Запись загрузки по id строки списка (`downloading-<образ>`). nil — строка
    /// не про загрузку.
    func download(rowID: String) -> ImageDownload? {
        DownloadBoard.reference(fromRow: rowID).flatMap { downloads.record($0) }
    }

    /// Имена образов, про которые мы точно знаем, что они в госте. Заполняется
    /// при чтении списка и сразу после скачивания: без этого каждый запуск
    /// начинался с сетевого запроса, и его таймаут превращался в «образ не
    /// скачался».
    ///
    /// Это **снимок последнего подтверждения демона, а не память навсегда**:
    /// множество заменяется при каждом успешном чтении списка и чистится при
    /// удалении образа. Иначе «предложить скачать» не возвращалось после
    /// «скачал → удалил образ» (`t_f41db789`, дефект 1).
    private var knownImages: Set<String> = []
    /// Образы, которые подтвердил демон (`/images/json`).
    ///
    /// Отдельно от `knownImages`: там объединение движка и хранилища, и по нему
    /// нельзя решить, загружен ли образ в Docker. Именно этот набор отвечает на
    /// вопрос «запускать сразу или импортировать» (`ImageImport.plan`).
    private var engineImageTags: Set<String> = []
    /// Ограничитель журнала о том, что список образов Docker не прочитался:
    /// не чаще раза в 60 с, пока опрос не начнёт отвечать (`t_cacac10e`).
    private var imagesFetchNoteThrottle = ImageImport.ListFetchNoteThrottle()
    /// Привязка сервиса к его контейнеру. Нужна, чтобы при повторном запуске не
    /// создавать контейнер заново: вместе с ним пропадали анонимные тома, то есть
    /// аккаунты и настройки внутри сервиса.
    struct ContainerBinding: Codable, Equatable {
        var containerID: String
        var fingerprint: String
    }

    private(set) var bindings: [String: ContainerBinding] = [:]

    /// Порт на телефоне для сервиса: тот же номер, что внутри, если он не ниже
    /// 1024 и свободен, иначе — по правилу `PortPicker`: ниже 1024 не выдаём
    /// вовсе, занятый получает следующий свободный (`80` → `1024`, `8080` занят
    /// → `8081`).
    ///
    /// Занятость — из последнего снимка контейнеров, из настроек сервисов и из
    /// портов самого приложения (hostfwd движка, QMP-монитор), то есть из памяти.
    /// Под TCI один запрос списка контейнеров — это сетевой раунд-трип к демону
    /// в госте; на каждое нажатие в поле порта он и делал ввод невыносимым
    /// («слишком долго ищет свободные порты»). Снимок обновляют опрос карточки
    /// (раз в 15 с) и каждое действие.
    ///
    /// Отвечает мгновенно — без обращения к движку: правило — `PortPicker`.
    /// `extra` — свежий снимок контейнеров, когда он уже под рукой (запуск).
    func hostPort(
        preferring preferred: Int,
        avoiding taken: Set<Int> = [],
        serviceID: String? = nil,
        alsoOccupied extra: Set<Int> = []
    ) -> Int {
        PortPicker.choose(
            preferred: preferred,
            taken: occupancy(serviceID: serviceID, extra: taken.union(extra)).occupiedPorts
        )
    }

    /// Кто держит порты на телефоне — по актуальному состоянию.
    ///
    /// Источники: снимок контейнеров (удалённого там уже нет), определения
    /// сервисов из `PortBook`, службы самого приложения и снятые с телефона
    /// пробросы, которые ещё держат номер. Считается в памяти — на нажатие в
    /// поле порта запроса к демону нет.
    func occupancy(serviceID: String? = nil, extra: Set<Int> = []) -> PortOccupancy {
        PortOccupancy(
            containers: containers,
            claims: allServices.compactMap { service in
                servicePorts[service.id].map {
                    PortOccupancy.Claim(serviceID: service.id, title: service.title, port: $0)
                }
            },
            listeners: PortOccupancy.appListeners + forwardedPorts.sorted().map {
                PortOccupancy.Listener(port: $0, name: AppModel.forwardServiceName)
            },
            ignoring: serviceID,
            extra: extra
        )
    }

    /// Кто держит порт: `nil` — свободен. Нужно сообщению о занятости.
    func portHolder(_ port: Int, serviceID: String? = nil, avoiding taken: Set<Int> = []) -> PortHolder? {
        occupancy(serviceID: serviceID, extra: taken).holder(of: port)
    }

    /// Как в сообщении называется проброс порта в гостя: это служба приложения,
    /// а не контейнер — контейнера за ней уже может не быть.
    /// Подпись слушателя порта в журнале занятости — считается в момент показа:
    /// язык интерфейса может смениться без перезапуска.
    static var forwardServiceName: String { L("forward.service.name") }

    /// Снимает проброс порта с телефона.
    ///
    /// Удалённый контейнер не имеет права держать номер на телефоне: QEMU
    /// слушает его сам, и новый сервис на 5230 получал бы «порт занят», хотя в
    /// Docker такого контейнера нет. Проброс снимается до следующего расчёта,
    /// поэтому повторное использование порта работает сразу.
    private func releaseForward(serviceID: String?) async {
        guard let serviceID, let port = servicePorts[serviceID], forwardedPorts.contains(port) else { return }
        forwardedPorts.remove(port)
        try? await host.unpublish(localPort: port)
        note(L("journal.port.forward.removed", port))
    }

    /// Освобождает номер сервиса в памяти и в `ports.json`.
    private func forgetPort(_ serviceID: String) {
        guard servicePorts[serviceID] != nil else { return }
        portBook.forget(serviceID: serviceID)
        savePorts()
    }

    /// Отпечаток настроек: если он изменился, контейнер придётся пересоздать.
    private func fingerprint(_ service: CatalogService) -> String {
        // Правило одно и то же у запуска и у пересоздания — оно в ядре, чтобы
        // «Пересоздать» не могло создать контейнер с другим конфигом.
        // Параметры входят в отпечаток: иначе «сохранил DNS, а контейнер
        // остался прежним» — молчаливая потеря настройки.
        ContainerConfig(service: service).fingerprint
    }

    private func saveBindings() {
        guard let url = GuestImage.guestDirectory()?.appendingPathComponent("bindings.json"),
              let data = try? JSONEncoder().encode(bindings) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// Привязки, чьих контейнеров нет в снимке Docker (например, после сброса
    /// `docker-data.img`), не переписывают файл, но перестают действовать:
    /// сервис без контейнера — «остановлен», запуск создаёт контейнер заново.
    private func noteStaleBindingsIfNeeded() {
        let stale = ContainerBindings.staleServiceIDs(
            bindings.mapValues { $0.containerID },
            containers: containers
        )
        if stale.isEmpty {
            staleBindingsNoted.removeAll()
            return
        }
        let fresh = Set(stale).subtracting(staleBindingsNoted)
        guard !fresh.isEmpty else { return }
        staleBindingsNoted.formUnion(fresh)
        note(L("journal.containers.reset.stale.bindings", fresh.sorted().joined(separator: ", ")))
    }

    private var staleBindingsNoted: Set<String> = []

    private func loadBindings() {
        guard let url = GuestImage.guestDirectory()?.appendingPathComponent("bindings.json"),
              let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode([String: ContainerBinding].self, from: data) else { return }
        bindings = stored
    }

    /// Усыновлённые папки: их завёл Docker сам (`VOLUME` образа), а приложение
    /// запомнило читаемое имя и привязку к сервису (`t_68dbd0bf`). Docker том
    /// переименовать не умеет, поэтому настоящее имя живёт здесь.
    private(set) var adoptedVolumeRecords: [String: [AdoptedVolume]] = [:]

    private func saveAdoptedVolumes() {
        guard let url = GuestImage.guestDirectory()?.appendingPathComponent("adopted-volumes.json"),
              let data = try? JSONEncoder().encode(adoptedVolumeRecords) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private func loadAdoptedVolumes() {
        guard let url = GuestImage.guestDirectory()?.appendingPathComponent("adopted-volumes.json"),
              let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode([String: [AdoptedVolume]].self, from: data)
        else { return }
        adoptedVolumeRecords = stored
    }

    /// Папки, которые контейнер получил сам: показываются в настройках
    /// контейнера с пометкой «создан автоматически» и монтируются повторно.
    func adoptedVolumes(for serviceID: String) -> [AdoptedVolume] {
        adoptedVolumeRecords[serviceID] ?? []
    }

    /// Размер папки для подписи в настройках.
    func volumeSizeText(_ dockerName: String) -> String {
        let volume = volumes.first { $0.name == dockerName }
        return coreText(VolumeSizeText.format(volume?.sizeBytes ?? volumeSizes[dockerName]))
    }

    /// Переименовывает усыновлённую папку. Меняется только то, что видит
    /// человек: настоящее имя тома в Docker остаётся прежним.
    func renameAdoptedVolume(serviceID: String, destination: String, to raw: String) {
        let name = VolumeNaming.sanitizedName(raw)
        guard !name.isEmpty else { return }
        var records = adoptedVolumeRecords[serviceID] ?? []
        guard let index = records.firstIndex(where: { $0.destination == destination }) else { return }
        records[index].displayName = name
        adoptedVolumeRecords[serviceID] = records
        saveAdoptedVolumes()
        note(L("journal.volume.renamed", destination, name))
    }

    /// Запоминает папку как усыновлённую: с этого момента она есть в
    /// настройках контейнера и монтируется повторно, а не создаётся заново.
    private func adoptRecord(serviceID: String, dockerName: String, destination: String, containerName: String) {
        var records = adoptedVolumeRecords[serviceID] ?? []
        guard !records.contains(where: { $0.dockerName == dockerName || $0.destination == destination }) else { return }
        records.append(
            AdoptedVolume(
                displayName: VolumeNaming.displayName(container: containerName, destination: destination),
                dockerName: dockerName,
                destination: destination
            )
        )
        adoptedVolumeRecords[serviceID] = records
        saveAdoptedVolumes()
    }

    /// Усыновляет папки, которые Docker завёл контейнеру сам, — иначе имя
    /// осталось бы хешем, а каждое пересоздание плодило бы новый том.
    private func adoptAutomaticVolumes() {
        let owners = ownership
        var changed = false
        for container in containers {
            guard let serviceID = owners.serviceByContainer[container.id],
                  let service = allServices.first(where: { $0.id == serviceID })
            else { continue }
            let found = VolumePlan.adoptions(
                serviceID: serviceID,
                containerName: container.displayName,
                specVolumes: service.volumes,
                mounts: container.mounts,
                volumes: volumes,
                existing: adoptedVolumeRecords[serviceID] ?? []
            )
            guard !found.isEmpty else { continue }
            adoptedVolumeRecords[serviceID, default: []].append(contentsOf: found)
            changed = true
            for volume in found {
                note(L("journal.volume.found", volume.displayName, container.displayName))
            }
        }
        if changed { saveAdoptedVolumes() }
    }

    /// Образы, которые удаляются прямо сейчас: демон отвечает секундами, и
    /// без этого списка обновление возвращало карточку («моргнула и вернулась»).
    private var deletingImageIDs: Set<String> = []

    /// Адрес сервиса для другого устройства: `http://<ip телефона>:<порт>`.
    ///
    /// Считается тем же правилом, что «поделиться» и QR (`ServiceEndpoints`),
    /// поэтому loopback здесь не появляется: `127.0.0.1` — адрес только для
    /// «открыть в браузере» на этом iPhone (``browserTarget(for:)``).
    func url(for service: CatalogService) -> URL? {
        // В сети среды портов на телефоне нет: адрес некуда пробрасывать, и
        // обещать его в карточке нельзя.
        guard ContainerNetworkPlan(network: service.options?.network).mode.publishesPorts
        else { return nil }
        guard let port = servicePorts[service.id] else { return nil }
        return LocalNetwork.endpoints(port: port).shareURL.flatMap(URL.init(string:))
    }

    /// Адреса сервиса одним правилом: для «поделиться» и QR.
    func endpoints(for card: ServiceCard) -> ServiceEndpoints? {
        card.shareEndpoints
    }

    /// Что открыть по «глобусу» на карточке: всегда `127.0.0.1:<порт>`.
    ///
    /// Системный браузер внутри приложения — это тот же iPhone: loopback не
    /// зависит от Wi-Fi, не требует разрешения на локальную сеть и работает в
    /// мобильной сети. Сетевой адрес нужен другому устройству, а не этому.
    func browserTarget(for card: ServiceCard) -> BrowserTarget? {
        guard let url = card.localURL, ServiceAddress.canOpenInSystemBrowser(url) else { return nil }
        return BrowserTarget(id: card.id, title: card.title, url: url)
    }

    /// То же для экрана сервиса, где карточки под рукой нет.
    func browserTarget(for service: CatalogService) -> BrowserTarget? {
        guard ContainerNetworkPlan(network: service.options?.network).mode.publishesPorts,
              let port = servicePorts[service.id] else { return nil }
        guard let url = URL(string: ServiceAddress.loopback(port: port)),
              ServiceAddress.canOpenInSystemBrowser(url) else { return nil }
        return BrowserTarget(id: service.id, title: service.resolvedDisplayName, url: url)
    }

    // MARK: - Имя в локальной сети

    /// Имя телефона, которое публикуется в сети: «iPhone vburmistrov».
    let deviceDisplayName = DeviceName.displayName()

    /// Сервис `_stead._tcp` в сети: виден любому Bonjour-браузеру без
    /// настройки сервера.
    let bonjour = BonjourPublisher()

    /// Что приложение говорит о себе сети: имя, версия и порты.
    var bonjourRecord: BonjourRecord {
        BonjourRecord(
            deviceName: deviceDisplayName,
            version: appVersion,
            ports: bonjourPorts
        )
    }

    /// Опубликованные порты — по имени сервиса, как их читает человек в
    /// `avahi-browse`: `ports=memos:1024,code-server:1025`.
    private var bonjourPorts: [BonjourRecord.PublishedPort] {
        allServices.compactMap { service in
            guard let port = servicePorts[service.id] else { return nil }
            return BonjourRecord.PublishedPort(name: service.id, port: port)
        }
    }

    /// Версия приложения для TXT-записи.
    private var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    }

    /// Опубликовать сервис в сети. Повторный вызов с тем же составом портов
    /// ничего не делает (``BonjourPublisher``), поэтому зовём смело после
    /// каждого изменения списка портов.
    func refreshBonjour() {
        bonjour.publish(bonjourRecord)
    }

    /// Уведомления о приостановке: по умолчанию выключены — молчание лучше
    /// сообщения, которое пользователь не просил.
    ///
    /// Значение живёт в двух местах: в `UserDefaults` (переживает запуск) и
    /// здесь (по нему перерисовывается экран). Экран читает именно это поле, а
    /// не `UserDefaults`: раньше тумблер держал свою копию в `@State`, а модель
    /// после разрешения не записывала `true` — и переключатель отскакивал
    /// назад, не меняясь на экране вовсе.
    var notifyOnPause: Bool = PauseNotifier.isEnabled

    /// Пояснение под строкой: почему тумблер не включается. `nil` — объяснять
    /// нечего (разрешено или ещё не спрашивали).
    private(set) var notifyExplanation: LocalizedMessage?

    func setNotifyOnPause(_ enabled: Bool) async {
        notifyLog.notice("switch → \(enabled, privacy: .public)")
        // Сначала показываем нажатие, потом спрашиваем систему: диалог
        // разрешения держит ответ секундами, и тумблер не должен всё это время
        // стоять в старом положении.
        notifyOnPause = enabled
        PauseNotifier.isEnabled = enabled
        if !enabled { PauseNotifier.clear() }

        // Диалог нужен только при включении; при выключении достаточно узнать,
        // что система уже решила.
        let permission = enabled
            ? await PauseNotifier.requestPermission()
            : await PauseNotifier.permission()
        let outcome = NotifySwitch.apply(enabled: enabled, permission: permission)
        notifyLog.notice("permission \(permission.rawValue, privacy: .public) → on \(outcome.isEnabled, privacy: .public)")
        notifyOnPause = outcome.isEnabled
        notifyExplanation = outcome.explanation
        PauseNotifier.isEnabled = outcome.isEnabled
        if !outcome.isEnabled { PauseNotifier.clear() }
    }

    /// Перечитать разрешение: пользователь мог включить уведомления в
    /// «Настройках» iOS, пока приложение было свёрнуто.
    func refreshNotifyExplanation() async {
        let permission = await PauseNotifier.permission()
        let outcome = NotifySwitch
            .apply(enabled: notifyOnPause, permission: permission)
        // Разрешение могли и отобрать. Тумблер, который обещает уведомления, а
        // сам включён при системном запрете, — это ложь на экране: возвращаем
        // его в «выкл» и говорим, где чинить.
        if outcome.isEnabled != notifyOnPause {
            notifyOnPause = outcome.isEnabled
            PauseNotifier.isEnabled = outcome.isEnabled
            if !outcome.isEnabled { PauseNotifier.clear() }
        }
        notifyExplanation = outcome.explanation
    }

    /// Что уже сделали с гостем при уходе с экрана — в терминах правила
    /// ``ScenePark``: оно решает, что делать на каждой фазе сцены.
    private var scenePark: ScenePark.Park {
        switch parkedInBackground {
        case .none: return .none
        case .paused: return .paused
        case .unloaded: return .unloaded
        }
    }

    /// Приложение теряет экран: это первый признак ухода в фон.
    ///
    /// Снимок сцены для списка задач iOS делает **до** `.background`, и
    /// 13.12 в 00:40 именно он встал на 10 с (сторож: `0x8BADF00D`,
    /// `WatchdogEvent: scene-update`) — гость всё это время жёг CPU, телефон
    /// дошёл до `Thermal State: serious`. Поэтому гостя останавливаем здесь,
    /// но без выгрузки: заглянуть в Пункт управления не значит потерять
    /// запущенные контейнеры.
    func didBecomeInactive() {
        // Импорт не переживает паузу/снимок: обрываем и пометим «прерван
        // снимком», вернёмся — повторим (`t_b821febb`).
        interruptImportsForSnapshot()
        // Загрузка на паузу не ставится (``EngineState/canPark``): возврат из
        // паузы посреди подъёма перезапускал гостя (запуск #118). Это решение,
        // а не пропуск — в журнале ему место.
        if engineState.isBooting || engineState == .preparing {
            note(L("journal.pause.skipped.booting"))
        }
        let action = ScenePark.action(
            phase: .inactive,
            guest: engineState,
            parked: scenePark,
            critical: criticalSections.blocksPause
        )
        switch action {
        case .pause:
            isOnScreen = false
            note(L("journal.inactive.stop.guest"))
            Task { await parkGuest(unloadIfPauseFails: false) }
        case .deferPause:
            // Пауза только после критической секции: `docker load` или
            // `qemu_init` нельзя рвать на середине. Как только секция
            // закончится, `applyDeferredParkIfNeeded` поставит паузу.
            isOnScreen = false
            deferredPark = .inactive
            note(L("journal.pause.deferred", criticalSections.names.isEmpty
                ? engineState.rawValue : criticalSections.names))
        case .none, .resume, .restart:
            break
        }
    }

    /// Приложение ушло в фон: гостя ставим на паузу.
    ///
    /// iOS вправе усыпить приложение, но пока процесс жив, эмулятор жжёт CPU —
    /// в прогоне 13.12 процесс сжёг 40,7 с (67 %) в фоне, телефон дошёл до
    /// `Thermal State: serious`, а сторожа сцен убили приложение за
    /// неотрисованный за 10 с кадр (`0x8BADF00D`). Поэтому пауза — часть
    /// ухода в фон, а не надежда на систему.
    func didEnterBackground() {
        guard !isSuspended else { return }
        // Если `.inactive` пропустили, импорт всё равно не должен пережить
        // паузу гостя: обрываем и повторим при возврате.
        interruptImportsForSnapshot()
        isSuspended = true
        isOnScreen = false
        // Таймер простоя в фоне не идёт: гость на паузе, отсчёт начнётся заново
        // после возврата.
        cancelIdleStop()
        // Импорт и скачивание не должны «продолжаться» сквозь паузу: незавершённые
        // передачи прерываются с понятным статусом.
        suspendTransfersForBackground()
        saveCachedContainers()
        saveCachedImages()
        let working = cards.filter { $0.isRunning }.count
        note(L("journal.background.paused.services", working))
        // Уведомление ставим **до** паузы, а не после: в фоне у приложения
        // считанные секунды, и запрос, поставленный по итогу паузы, система
        // может уже не принять. Тексты и правило повторов — в ``PauseNotice``.
        PauseNotifier.schedulePaused(serviceCount: working)
        // Фоновое время просим сразу и одно на весь уход в фон: под ним идут и
        // пауза гостя, и запись состояния. Иначе система усыпляет процесс
        // между ними — и в каталоге остаётся недописанный `vmstate.bin.part`.
        let backgroundTime = beginSnapshotBackgroundTask()
        backgroundTimeGranted = backgroundTime
        Task { [weak self] in
            await self?.prepareBackgroundPark(backgroundTime: backgroundTime, working: working)
        }
    }

    /// Уход в фон по шагам: импорт уже прерван (`interruptImportsForSnapshot`
    /// в `didEnterBackground`), ждём закрытия его критической секции, затем
    /// ставим паузу сразу или откладываем её до конца подъёма движка, а после
    /// паузы снимаем состояние.
    private func prepareBackgroundPark(backgroundTime: Bool, working: Int) async {
        if criticalSections.contains(.imageImport) {
            await waitForImportCriticalToEnd()
        }
        let action = ScenePark.action(
            phase: .background,
            guest: engineState,
            parked: scenePark,
            critical: criticalSections.blocksPause
        )
        switch action {
        case .pause(let unloadIfPauseFails):
            let outcome = await parkGuest(unloadIfPauseFails: unloadIfPauseFails)
            reportPauseOutcome(outcome, running: working)
        case .deferPause:
            // Подъём движка (или другая критическая секция) ещё идёт: пауза
            // встанет сразу после его готовности. Обещание о паузе оставляем:
            // гость действительно будет остановлен.
            deferredPark = .background
            note(L("journal.pause.deferred", criticalSections.names.isEmpty
                ? engineState.rawValue : criticalSections.names))
            return
        case .none:
            // Пауза уже стоит (`.inactive`) — обещание верно; гостя нет или
            // Docker гасится по простою — обещание снимаем.
            if scenePark != .paused {
                PauseNotifier.cancelPaused()
            }
        case .resume, .restart:
            break
        }
        await finishBackgroundAfterPark(backgroundTime: backgroundTime)
    }

    /// Снимок после того, как гость поставлен на паузу (или его уже нет).
    private func finishBackgroundAfterPark(backgroundTime: Bool) async {
        // Docker уже выключается по простою: пауза и снимок — его работа.
        // Вторая съёмка в тот же файл испортила бы `.part` (`busy`), а
        // после выхода движка снимать нечего.
        guard !isStoppingEngine else {
            note(L("journal.background.idle.stop"))
            endSnapshotBackgroundTask()
            return
        }
        // Временный снимок — здесь же: убийство из переключателя приложений
        // идёт через фон, и следующий процесс продолжит с этого места, а не
        // будет грузить систему с нуля. Каждый уход в фон создаёт новый
        // `temp-N` и не затирает ни прошлый временный, ни золотой.
        await captureTemporarySnapshot(reason: .background, backgroundTimeGranted: backgroundTime)
        endSnapshotBackgroundTask()
    }

    /// Ждёт закрытия критической секции импорта после отмены задачи.
    ///
    /// `interruptImportsForSnapshot` уже отменил `docker load` и пометил образ
    /// «импорт прерван сворачиванием». Ждём завершения задачи не дольше
    /// ``ImageImportPolicy/backgroundGrace``; если отмена не успела, секция
    /// закрывается принудительно, чтобы пауза гостя не осталась отложенной и
    /// он не работал в фоне без CPU.
    private func waitForImportCriticalToEnd() async {
        let deadline = Date().addingTimeInterval(ImageImportPolicy.backgroundGrace)
        while criticalSections.contains(.imageImport) && Date() < deadline {
            try? await Task.sleep(for: .milliseconds(100))
        }
        if criticalSections.contains(.imageImport) {
            criticalSections.forceEnd(.imageImport)
        }
    }

    /// Применяет отложенную паузу, когда критическая секция закончилась.
    private func applyDeferredParkIfNeeded() {
        guard let deferred = deferredPark, !criticalSections.blocksPause else { return }
        deferredPark = nil
        switch deferred {
        case .inactive:
            guard !isSuspended, !isOnScreen else { return }
            let action = ScenePark.action(
                phase: .inactive,
                guest: engineState,
                parked: scenePark,
                critical: false
            )
            guard case .pause = action else { return }
            note(L("journal.inactive.stop.guest"))
            Task { [weak self] in
                await self?.parkGuest(unloadIfPauseFails: false)
            }
        case .background:
            guard isSuspended || !isOnScreen else { return }
            let working = cards.filter { $0.isRunning }.count
            let granted = backgroundTimeGranted
            Task { [weak self] in
                await self?.prepareBackgroundPark(backgroundTime: granted, working: working)
            }
        }
    }

    /// Закрывает критическую секцию и применяет отложенную паузу, если пора.
    private func endCriticalSection(_ section: CriticalSection) {
        criticalSections.end(section)
        applyDeferredParkIfNeeded()
    }

    /// Активная операция идёт: импорт, скачивание, создание или запуск
    /// контейнера, остановка. Пока хоть одна идёт, таймер простоя (60 с) не
    /// выключает движок — в запуске #9 он выстрелил прямо во время `docker load`.
    private var hasActiveOperations: Bool {
        importJobs.values.contains { $0.isActive }
            || !importQueue.isEmpty
            || !downloads.active.isEmpty
            || startOperations.hasRunningOperation
            || !busyServiceIDs.isEmpty
            || !stopSessions.isEmpty
            || !recoveringServiceIDs.isEmpty
            || batchRunning > 0
            || !batchQueue.isEmpty
    }

    /// Уход в фон посреди скачивания: загрузка прерывается, а не «идёт» сквозь
    /// паузу. После возврата человек видит понятный статус и «Продолжить».
    /// Импорт в фон обрывает и повторяет при возврате `interruptImportsForSnapshot`
    /// (`t_b821febb`), здесь только загрузки.
    private func suspendTransfersForBackground() {
        for record in downloads.active {
            downloadTasks[record.reference]?.cancel()
            downloadTasks[record.reference] = nil
            downloads.interrupt(
                record.reference,
                message: .text("error.download.interrupted.background"),
                at: Date()
            )
            note(L("journal.download.interrupted.background", record.reference))
            if let serviceID = record.serviceID {
                servicePhases[serviceID] = nil
                startOperations.clear(serviceID: serviceID)
            }
        }
        saveDownloads()
    }

    /// Останавливает VCPU гостя, пока приложение не на экране.
    ///
    /// - Parameter unloadIfPauseFails: выгружать ли гостя, когда пауза не
    ///   удалась. В фоне — да (жечь CPU хуже, чем потерять контейнеры), в
    ///   `.inactive` — нет: пауза там обратима, а выгрузка нет.
    /// - Returns: чем кончилась пауза — по этому решается, что писать на экран
    ///   блокировки (успех объявлен заранее, провал объявляется здесь).
    @discardableResult
    private func parkGuest(unloadIfPauseFails: Bool) async -> PauseResult {
        // Ожидание демона в фоне не двигается, и строка «среда загружается ·
        // N с» замирает на числе, на котором приложение ушло в фон.
        stopDockerWait()
        // Останавливать нечего (Docker уже не поднят) — и паузой это не назвать,
        // но и провалом тоже: обещание снимется выше.
        guard engineState.canPark else { return .paused }
        // Один отбитый `connect()` к QMP — ещё не гибель гостя: на переходе к
        // локскрину первое подключение к монитору отбивается, хотя гость жив
        // (замер 13.12, 12:02:57.088), а выгрузка в ответ стоила всего
        // состояния — возврат был холодной загрузкой 110–127 с. Поэтому в фоне
        // паузу повторяем (``BootResume/ParkRetry``) и выгружаем только после
        // исчерпания попыток. На `.inactive` попытка одна, как и было: пауза
        // обязана встать до снимка сцены, а выгрузки там нет.
        let retry = BootResume.ParkRetry()
        let outcome = await retry.run(
            unloadIfPauseFails: unloadIfPauseFails,
            isScreenBack: { self.isOnScreen },
            pause: { try await self.host.pause() }
        )
        switch outcome.verdict {
        case .paused:
            // Пока пауза шла в QMP, пользователь мог вернуться на экран:
            // гость, стоящий при живом экране, — это «среда на паузе» без
            // причины. Снимаем её сами.
            guard !isOnScreen else {
                try? await host.resume()
                note(L("journal.pause.cancelled"))
                // Гость остался жив и всё ещё грузится, а опрос демона уже
                // отменён: возврат на экран его не перезапускает, потому что
                // паузы не было (`parkedInBackground == .none`).
                restartDockerWaitIfBooting()
                return .paused
            }
            parkedInBackground = .paused
            // «Готова» в фоне — неправда: VCPU стоят, и демон не отвечает.
            // Счётчик подъёма остаётся на паузе (его заморозил `freezeBootTicker`
            // до паузы гостя) и продолжается после возврата.
            engineState = .paused
            note(L("journal.guest.paused"))
        case .keptRunning:
            // Экран потерян, но приложение вот-вот вернётся (или это
            // `.inactive`): врать про «паузу» нельзя, а убивать контейнеры
            // ради этого — тем более. Чем кончилась каждая попытка — в журнал.
            logFailedPauses(outcome, limit: retry.attempts)
            note(L("journal.pause.failed", outcome.lastError ?? L("engine.unknown.error")))
            // Гость, который не встал на паузу, мог уйти в `soft lockup`: это
            // следствие, и оно обязано быть в журнале рядом с причиной.
            noteGuestStalls()
            return .keptRunning(reason: outcome.lastError)
        case .unload:
            logFailedPauses(outcome, limit: retry.attempts)
            noteGuestStalls()
            try? await host.stop()
            clearBootAttempt()
            parkedInBackground = .unloaded
            engineState = .stopped
            readiness.forget()
            daemonHealth.forget()
            dockerVersion = nil
            // Гостя нет — числа ожидания тоже: подъём начнётся заново.
            bootTicker = nil
            enginePhase = nil
            note(L("journal.background.pause.failed", outcome.attempts, outcome.lastError ?? L("engine.unknown.error")))
            return .unloaded(reason: outcome.lastError)
        }
        return .paused
    }

    /// Чем кончилась пауза при уходе в фон — в терминах, которых хватает
    /// уведомлению на экране блокировки.
    enum PauseResult: Equatable {
        case paused
        /// Гость так и работает: пауза не встала, но контейнеры целы.
        case keptRunning(reason: String?)
        /// Пауза не встала и гостя пришлось выгрузить: контейнеры потеряны.
        case unloaded(reason: String?)
    }

    /// Сказать уведомлением, что пауза не встала.
    ///
    /// Успех объявлен заранее (``PauseNotifier/schedulePaused(serviceCount:)``),
    /// а провал — нет, и молчать о нём нельзя: без паузы контейнеры либо жгут
    /// батарею в фоне, либо уже потеряны. Экран вернулся, пока шла пауза, или
    /// пауза была отменена — сообщать не о чем, обещание снимаем.
    private func reportPauseOutcome(_ result: PauseResult, running: Int) {
        guard isSuspended, !isOnScreen, running > 0 else {
            PauseNotifier.cancelPaused()
            return
        }
        switch result {
        case .paused:
            return
        case .keptRunning(let reason), .unloaded(let reason):
            PauseNotifier.notifyPauseFailed(reason: reason)
        }
    }

    /// Строки журнала о провалившихся попытках паузы: сколько было и чем
    /// кончилась каждая. Один отказ на `.inactive` — это одна строка ниже, без
    /// списка: повтор там не делается.
    private func logFailedPauses(_ outcome: BootResume.ParkRetry.Outcome, limit: Int) {
        guard outcome.failures.count > 1 else { return }
        for (index, failure) in outcome.failures.enumerated() {
            let next = index + 1 < outcome.failures.count ? L("journal.retrying.suffix") : ""
            note(L("journal.pause.attempt", failure, index + 1, limit, next))
        }
    }

    /// Вернулись на экран: сначала снимаем паузу, потом спрашиваем демон.
    /// Что показывать, решает ответ демона, а не догадка.
    func didReturnToForeground() async {
        PauseNotifier.clear()
        isSuspended = false
        isOnScreen = true
        deferredPark = nil
        // Пока приложение спало, байты не могли прийти, и это не тишина сети:
        // живым задачам даём отсчёт заново, чтобы сторож не объявил «прервано»
        // за секунды сна.
        resumeDownloadClock()

        switch ScenePark.action(phase: .active, guest: engineState, parked: scenePark) {
        case .resume:
            parkedInBackground = .none
            // Один вход в восстановление: пока шлюз закрыт, второй «возврат из
            // паузы» не начинается.
            guard beginRecoveryIfNeeded(.resumeFromPause) else { return }
            // Один отказ QMP сразу после возврата — ещё не гибель гостя: первое
            // подключение к монитору отбивается, со второй попытки `cont` идёт.
            // Прежний путь после первого же отказа звал `restart()`, упирался в
            // остановку застрявшего движка и оставлял «среда загружается»
            // навсегда (замер 13.12: 59-я секунда загрузки, блокировка экрана).
            let retry = BootResume.Retry()
            var lastError: String?
            for attempt in 0..<retry.attempts {
                do {
                    try await host.resume()
                    // Гость ожил. Готовность спрашиваем у демона, а не
                    // объявляем загрузку намерением: дефект 14.12 (#110) —
                    // `engineState = .booting` сразу после `cont` роняло
                    // готовность, хотя демон отвечал минуту назад, и уход в фон
                    // следом писал в журнал «Docker не готов (booting)».
                    //
                    // Это возврат к живому гостю, а не подъём: демон отвечает
                    // за десятые доли секунды (замер 13.12 — 301 мс), и баннер
                    // загрузки на это время — мигание. Поэтому прогресс молчит
                    // ``BootBanner/quietMilliseconds``.
                    holdBootProgressAfterReturn()
                    if let version = await probeDocker() {
                        markResourcesWorking(runningConfig)
                        engineState = .ready
                        dockerVersion = version
                        rememberDockerVersion(version)
                        dockerLastOKAt = Date()
                        note(L("journal.return.resumed.ready"))
                        // Шлюз закрывается только после того, как собрано всё:
                        // демон, контейнеры, образы, импорт и операции.
                        await collectReadinessState()
                        // Прерванные снимком импорты повторяются сами.
                        resumeInterruptedImports()
                        if importsDeferredWhileBackground {
                            // Очередь импорта не запускалась, пока приложение
                            // было в фоне: запускаем теперь.
                            importsDeferredWhileBackground = false
                            await importQueuedImagesAtEngineStart()
                        }
                        // Окно простоя не переживает фон: пока приложение спало,
                        // гость стоял на паузе, и отсчёт («остановлю через N с»)
                        // гас вместе с ним. Работающих контейнеров нет — отсчёт
                        // начинается заново, иначе Docker жил бы до следующего
                        // действия человека (`EngineDemand`).
                        await scheduleIdleStop()
                        return
                    }
                    // Демон не ответил на пробу — вот теперь «грузимся» честно:
                    // проба только что записала отказ в ``DaemonReadiness``.
                    engineState = .booting
                    dockerVersion = nil
                    note(readiness.everAnswered
                        ? L("journal.return.resumed.no.answer")
                        : L("journal.return.resumed.not.answered"))
                    waitForDocker()
                    return
                } catch {
                    lastError = "\(error)"
                    note(L("journal.return.resume.failed", error, attempt + 1, retry.attempts))
                    guard retry.shouldRetry(afterFailedAttempt: attempt) else { break }
                    try? await Task.sleep(nanoseconds: UInt64(retry.delay * 1_000_000_000))
                }
            }
            // Пауза не снимается: QMP не принимает подключение, снять её нечем.
            // Один автоматический холодный перезапуск делает симптом
            // невидимым; если и он не поднял среду — честный отказ с кнопкой,
            // а не вечное «среда загружается» (замер 13.12: 20 минут без
            // единого запроса к демону).
            note(L("journal.return.resume.failed.limit", retry.attempts))
            if await restartAutomaticallyIfAllowed() { return }
            readinessGate.finish()
            engineState = .failed
            loadError = L("error.docker.resume.failed", lastError ?? L("engine.unknown.error"))
            bootTicker = nil
            dockerVersion = nil
            note(L("journal.return.resume.docker.down"))
            return
        case .restart:
            parkedInBackground = .none
            // Гостя выгрузили в фоне: возврат — это холодный старт. Иначе
            // среда осталась бы остановленной без объяснения почему. Это
            // автоматический перезапуск: ``RestartGuard`` не даст ему
            // превратиться в цикл из пяти OpenRC за 45 секунд.
            note(L("journal.return.docker.unloaded"))
            beginRecoveryIfNeeded(.coldBoot)
            await restart(resetAutomaticBudget: false)
            return
        case .none, .pause, .deferPause:
            break
        }

        guard engineState == .ready else {
            // Среда ещё не готова — об этом говорит баннер над списком, но
            // огонь по демону должен идти: в сценарии «пауза отменилась
            // сама» его никто не возобновил, и ожидание не закончится никогда.
            restartDockerWaitIfBooting()
            return
        }
        // Возврат к живому Docker: тоже один вход в сбор состояния.
        if beginRecoveryIfNeeded(.resumeFromPause) {
            await collectReadinessState()
        } else if readinessGate.isBlocked {
            return
        } else {
            await refreshEngineState()
        }
        resumeInterruptedImports()
        if importsDeferredWhileBackground {
            importsDeferredWhileBackground = false
            await importQueuedImagesAtEngineStart()
        }
        // Вернулись к готовому Docker: если работающих контейнеров нет, отсчёт
        // до выключения начинается заново — в фоне он не мог дойти до конца.
        await scheduleIdleStop()
    }

    private func storePort(_ port: Int, for serviceID: String) {
        portBook.set(port, for: serviceID)
        savePorts()
    }

    /// Пишет `ports.json` из памяти. Один путь записи: забыть файл после
    /// удаления сервиса больше нельзя.
    private func savePorts() {
        guard let url = GuestImage.guestDirectory()?.appendingPathComponent("ports.json"),
              let data = try? portBook.jsonData() else { return }
        try? data.write(to: url, options: .atomic)
    }

    private func loadPorts() {
        guard let url = GuestImage.guestDirectory()?.appendingPathComponent("ports.json"),
              let data = try? Data(contentsOf: url),
              let stored = try? PortBook(jsonData: data) else { return }
        // Порты ниже 1024 телефон не публикует: запись могла остаться от прежней
        // версии — `PortBook` выбрасывает её сам.
        portBook = stored
    }

    /// Выбрасывает из кэша портов записи сервисов, которых больше нет.
    ///
    /// Нужно для установок, где запись уже залипла: первый расчёт после
    /// обновления освобождает номер сам, без «сбросить состояние». Пока каталог
    /// не загружен, судить нельзя — иначе порты встроенных сервисов пропали бы.
    @discardableResult
    private func prunePorts() -> Bool {
        guard !catalog.services.isEmpty else { return false }
        let changed = portBook.prune(knownServices: Set(allServices.map(\.id)))
        if changed { savePorts() }
        return changed
    }

    /// Задания скачивания образов: по ним работает кнопка «отменить» и сторож
    /// тишины в байтах.
    private var downloadTasks: [String: Task<Void, Never>] = [:]
    /// Сторож тишины: пока есть идущие загрузки, смотрит на время последних байт.
    private var downloadWatchdog: Task<Void, Never>?
    /// Когда начался текущий этап загрузки: по нему в журнал пишется, сколько
    /// заняли скачивание, проверка целостности и сохранение.
    private var downloadStageSince: [String: Date] = [:]
    /// Сколько слоёв качалось одновременно: видно по журналу, что параллельность
    /// действительно работает.
    private var downloadPeakLayers: [String: Int] = [:]

    private static var downloadsFileURL: URL? {
        GuestImage.guestDirectory()?.appendingPathComponent("downloads.json")
    }

    /// Записи загрузок на диск: после перезапуска интерфейса человек видит
    /// «прервано, продолжить», а не пустоту (требование `t_f9169416`).
    private func saveDownloads() {
        guard let url = Self.downloadsFileURL, let data = try? downloads.encoded() else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// Читает записи прошлого запуска. Задач загрузки после перезапуска нет:
    /// всё, что шло, становится «прервано» с сохранённым прогрессом. Образ,
    /// который успел скачаться, запись не держит — он и так в списке.
    private func loadDownloads() {
        guard let url = Self.downloadsFileURL,
              let data = try? Data(contentsOf: url),
              var restored = try? DownloadBoard(decoding: data) else { return }
        restored.restoreAfterRelaunch()
        for record in restored.records where knownImages.contains(ImageName.key(record.reference)) {
            restored.finish(record.reference)
        }
        downloads = restored
        guard !downloads.isEmpty else {
            try? FileManager.default.removeItem(at: url)
            return
        }
        note(L("journal.previous.downloads", downloads.records.count))
    }

    /// Вернулись на экран: живым загрузкам отсчёт тишины начинается заново.
    private func resumeDownloadClock() {
        guard !downloads.active.isEmpty else { return }
        let now = Date()
        for record in downloads.active where downloadTasks[record.reference] != nil {
            downloads.touch(record.reference, at: now)
        }
        saveDownloads()
    }

    /// Раз в секунду: десять секунд тишины — «нет данных, ждём», минута — честное
    /// «прервано» с сохранённым прогрессом. Задачу обрываем здесь же: она
    /// продолжает висеть в сети, а никому уже не нужна.
    private func startDownloadWatchdog() {
        guard downloadWatchdog == nil, !downloads.active.isEmpty else { return }
        downloadWatchdog = Task { [weak self] in
            while !Task.isCancelled {
                guard let self, !self.downloads.active.isEmpty else { break }
                for record in self.downloads.tick(now: Date()) {
                    self.downloadTasks[record.reference]?.cancel()
                    self.downloadTasks[record.reference] = nil
                    self.note(L("journal.image.interrupted", record.reference, record.message.map(coreText) ?? L("journal.no.data")))
                }
                self.saveDownloads()
                try? await Task.sleep(for: .seconds(1))
            }
            self?.downloadWatchdog = nil
        }
    }

    /// Скачивает образ по имени в отдельной задаче, чтобы скачивание можно было
    /// отменить. Отдельное действие: запуск контейнера работает с тем, что уже
    /// лежит в госте.
    func downloadImage(image raw: String, registry server: String = "") {
        let image = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let server = server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !image.isEmpty else { return }
        let reference = server.isEmpty ? image : "\(server)/\(image)"
        beginDownload(reference: reference, serviceTitle: "", serviceID: nil)
    }

    /// Начинает загрузку и заводит на неё ровно одну запись.
    ///
    /// Повторное нажатие ту же загрузку не дублирует: `DownloadBoard.start`
    /// отвечает `nil`, вторая запись и вторая строка не появляются.
    ///
    /// Путь скачивания один — наш, из реестра в хранилище iPhone. Скачивание
    /// силами демона (`POST /images/create`) не используется: прогресс там
    /// непрозрачный и зависит от демона, а образ нужен и при выключенной среде
    /// (правило владельца, `t_6d0e7bb4`).
    @discardableResult
    private func beginDownload(
        reference: String,
        serviceTitle: String,
        serviceID: String?
    ) -> Bool {
        // Одно написание на образ — в записи, задаче и подписи; сравнения по
        // канонической ссылке. Так `codercom/code-server` и
        // `codercom/code-server:latest` — одна загрузка (`t_322a4e89`).
        let reference = ImageName.display(of: reference)
        guard downloads.start(
            reference: reference,
            serviceTitle: serviceTitle,
            serviceID: serviceID,
            at: Date()
        ) != nil else { return false }

        saveDownloads()
        startDownloadWatchdog()
        downloadTasks[reference] = Task { [weak self] in
            guard let self else { return }
            await self.runRegistryDownload(reference: reference)
        }
        return true
    }

    /// Загрузка напрямую из реестра в хранилище телефона.
    ///
    /// Демон здесь не участвует: при выключенной среде скачивание силами
    /// движка невозможно (`connectedClient()` бросает `engineMissing`), а образ
    /// нужен.
    private func runRegistryDownload(reference: String) async {
        // Кто ждал этот образ: запись загрузки помнит сервис, а запуск,
        // нажатый позже скачивания «кнопкой», — в `imageWaiters`.
        let waitingService = waitingServiceForImage(reference)
        do {
            let stored = try await pullFromRegistry(reference: reference)
            // Отмену могли нажать в последний миг: образ ещё не числится
            // скачанным, импорт и запуск не начинаются.
            try Task.checkCancellation()
            // Ключ набора — каноническая ссылка (см. `knownImages`).
            knownImages.insert(ImageName.key(reference))
            storedImages.removeAll { ImageName.same($0.reference, stored.reference) }
            storedImages.append(stored)
            reloadStoredImages()
            saveCachedImages()
            note(L("journal.image.downloaded.phone", reference))
            noteDownloadFinish(reference)
            finishDownload(reference)
            imageWaiters.removeValue(forKey: ImageName.key(reference))
            // `скачано` → сразу `импортируется в Docker`. Если движок выключен,
            // импорт встанет в очередь и сработает при его старте — статус
            // «скачано, ждёт Docker» это и говорит.
            if let waitingService {
                startOperations.advance(serviceID: waitingService, to: .importing)
            }
            importStoredImage(reference, thenStart: waitingService)
            await refreshEngineState()
            return
        } catch {
            guard !Self.isCancellation(error) else {
                note(L("journal.image.cancelled", reference))
                cancellationOutcome(reference)
                imageWaiters.removeValue(forKey: ImageName.key(reference))
                // Отмена скачивания из карточки запуска: итог «Запуск отменён».
                if let waitingService { completeCancelledStart(waitingService) }
                return
            }
            note(L("journal.image.download.failed", reference, error))
            // Отказ не прячем: запись с причиной остаётся в модели, и блок
            // загрузки показывает её на любой вкладке с «Повторить», плюс
            // кнопка входа в реестр, если дело в учётных данных.
            let message = Self.downloadFailure(reference: reference, error: error)
            failDownload(
                reference,
                message: message,
                signIn: Self.signInTitle(for: error)
            )
            // Запуск, ждавший этот образ, не должен остаться «идёт» навсегда:
            // карточка получает причину отказа, как при любой ошибке запуска.
            imageWaiters.removeValue(forKey: ImageName.key(reference))
            if let waitingService {
                imageWaits.removeValue(forKey: waitingService)
                let failure = StartFailure(
                    kind: .imageCorrupted,
                    reason: LocalizedMessage("start.failure.reason.other.detail", .text(message)),
                    advice: .text("start.failure.advice.image"),
                    details: message
                )
                startFailures[waitingService] = failure
                if let service = allServices.first(where: { $0.id == waitingService }) {
                    serviceError = "\(service.resolvedDisplayName): \(message)"
                    note(L("journal.service.start.failed", service.resolvedDisplayName, message))
                }
                _ = startOperations.finish(serviceID: waitingService, running: false, failed: true, at: Date())
            }
            await refreshEngineState()
        }
    }

    /// Учётные данные, с которыми ходим в реестры: набор для `RegistryClient`.
    var registryCredentialBook: RegistryCredentialBook {
        RegistryCredentialBook(registryAccounts)
    }

    /// Сохраняет вход в реестр. Возвращает текст ошибки для экрана или `nil`:
    /// токен уходит в Keychain, в память — только для запросов.
    func saveRegistryAccount(server: String, login: String, token: String) -> String? {
        let server = server.trimmingCharacters(in: .whitespacesAndNewlines)
        let login = login.trimmingCharacters(in: .whitespacesAndNewlines)
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard RegistryCredentials.isValidServer(server) else {
            return L("registry.address.hint")
        }
        guard !login.isEmpty else { return L("registry.login.required") }
        guard !token.isEmpty else { return L("registry.token.required") }

        let credential = RegistryCredentials(server: server, login: login, token: token)
        do {
            try RegistryCredentialsKeychain.store(credential)
        } catch {
            return error.localizedDescription
        }
        var book = RegistryCredentialBook(registryAccounts)
        book.upsert(credential)
        registryAccounts = book.entries
        // В журнал — только замаскированная строка: токена там быть не должно.
        note(L("journal.registry.signed.in", credential.masked))
        return nil
    }

    func removeRegistryAccount(_ credential: RegistryCredentials) {
        RegistryCredentialsKeychain.remove(host: credential.host, login: credential.login)
        var book = RegistryCredentialBook(registryAccounts)
        book.remove(host: credential.host)
        registryAccounts = book.entries
        note(L("journal.registry.signed.out", credential.masked))
    }

    /// Открыть «Настройки» → «Реестры»: так заканчивается отказ «нужны учётные
    /// данные», а не поиском раздела руками.
    func requestRegistrySignIn() {
        requestedTab = .settings
    }

    /// Скачивает образ в хранилище iPhone по OCI Distribution API.
    ///
    /// Движок здесь не участвует: `RegistryClient` сам ходит за токеном,
    /// манифестом и слоями, проверяет платформу (`amd64` отклоняется словами до
    /// скачивания) и контрольные суммы. Сеть — `URLSessionRegistryTransport`.
    private func pullFromRegistry(reference: String) async throws -> StoredImage {
        guard let layout = ImageStore.layout() else {
            throw RegistryError.badReference(L("error.phone.storage.unavailable"))
        }
        let client = RegistryClient(
            transport: URLSessionRegistryTransport(),
            availableBytes: { ImageStore.availableBytes() },
            // Вход в реестр (если он есть) поднимает лимит Docker Hub: токен
            // уходит от имени человека, а не анонимно.
            credentials: registryCredentialBook
        )
        return try await client.pull(reference: reference, into: layout) { [weak self] snapshot in
            Task { @MainActor [weak self] in
                self?.applyProgress(snapshot, to: reference)
            }
        }
    }

    /// Проверка архитектуры до предложения скачать: `amd64`-образ не запустится
    /// на телефоне, а качается целиком. Реестр говорит это заранее — манифестом,
    /// без слоёв.
    ///
    /// Неудачный запрос — не отказ: `/distribution` есть не во всяком движке, и
    /// запрещать скачивание из-за него нельзя. Тогда всё как раньше — демон сам
    /// скажет, что образ не запустился.
    private func ensureImageRunsOnPhone(reference: String) async throws {
        guard let platforms = try? await host.imagePlatform(reference: reference) else { return }
        try platforms.verify(image: reference)
    }

    /// Текст отказа скачивания. Отказ проверки (`amd64`-образ, кривой ввод) уже
    /// говорит, что не так и что делать, — не заворачиваем его в «не удалось».
    private static func downloadFailure(reference: String, error: Error) -> String {
        if let draft = error as? ServiceDraftError { return coreText(draft.message) }
        let reason = Self.reason(for: error)
        if let registry = error as? RegistryError { return coreText(registry.message) }
        // `/distribution` молчал (закрытый реестр, старый API), а демон при
        // `platform=linux/arm64` не нашёл варианта: это тот же отказ по
        // архитектуре, и текст должен быть человеческим.
        if ImagePlatformInfo.isMissingARM64(reason) {
            return L("error.image.no.arm64", reference)
        }
        return L("error.image.download.failed", reference, reason)
    }

    /// Выполняет команду в контейнере: `/bin/sh -c <команда>`.
    func runCommand(containerID: String, command: String, shell: String = "/bin/sh") async -> String {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        do {
            let result = try await host.exec(containerID: containerID, command: [shell, "-c", trimmed])
            markGuestChanged(.command)
            var text = result.output
            if result.exitCode != 0 {
                text += text.isEmpty ? "" : "\n"
                text += L("journal.return.code", result.exitCode)
            }
            return text
        } catch {
            return L("journal.error", error)
        }
    }

    /// Пользователь согласился скачать образ: качаем и повторяем запуск.
    ///
    /// Задача привязана к сервису (`offerTasks`): удаление сервиса отменяет её
    /// через `cancelPendingWork`, и загрузка не переживает контейнер.
    func beginDownloadAndStart(_ offer: DownloadOffer) {
        guard offerTasks[offer.serviceID] == nil else { return }
        offerTasks[offer.serviceID] = Task { [weak self] in
            await self?.confirmDownloadAndStart(offer)
            self?.offerTasks[offer.serviceID] = nil
        }
    }

    func confirmDownloadAndStart(_ offer: DownloadOffer) async {
        dismissDownloadOffer()
        guard let service = allServices.first(where: { $0.id == offer.serviceID }) else { return }

        servicePhases[service.id] = L("status.downloading.image")
        // Запись загрузки и её задача — в единственной модели: пока качается,
        // строка образа на месте, где бы ни был человек.
        let started = beginDownload(
            reference: offer.reference,
            serviceTitle: offer.serviceTitle,
            serviceID: service.id
        )
        if !started {
            // Такая загрузка уже идёт (второй записи не будет): своей задачи у
            // сервиса нет, и «скачивание образа…» осталось бы на карточке
            // навсегда.
            servicePhases[service.id] = nil
            return
        }
        // Одна операция на всё: скачивание, импорт и запуск идут с одной
        // кнопкой «Отменить» и одним секундомером.
        startOperations.begin(serviceID: service.id, stage: .digest, at: Date())
    }

    /// Этап запуска по снимку прогресса загрузки: те же фазы, что называет
    /// блок загрузки, но словарём операции (`StartStage`).
    private static func startStage(for snapshot: PullProgress) -> StartStage {
        switch snapshot.phase {
        case .starting:
            return .digest
        case .downloading:
            return .downloading(downloaded: snapshot.downloadedBytes, total: snapshot.totalBytes)
        case .extracting:
            return .extracting
        case .verifying:
            return .verifying
        case .registering:
            return .saving
        }
    }

    /// Новый снимок прогресса для записи загрузки.
    ///
    /// Снимок кладём через модель загрузок: проценты в ней не убывают, даже если
    /// события пришли не по порядку (каждое идёт своей задачей).
    private func applyProgress(_ snapshot: PullProgress, to reference: String) {
        // Этапы и параллельность — в журнал: по нему видно, сколько занял
        // каждый этап и качалось ли несколько слоёв сразу (`t_ba54b60d`).
        let now = Date()
        // Тот же снимок двигает этап запуска, если образ качают ради сервиса:
        // на карточке «скачиваю 120 из 377 МБ», а не безразмерное «загрузка».
        if let serviceID = waitingServiceForImage(reference) {
            startOperations.advance(serviceID: serviceID, to: Self.startStage(for: snapshot))
        }
        let previous = downloads.record(reference)?.progress?.phase
        if previous != snapshot.phase {
            if let previous, let since = downloadStageSince[reference] {
                // Число форматируется до каталога: `%f` с точностью каталог не умеет.
                note(L(
                    "journal.image.stage",
                    reference,
                    coreText(DownloadStatus.stageName(previous)),
                    String(format: "%.1f", now.timeIntervalSince(since))
                ))
            }
            downloadStageSince[reference] = now
            if snapshot.phase == .verifying {
                note(L("journal.image.bytes.received", reference))
            }
        }
        if snapshot.activeLayers > (downloadPeakLayers[reference] ?? 0) {
            downloadPeakLayers[reference] = snapshot.activeLayers
            if snapshot.activeLayers > 1 {
                note(L("journal.image.active.layers", reference, snapshot.activeLayers))
            }
        }
        downloads.apply(snapshot, to: reference, at: now)
    }

    /// Сколько времени заняла загрузка: время по этапам и средняя скорость — в
    /// журнал, чтобы «15 минут на 372 МБ» было видно сразу, а не по опросу.
    private func noteDownloadFinish(_ reference: String, at date: Date = Date()) {
        guard let record = downloads.record(reference) else { return }
        var parts: [String] = []
        if let summary = DownloadStatus.summary(record) {
            parts.append(coreText(summary))
        }
        if let snapshot = record.snapshot {
            parts.append(L("journal.downloaded", coreText(DownloadStatus.megabytes(snapshot.downloadedBytes))))
        }
        note(L("journal.image.downloaded", reference, parts.joined(separator: ", ")))
        downloadStageSince[reference] = nil
        downloadPeakLayers[reference] = nil
    }

    /// Нужен ли вход в реестр и как назвать кнопку: лимит Docker Hub и закрытый
    /// образ лечатся логином и токеном (`t_0a098f2a`).
    private static func signInTitle(for error: Error) -> LocalizedMessage? {
        guard let registry = error as? RegistryError, registry.needsRegistrySignIn else { return nil }
        return registry.signInTitle
    }

    /// Загрузка не удалась: запись остаётся, причина — в ней.
    ///
    /// `signIn` — надпись на кнопке входа в реестр: у отказа «лимит или закрытый
    /// образ» человек сразу видит, куда идти, а не ищет раздел настроек.
    private func failDownload(_ reference: String, message: String, signIn: LocalizedMessage? = nil) {
        // Причина — ответ Docker как есть: он не переводится, а показывается
        // под словом «ошибка» (`core.text.as.is` — подстановка без слов).
        downloads.fail(
            reference,
            message: LocalizedMessage("core.text.as.is", .text(message)),
            at: Date()
        )
        downloadSignInTitles[reference] = signIn
        downloadTasks[reference] = nil
        saveDownloads()
    }

    /// Образ скачан: запись ещё несколько секунд говорит «готов», а строку
    /// «скачивается» заменяет обычная строка хранилища или движка.
    ///
    /// «Готов» виден глазами: без него загрузка молча превращалась в готовый
    /// образ, и конца у неё не было (`t_7d63356c`). Держим недолго и убираем
    /// сами — сообщение о том, что всё уже произошло, не должно висеть.
    private func finishDownload(_ reference: String) {
        downloads.complete(reference, at: Date())
        downloadSignInTitles[reference] = nil
        downloadTasks[reference] = nil
        saveDownloads()
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            guard let self, self.downloads.record(reference)?.state == .done else { return }
            self.downloads.finish(reference)
            self.saveDownloads()
        }
    }

    /// Задача загрузки отменена. Причина важна: сторож прервал — запись с
    /// прогрессом остаётся («продолжить»), человек нажал «отменить» — записи
    /// больше нет.
    private func cancellationOutcome(_ reference: String) {
        downloadTasks[reference] = nil
        if downloads.record(reference)?.state == .interrupted {
            saveDownloads()
            return
        }
        downloads.cancel(reference)
        saveDownloads()
    }

    /// Повтор после отказа и продолжение после обрыва.
    ///
    /// Прогресс не теряется: уже скачанные слои лежат в хранилище, а запись
    /// помнит байты и проценты — с них и продолжаем. Второй записи и второй
    /// строки того же образа не появляется.
    func retryDownload(_ reference: String) {
        guard let record = downloads.record(reference), !record.isRunning else { return }
        downloadTasks[reference]?.cancel()
        downloadTasks[reference] = nil
        guard downloads.resume(reference, at: Date()) != nil else { return }
        saveDownloads()
        startDownloadWatchdog()
        downloadTasks[reference] = Task { [weak self] in
            guard let self else { return }
            await self.runRegistryDownload(reference: reference)
        }
    }

    /// Человек прочитал причину и закрыл: запись об отказе или об обрыве убираем.
    func dismissDownloadFailure(_ reference: String) {
        guard let record = downloads.record(reference), !record.isRunning else { return }
        downloads.dismiss(reference)
        saveDownloads()
    }

    /// Отменяет скачивание образа: пользователь передумал ждать.
    ///
    /// `quiet` — отмена не по нажатию человека (например, удалили контейнер):
    /// итог уже назван в журнале, и тост «Скачивание отменено» был бы вторым
    /// голосом про то же самое.
    func cancelDownload(_ reference: String, quiet: Bool = false) {
        downloadTasks[reference]?.cancel()
        downloadTasks[reference] = nil
        downloads.cancel(reference)
        saveDownloads()
        note(L("journal.image.cancelled", reference))
        guard !quiet else { return }
        // Отмена без подтверждения и без алерта: человек только что нажал сам.
        flash(L("toast.download.cancelled"))
    }

    /// Образы, которые нужны сервисам, но ещё не скачаны: во вкладке «Образы»
    /// показываются предложением скачать.
    ///
    /// Считается на месте, из живого состояния (`ImageSuggestions`): нет ни
    /// флага «уже предлагали», ни отметки «отклонил». Скачанный и снова
    /// удалённый образ возвращается в список, пока его ждёт хоть один сервис.
    var missingImages: [MissingImage] {
        ImageSuggestions.missing(
            services: allServices.map {
                ImageSuggestions.Service(id: $0.id, title: $0.title, reference: $0.imageReference)
            },
            present: knownImages,
            // Запись загрузки (идущая, прерванная, с отказом) уже держит образ:
            // второе предложение «скачать» — вторая строка того же образа.
            downloading: Set(downloads.records.map(\.reference))
        ).map { MissingImage(reference: $0.reference, serviceTitle: $0.serviceTitle) }
    }

    // MARK: - Импорт образа из хранилища в Docker

    /// Импорты по каждому образу: этап, секундомер, байты и отметка последнего
    /// движения. Один источник истины для раздела «Образы» и карточки
    /// контейнера (`t_b821febb`).
    private(set) var importJobs: [String: ImageImportJob] = [:]
    /// Состояния импорта для правил очереди: производная от `importJobs`.
    private var importStates: [String: ImageImportState] {
        importJobs.mapValues(\.state)
    }
    /// Очередь импорта: грузим по одному образу — параллельные загрузки в гостя
    /// под TCI только мешают друг другу, а прогресс перестаёт быть понятным.
    private var importQueue: [String] = []
    private var importTask: Task<Void, Never>?
    /// Какой импорт идёт прямо сейчас: по нему кнопка «Отменить» находит задачу.
    private var importRunningReference: String?
    /// Чей запуск ждёт импорта: после `docker load` этот сервис запускается сам.
    private var importThenStart: [String: String] = [:]
    /// Чей запуск ждёт загрузки образа: ключ — каноническая ссылка. Нужен,
    /// когда скачивание начали не ради сервиса (кнопкой во вкладке «Образы»),
    /// а запуск нажали позже: «скачать и запустить» должно случиться и тогда.
    private var imageWaiters: [String: String] = [:]
    /// Человек нажал «Отменить импорт»: отмену нельзя перепутать с отказом.
    private var importCancelRequested: Set<String> = []
    /// Импорт прерван уходом в фон/снимком: повторим при возврате.
    private var importInterruptedByBackground: Set<String> = []
    /// Зависание `docker load`: причина, с которой импорт погашен сторожевым
    /// таймером (`ImageImportJob.stallLimit`).
    private var importTimeoutReasons: [String: String] = [:]
    /// Стадии быстрой записи по канонической ссылке образа — для общей модели
    /// `ImageStatus`, а не только для строки ожидающего сервиса.
    private var layerFillStatuses: [String: LayerFillStatus] = [:]
    /// Сервисы, которым сейчас показывается стадия быстрой записи слоёв.
    private var layerFillServiceIDs: Set<String> = []
    /// Активный исполнитель записи (для отмены ещё не начатого батча).
    private var activeLayerFillController: LayerFillAppController?
    /// Владелец стадии по канонической ссылке: запоздалый прогресс не должен
    /// воскрешать статус после завершения/отмены.
    private var layerFillTokens: [String: UUID] = [:]
    /// Образы, добавленные при работающей ВМ, ждущие склейки в один батч.
    private var pendingLayerFillRefs: [String] = []
    /// Отложенный запуск батча новых образов.
    private var layerFillBatchTask: Task<Void, Never>?

    /// Образы, которые лежат в хранилище iPhone.
    var storedReferences: Set<String> {
        Set(storedImages.map(\.reference))
    }

    /// Образы, подтверждённые демоном. Список движка — его правда; отдельно от
    /// `knownImages`, где смешаны движок и хранилище.
    var engineReferences: Set<String> {
        engineImageTags
    }

    /// Импорт конкретного образа: с любым написанием той же ссылки.
    func importJob(for reference: String) -> ImageImportJob? {
        if let job = importJobs[reference] { return job }
        return importJobs.first { ImageName.same($0.key, reference) }?.value
    }

    private func importJobKey(for reference: String) -> String? {
        if importJobs[reference] != nil { return reference }
        return importJobs.first { ImageName.same($0.key, reference) }?.key
    }

    /// Фаза карточки импорта: та же подпись, что в разделе «Образы»
    /// (`ImageStatus`), а не второй текст из `servicePhases`.
    func importPhaseTitle(for reference: String, at now: Date = Date()) -> LocalizedMessage? {
        guard importJob(for: reference) != nil else { return nil }
        let status = imageStatus(for: reference, at: now)
        switch status.phase {
        case .importing, .importCancelled, .importInterrupted, .importFailed:
            return status.title(at: now)
        default:
            return nil
        }
    }

    /// Идёт ли импорт этого образа прямо сейчас (для тикающей подписи).
    func isImportingImage(_ reference: String) -> Bool {
        importJob(for: reference)?.isActive == true
    }

    /// Что с образом, нужным сервису, прямо сейчас: готов, качается,
    /// импортируется или его нет. Пока образ готовится, запуск ждёт, а не
    /// записывает «не удалось запустить».
    func imagePreparation(for reference: String) -> ImagePreparation {
        ImagePreparationRules.state(
            reference: reference,
            engine: engineReferences,
            stored: storedReferences,
            downloading: downloads.record(reference)?.isRunning == true,
            importing: importJob(for: reference)?.canCancel == true,
            engineReady: engineState == .ready,
            backgroundImport: backgroundImportRunning
        )
    }

    /// Кто ждёт готовности образа: сервис из записи загрузки или из очереди
    /// ожидания, поставленной нажатием «Запустить».
    private func waitingServiceForImage(_ reference: String) -> String? {
        if let id = downloads.record(reference)?.serviceID { return id }
        return imageWaiters[ImageName.key(reference)]
    }

    /// Честный статус образа: где он и что с ним происходит прямо сейчас.
    func imageStatus(for reference: String, at now: Date = Date()) -> ImageStatus {
        let job = importJob(for: reference)
        return ImageImport.status(
            reference: reference,
            engine: engineReferences,
            stored: storedReferences,
            importState: job?.state ?? .idle,
            job: job,
            layerFill: layerFillStatus(for: reference),
            now: now
        )
    }

    /// Идёт ли сейчас быстрая запись слоёв этого образа.
    func hasLayerFillStatus(_ reference: String) -> Bool {
        layerFillStatus(for: reference) != nil
    }

    private func layerFillStatus(for reference: String) -> LayerFillStatus? {
        if let direct = layerFillStatuses[reference] { return direct }
        let wanted = ImageName.key(reference)
        return layerFillStatuses.first { ImageName.key($0.key) == wanted }?.value
    }

    /// То же для строки списка: признаки места берутся у самой строки — они
    /// уже сведены по digest в `ImageCatalog.merge`, и тег переименованного
    /// образа не должен решать, есть ли образ в хранилище.
    func imageStatus(for image: ImageSummary, at now: Date = Date()) -> ImageStatus {
        let reference = image.repoTags.first ?? image.id
        // Импорт помнят по имени, которым образ лежит в хранилище: у строки,
        // сведённой по digest, тег движка может быть другим.
        let storedRef = storedReference(for: image) ?? reference
        let job = importJob(for: reference) ?? importJob(for: storedRef)
        return ImageImport.status(
            reference: reference,
            inStore: image.inStore,
            inDocker: image.inDocker,
            importState: job?.state ?? .idle,
            job: job,
            layerFill: layerFillStatus(for: reference) ?? layerFillStatus(for: storedRef),
            now: now
        )
    }

    /// Ставит образ в очередь импорта. `serviceID` — чей запуск ждёт образ: он
    /// продолжится сам, как только `docker load` пройдёт.
    func importStoredImage(_ reference: String, thenStart serviceID: String? = nil) {
        guard !reference.isEmpty else { return }
        // Новый образ при уже работающей ВМ: быстрая запись слоёв не ждёт
        // перезапуска среды. Пока батч пишется, сервис не стартует; после
        // успеха и подтверждения видимости запуск продолжится сам.
        if engineState == .ready,
           !engineImageTags.contains(ImageName.key(reference)),
           host.offlineLayerFillHost() != nil {
            if let serviceID { importThenStart[reference] = serviceID }
            scheduleLayerFill(reference)
            return
        }
        // Рабочий путь — `Store/oci.iso` как ro virtio-blk: гость сам
        // импортирует образы через `ctr images import --no-unpack`. `docker
        // load` из приложения — аварийный флаг (по умолчанию выключен), но
        // когда сервис явно ждёт образ, а гость уже поднят со старым
        // `oci.iso`, `docker load` — единственный способ доставить образ в
        // Docker без пересоздания контейнера. Поэтому для ждущего сервиса
        // импорт идёт и без флага.
        guard DockerLoadFallback.isEnabled() || serviceID != nil else {
            guestLog.notice("образы: docker load выключен (флаг \(DockerLoadFallback.defaultsKey, privacy: .public)); образ \(reference, privacy: .public) подаётся через oci.iso")
            if let serviceID {
                imageWaiters.removeValue(forKey: ImageName.key(reference))
                servicePhases[serviceID] = nil
                startOperations.clear(serviceID: serviceID)
            }
            return
        }
        enqueueDockerImport(reference, thenStart: serviceID)
    }

    /// Прежний путь импорта (`docker load`) без проверки флага: им же
    /// пользуется честный фолбэк после неудачной быстрой записи слоёв.
    private func enqueueDockerImport(_ reference: String, thenStart serviceID: String? = nil) {
        guard !reference.isEmpty else { return }
        if let serviceID { importThenStart[reference] = serviceID }
        if importQueue.contains(reference) { return }
        if let job = importJobs[reference], job.isActive { return }
        if importJobs[reference]?.state != .queued {
            importJobs[reference] = ImageImportJob(reference: reference, at: Date())
        }
        importQueue.append(reference)
        pumpImportQueue()
    }

    /// Копит новые образы в один батч: два образа, добавленные подряд, — одна
    /// заморозка ВМ. Пауза склейки совпадает с `OfflineLayerFillFlow`.
    private func scheduleLayerFill(_ reference: String) {
        let key = ImageName.key(reference)
        if pendingLayerFillRefs.contains(where: { ImageName.key($0) == key }) { return }
        pendingLayerFillRefs.append(reference)
        guard layerFillBatchTask == nil else { return }
        layerFillBatchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            await self?.flushPendingLayerFill()
        }
    }

    /// Запускает склеенный батч и продолжает запуски, ждавшие образы.
    private func flushPendingLayerFill() async {
        layerFillBatchTask = nil
        let references = pendingLayerFillRefs
        pendingLayerFillRefs.removeAll()
        guard !references.isEmpty else { return }
        let filled = await fillLayersIfNeeded(references: references)
        resumeImageWaits(forFilled: filled)
    }

    /// Сервис, чей образ записан быстрой записью и подтверждён в Docker,
    /// продолжает запуск сразу — но только после конца записи.
    private func resumeImageWaits(forFilled references: [String]) {
        guard !references.isEmpty else { return }
        let keys = Set(references.map(ImageName.key))
        for (serviceID, wait) in Array(imageWaits) where keys.contains(ImageName.key(wait.reference)) {
            imageWaits.removeValue(forKey: serviceID)
            imageWaiters.removeValue(forKey: ImageName.key(wait.reference))
            if let reference = importThenStart.first(where: { $0.value == serviceID })?.key {
                importThenStart[reference] = nil
            }
            guard let service = allServices.first(where: { $0.id == serviceID }) else { continue }
            if startOperations.isCancelling(serviceID: serviceID) {
                completeCancelledStart(serviceID)
                continue
            }
            servicePhases[serviceID] = nil
            note(L("journal.service.image.appeared", service.resolvedDisplayName, wait.reference))
            record(L("journal.service.image.appeared", service.resolvedDisplayName, wait.reference), for: serviceID)
            if startOperations.isRunning(serviceID: serviceID) {
                continueStartAfterImport(service)
            } else if !busyServiceIDs.contains(serviceID), startTasks[serviceID] == nil {
                start(service)
            }
        }
    }

    /// «Повторить импорт»: тот же путь, но начатый человеком.
    func retryImport(_ reference: String) {
        let key = importJobKey(for: reference) ?? reference
        importJobs[key] = nil
        importCancelRequested.remove(key)
        importTimeoutReasons.removeValue(forKey: key)
        importStoredImage(key)
    }

    /// Отмена импорта человеком: обрываем загрузку, демон получает обрыв
    /// соединения (то же, что Ctrl+C у `docker load`), статус — «отменён».
    func cancelImport(_ reference: String) {
        let key = importJobKey(for: reference) ?? reference
        guard let job = importJobs[key], job.canCancel else { return }
        importCancelRequested.insert(key)
        if let index = importQueue.firstIndex(of: key) {
            importQueue.remove(at: index)
            var cancelled = job
            cancelled.cancel(at: Date())
            importJobs[key] = cancelled
            let serviceID = importThenStart[key]
            clearImportServicePhase(key)
            importThenStart[key] = nil
            note(L("journal.image.import.cancelled", key))
            if let serviceID { finishCancelledImportStart(serviceID) }
            return
        }
        if importRunningReference == key {
            importTask?.cancel()
        } else {
            var cancelled = job
            cancelled.cancel(at: Date())
            importJobs[key] = cancelled
            let serviceID = importThenStart[key]
            clearImportServicePhase(key)
            importThenStart[key] = nil
            note(L("journal.image.import.cancelled", key))
            if let serviceID { finishCancelledImportStart(serviceID) }
        }
    }

    /// Уход в фон/снимок: импорт не должен переживать паузу гостя. Обрываем
    /// активный и помечаем «прерван снимком» — при возврате повторим.
    func interruptImportsForSnapshot() {
        let now = Date()
        let reason = L("images.import.interrupted")
        for (key, job) in importJobs where job.isActive || job.state == .queued {
            var interrupted = job
            interrupted.interrupt(reason: reason, at: now)
            importJobs[key] = interrupted
            importQueue.removeAll { $0 == key }
            note(L("journal.image.import.interrupted", key))
            if importRunningReference == key {
                importInterruptedByBackground.insert(key)
            }
        }
        if let current = importRunningReference, importInterruptedByBackground.contains(current) {
            importTask?.cancel()
        }
    }

    /// Вернулись на экран: прерванные снимком импорты повторяются сами.
    func resumeInterruptedImports() {
        let interrupted = importJobs
            .filter { key, job in
                if case .interrupted = job.state { return true }
                return false
            }
            .map(\.key)
            .sorted()
        guard !interrupted.isEmpty else { return }
        for key in interrupted {
            importJobs[key] = nil
            importStoredImage(key)
        }
        note(L("journal.image.import.requeued", interrupted.joined(separator: ", ")))
    }

    private func clearImportServicePhase(_ reference: String) {
        if let serviceID = importThenStart[reference] {
            servicePhases[serviceID] = nil
        }
    }

    /// Закрыть операцию запуска, которая ждала отменённый импорт.
    private func finishCancelledImportStart(_ serviceID: String) {
        if startOperations.isRunning(serviceID: serviceID)
            || startOperations.isCancelling(serviceID: serviceID) {
            completeCancelledStart(serviceID)
        }
    }

    /// Отмена импорта, который ждёт запуск сервиса.
    ///
    /// Сигнал — отмена задачи импорта (``importTask``) и пропуск в очереди;
    /// уборку архива и честный статус «отменён» доводит `runImport`.
    /// Прерывание самого `docker load` в гостях — обрыв HTTP-соединения.
    private func cancelImportWaiting(on serviceID: String) {
        let references = importThenStart.filter { $0.value == serviceID }.map(\.key)
        guard !references.isEmpty else {
            // Импорт уже закончился, а запуск ещё не начался.
            startTasks[serviceID]?.cancel()
            if startTasks[serviceID] == nil { completeCancelledStart(serviceID) }
            return
        }
        var waitsForTask = false
        for reference in references {
            if importRunningReference == reference {
                importCancelRequested.insert(reference)
                importTask?.cancel()
                waitsForTask = true
            } else {
                if let index = importQueue.firstIndex(of: reference) {
                    importQueue.remove(at: index)
                }
                let key = ImageName.key(reference)
                pendingLayerFillRefs.removeAll { ImageName.key($0) == key }
                activeLayerFillController?.cancelPending(reference)
                if var job = importJobs[reference], job.canCancel {
                    job.cancel(at: Date())
                    importJobs[reference] = job
                }
                importThenStart[reference] = nil
                note(L("journal.image.import.cancelled", reference))
            }
        }
        if !waitsForTask && !importThenStart.values.contains(serviceID) {
            completeCancelledStart(serviceID)
        }
    }

    private func pumpImportQueue() {
        guard importTask == nil, !importQueue.isEmpty else { return }
        let reference = importQueue.removeFirst()
        importRunningReference = reference
        importTask = Task { [weak self] in
            await self?.runImport(reference)
            guard let self else { return }
            self.importTask = nil
            if self.importRunningReference == reference { self.importRunningReference = nil }
            self.pumpImportQueue()
        }
    }

    /// Событие импорта от транспорта: байты архива или строка прогресса
    /// распаковки. Обновляет тот же `importJobs`, из которого считается статус.
    private func applyImportProgress(_ event: ImageLoadProgressEvent, reference: String) {
        guard var job = importJobs[reference] else { return }
        let now = Date()
        switch event {
        case .uploading(let sent, let total):
            if total > 0, sent >= total {
                job.beginExtracting(at: now)
            } else {
                job.transferred(sentBytes: sent, totalBytes: total, at: now)
            }
        case .daemon(let percent):
            job.daemonProgress(percent: percent, at: now)
        }
        importJobs[reference] = job
    }

    /// `docker load` одного образа из хранилища iPhone и проверка, что демон его
    /// увидел. Отказ остаётся статусом с причиной — «загружен» вслепую не
    /// ставится, иначе следующий запуск снова упрётся в «нет образа».
    private func runImport(_ reference: String) async {
        let serviceID = importThenStart[reference]
        guard engineState == .ready else {
            // Грузить некому: образ остаётся в хранилище и уедет в Docker при
            // старте среды — очередь там и сработает. Чей запуск ждал образ, не
            // забываем: иначе контейнер не поднимется сам после старта Docker.
            if let serviceID {
                servicePhases[serviceID] = nil
                // Операция ждёт движка, а не идёт: карточка не должна показывать
                // «импортирую» и секундомер, который никогда не кончится.
                startOperations.clear(serviceID: serviceID)
            }
            note(L("journal.image.import.deferred", reference))
            return
        }
        if let serviceID { startOperations.advance(serviceID: serviceID, to: .importing) }
        criticalSections.begin(.imageImport)
        defer { endCriticalSection(.imageImport) }
        let started = Date()
        var archive: URL?
        var archiveBuiltAt: Date?
        do {
            if var job = importJobs[reference] {
                job.beginBuilding(at: started)
                importJobs[reference] = job
            }
            guard let layout = ImageStore.layout() else {
                throw DockerArchiveError.io(.text("error.phone.storage.unavailable"))
            }
            // Сборка архива — сотни мегабайт чтения и записи; на главном потоке
            // это заморозило бы экран на всё время импорта.
            let file = try await Task.detached(priority: .utility) {
                try Self.makeImportArchive(layout: layout, reference: reference)
            }.value
            if Task.isCancelled || importInterruptedByBackground.contains(reference)
                || importCancelRequested.contains(reference) {
                try? FileManager.default.removeItem(at: file)
                throw CancellationError()
            }
            archive = file
            let builtAt = Date()
            archiveBuiltAt = builtAt
            let archiveBytes = (try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize)
                .map { Int64($0) } ?? 0
            if var job = importJobs[reference] {
                job.archiveBuilt(sizeBytes: archiveBytes, at: builtAt)
                importJobs[reference] = job
            }
            // Отмену могли нажать, пока собирался архив: не грузим его в Docker.
            try Task.checkCancellation()
            if let serviceID, startOperations.isCancelling(serviceID: serviceID) {
                importCancelRequested.insert(reference)
                throw CancellationError()
            }
            note(L(
                "journal.image.archive.built",
                reference,
                String(format: "%.1f", builtAt.timeIntervalSince(started))
            ))
            note(L("journal.image.importing", reference))
            let loadStarted = Date()
            // Сторож импорта: раз в секунду смотрит на этап/байты/слои.
            // Тишина дольше `ImageImportJob.stallLimit` — импорт завис:
            // предлагаем отмену/повтор, а не ждём семь минут. Раз в 15 с
            // пишем в журнал, что импорт жив.
            let watch = Task { [weak self] in
                var lastLog = Date()
                var liveness = ImageImportLiveness()
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(1))
                    guard !Task.isCancelled else { return }
                    guard let self else { return }
                    let now = Date()
                    guard let job = self.importJobs[reference], job.isActive else { return }
                    if job.isStalled(at: now) {
                        let seconds = Int(ImageImportJob.stallLimit)
                        let reason = L("images.import.timeout", seconds)
                        self.importTimeoutReasons[reference] = reason
                        self.note(L("journal.image.import.timeout", reference, seconds))
                        self.importTask?.cancel()
                        return
                    }
                    // `docker load` распаковывает слой молча минутами: тишину
                    // вывода/байтов проверяем короткой пробой демона. Ответил —
                    // это признак жизни, таймер сбрасывается; мёртвый демон не
                    // ответит, и `isStalled` сработает.
                    if liveness.shouldProbe(in: job, at: now) {
                        let alive = await self.host.importLivenessProbe()
                        if alive, var fresh = self.importJobs[reference], fresh.isActive {
                            fresh.noteActivity(at: Date())
                            self.importJobs[reference] = fresh
                        }
                    }
                    if now.timeIntervalSince(lastLog) >= 15 {
                        lastLog = now
                        self.note(L(
                            "journal.image.load.progress",
                            reference,
                            job.elapsedSeconds(at: now)
                        ))
                    }
                }
            }
            defer { watch.cancel() }
            let loadTimings = try await host.importImage(archive: file, reference: reference) { [weak self] event in
                Task { @MainActor [weak self] in
                    self?.applyImportProgress(event, reference: reference)
                }
            }
            if var job = importJobs[reference] {
                job.complete(at: Date())
                importJobs[reference] = job
            }
            if let archiveBuiltAt {
                let stages = ImageImportTimings(
                    buildStartedAt: started,
                    archiveBuiltAt: archiveBuiltAt,
                    transferFinishedAt: loadTimings.transferFinishedAt,
                    loadFinishedAt: loadTimings.loadFinishedAt,
                    verifyFinishedAt: loadTimings.verifyFinishedAt
                )
                note(stages.journalMessage(reference: reference))
            }
            // `docker load` успел до отмены: образ в Docker, но контейнер не
            // запускаем — человек нажал «Отменить».
            let cancelled = Task.isCancelled
                || importCancelRequested.remove(reference) != nil
                || (serviceID.map { startOperations.isCancelling(serviceID: $0) } ?? false)
            if cancelled {
                let byBackground = importInterruptedByBackground.remove(reference) != nil
                knownImages.insert(ImageName.key(reference))
                engineImageTags.insert(ImageName.key(reference))
                markGuestChanged(.images)
                if let file = archive {
                    try? FileManager.default.removeItem(at: file)
                    archive = nil
                }
                if byBackground {
                    // Загрузка успела до отмены: при возврате образ
                    // импортируется заново (это быстро), а запуск,
                    // ожидавший его, продолжится сам.
                    var job = ImageImportJob(reference: reference, at: Date())
                    job.interrupt(reason: L("images.import.interrupted"), at: Date())
                    importJobs[reference] = job
                    clearImportServicePhase(reference)
                    return
                }
                note(L("journal.image.import.cancelled", reference))
                importThenStart[reference] = nil
                if let serviceID {
                    servicePhases[serviceID] = nil
                    completeCancelledStart(serviceID)
                }
                return
            }
            importThenStart[reference] = nil
            knownImages.insert(ImageName.key(reference))
            engineImageTags.insert(ImageName.key(reference))
            // `docker load` меняет состояние машины: снимок до него образом не
            // содержит.
            markGuestChanged(.images)
            note(L(
                "journal.image.load.done",
                reference,
                String(format: "%.1f", Date().timeIntervalSince(loadStarted)),
                String(format: "%.1f", Date().timeIntervalSince(started))
            ))
            if let file = archive {
                try? FileManager.default.removeItem(at: file)
                archive = nil
            }
            if let serviceID { servicePhases[serviceID] = nil }
            await refreshEngineState()
            // Запуск, который ждал образ, продолжается сам: человек нажал
            // «Запустить», а не «запустить и потом ещё раз запустить».
            importThenStart[reference] = nil
            if let serviceID, let service = allServices.first(where: { $0.id == serviceID }) {
                if Task.isCancelled || startOperations.isCancelling(serviceID: serviceID) {
                    completeCancelledStart(serviceID)
                    return
                }
                note(L("journal.service.image.loaded", service.resolvedDisplayName))
                continueStartAfterImport(service)
            }
        } catch {
            if let archive { try? FileManager.default.removeItem(at: archive) }
            if importInterruptedByBackground.remove(reference) != nil {
                // Уход в фон: статус уже «импорт прерван снимком», службу
                // отпускаем, чей запуск ждал — запомнен, повторится при возврате.
                if var job = importJobs[reference], job.isActive {
                    job.interrupt(reason: L("images.import.interrupted"), at: Date())
                    importJobs[reference] = job
                }
                clearImportServicePhase(reference)
                return
            }
            importThenStart[reference] = nil
            // Таймаут тоже приходит отменой задачи — причину проверяем раньше
            // пользовательской отмены, иначе зависание стало бы «отменён».
            if let timeout = importTimeoutReasons.removeValue(forKey: reference) {
                if var job = importJobs[reference] {
                    job.fail(reason: timeout, at: Date())
                    importJobs[reference] = job
                }
                note(L("journal.image.import.failed", reference, timeout))
                if let serviceID {
                    servicePhases[serviceID] = nil
                    record(L("journal.import.failed", timeout), for: serviceID)
                }
                return
            }
            if importCancelRequested.remove(reference) != nil
                || Self.isCancellation(error) || Task.isCancelled {
                // Импорт прерван: недоимпортированный образ не числится
                // загруженным, его снова можно импортировать. Прерывание
                // `docker load` в госте и уборку слоёв доводит механизм
                // движка (`t_b821febb`).
                if var job = importJobs[reference] {
                    job.cancel(at: Date())
                    importJobs[reference] = job
                }
                note(L("journal.image.import.cancelled", reference))
                if let serviceID {
                    servicePhases[serviceID] = nil
                    if startOperations.isCancelling(serviceID: serviceID)
                        || startOperations.isRunning(serviceID: serviceID) {
                        completeCancelledStart(serviceID)
                    } else {
                        record(L("journal.import.failed", L("images.import.cancelled")), for: serviceID)
                    }
                }
                return
            }
            let reason = Self.reason(for: error)
            if var job = importJobs[reference] {
                job.fail(reason: reason, at: Date())
                importJobs[reference] = job
            }
            note(L("journal.image.import.failed", reference, reason))
            importThenStart[reference] = nil
            if let serviceID {
                servicePhases[serviceID] = nil
                record(L("journal.import.failed", reason), for: serviceID)
                _ = startOperations.finish(serviceID: serviceID, running: false, failed: true, at: Date())
            }
        }
    }

    /// docker-archive для одного образа в каталоге хранилища: файл удаляется
    /// сразу после загрузки, а `Store/tmp` чистится при старте приложения.
    ///
    /// `nonisolated static`: вызывается из фоновой задачи — файловая работа не
    /// должна идти на главном потоке.
    nonisolated static func makeImportArchive(layout: ImageLayout, reference: String) throws -> URL {
        try layout.prepare()
        let url = layout.temporaryDirectory.appendingPathComponent("import-\(UUID().uuidString).tar")
        _ = try DockerArchive.write(layout: layout, reference: reference, to: url)
        return url
    }

    /// Среда только что ответила: забираем из хранилища всё, чего в ней нет.
    ///
    /// Это и есть очередь «импортировать при старте»: образ, скачанный при
    /// выключенном движке, попадает в Docker сам, без единого нажатия.
    ///
    /// Перед постановкой в очередь сверяемся с фактическим списком демона:
    /// после восстановления снимка кэш `engineImageTags` мог не знать об уже
    /// загруженном образе, и очередь грузила его второй раз (`t_cacac10e`).
    /// Быстрая запись слоёв новых образов при замороженной ВМ
    /// (`OfflineLayerFillFlow`). Повторяет сверку видимости в Docker и при
    /// любой неудаче честно уходит на прежний путь — `docker load`.
    @discardableResult
    private func fillLayersIfNeeded(references: [String]) async -> [String] {
        guard !references.isEmpty else { return [] }
        guard let root = ImageStore.root(),
              let stamp = ImageStore.imageSetStamp(),
              let dataDisk = try? GuestImage.dataDiskURL(),
              let fillHost = host.offlineLayerFillHost() else {
            for reference in references {
                enqueueDockerImport(reference, thenStart: importThenStart[reference])
            }
            return []
        }
        // Батчи быстрой записи идут по очереди: второй поток не должен
        // морозить ВМ и трогать vdb, пока первый ещё пишет слои.
        while activeLayerFillController != nil {
            try? await Task.sleep(for: .milliseconds(100))
        }
        let ledgerURL = root.appendingPathComponent("layer-fill.json")
        let ledger = LayerFillLedger.load(from: ledgerURL)
        guard LayerFillLedger.needsFill(ledger: ledger, stamp: stamp, references: references) else {
            return references
        }
        note(L("journal.layers.schedule", references.joined(separator: ", ")))
        let token = UUID()
        for reference in references { layerFillTokens[ImageName.key(reference)] = token }
        let engineHost = host
        let controller = LayerFillAppController(
            settings: LayerFillAppSettings(
                fillHost: fillHost,
                dataDiskPath: dataDisk.path,
                ociLayoutPath: root.appendingPathComponent("oci", isDirectory: true).path,
                ledgerURL: ledgerURL,
                stamp: stamp,
                visibilityTimeout: .seconds(120),
                visibilityPoll: .seconds(2)
            ),
            probe: {
                let images = try await engineHost.images()
                return Set(images.flatMap(\.repoTags).map(ImageName.key))
            },
            progress: { [weak self] refs, status in
                Task { @MainActor [weak self] in
                    self?.applyLayerFillStatus(status, references: refs, token: token)
                }
            }
        )
        activeLayerFillController = controller
        let result = await controller.run(references: references)
        activeLayerFillController = nil
        clearLayerFillStatus(references: references, token: token)
        switch result {
        case .filled(let outcome):
            let result = outcome.result
            note(L("journal.layers.filled", references.joined(separator: ", "),
                   result?.appliedLayers.count ?? 0, result?.skippedLayers.count ?? 0))
            for reference in references {
                knownImages.insert(ImageName.key(reference))
                engineImageTags.insert(ImageName.key(reference))
            }
            await refreshEngineState()
            return references
        case .skipped:
            // Журнал уже покрывает образ, но в Docker его не видно (иначе он
            // не попал бы в кандидаты) — честно идём прежним путём.
            for reference in references {
                enqueueDockerImport(reference, thenStart: importThenStart[reference])
            }
            return []
        case .fallback(let reason, let refs, let notVisible):
            if reason == "stage=failed" || reason == "reason=no-outcome" {
                note(L("journal.layers.fallback", reason, "reported by flow"))
            }
            for reference in refs {
                if notVisible.contains(reference) {
                    note(L("journal.layers.image.not.visible", reference))
                }
                enqueueDockerImport(reference, thenStart: importThenStart[reference])
            }
            return []
        case .unavailable(let refs):
            for reference in refs {
                enqueueDockerImport(reference, thenStart: importThenStart[reference])
            }
            return []
        case .cancelled:
            return []
        }
    }

    private func applyLayerFillStatus(_ status: LayerFillStatus?, references: [String], token: UUID) {
        let keys = references.map(ImageName.key)
        if let status {
            let text: String
            switch status {
            case .preparingSnapshots:
                text = L("status.layers.snapshots")
            case .stoppingEngine:
                text = L("status.layers.stopping")
            case .writingLayer(let current, let total):
                text = L("status.layers.writing", current, total)
            case .returningEngine:
                text = L("status.layers.returning")
            }
            var applied = false
            for key in keys where layerFillTokens[key] == token {
                layerFillStatuses[key] = status
                applied = true
            }
            guard applied else { return }
            layerFillServiceIDs.removeAll()
            for serviceID in imageWaiters.values {
                servicePhases[serviceID] = text
                layerFillServiceIDs.insert(serviceID)
            }
        } else {
            clearLayerFillStatus(references: references, token: token)
        }
    }

    private func clearLayerFillStatus(references: [String], token: UUID) {
        for reference in references {
            let key = ImageName.key(reference)
            if layerFillTokens[key] == token {
                layerFillTokens[key] = nil
                layerFillStatuses[key] = nil
            }
        }
        for serviceID in layerFillServiceIDs {
            servicePhases[serviceID] = nil
        }
        layerFillServiceIDs.removeAll()
    }

    func importQueuedImagesAtEngineStart() async {
        // Отложенные удаления образов из движка — первыми: движок только что
        // ответил, а образ, удалённый на iPhone, не должен остаться в docker.
        await processPendingImageDeletions()
        // Новая среда — новая попытка: прошлый отказ не приговор, но и
        // повторять его бесконечно нельзя — импорт идёт ровно один раз за старт.
        for (reference, job) in importJobs {
            if case .failed = job.state { importJobs[reference] = nil }
        }
        // Список демона — правда; одна повторная попытка на случай, если демон
        // ещё не отошёл сразу после restore.
        var live: [ImageSummary]?
        for attempt in 0..<2 {
            if let fetched = try? await host.images() {
                live = fetched
                break
            }
            if attempt == 0 { try? await Task.sleep(nanoseconds: 300_000_000) }
        }
        var liveEngine: Set<String>?
        var liveDigests: [String: Set<String>] = [:]
        if let live {
            let fromEngine = live.filter { image in
                !deletingImageIDs.contains(image.id)
                    && !image.repoTags.contains(where: { tag in
                        deletingImageIDs.contains("tag:\(tag)")
                    })
            }
            let tags = Set(fromEngine.flatMap { $0.repoTags }.map(ImageName.key))
            engineImageTags = tags
            knownImages = engineImageTags.union(storedImages.map(\.canonical))
            let pendingKeys = Set((pendingDeletionQueue()?.load() ?? []).map(\.reference))
            // Кандидаты — образы из хранилища, которых ещё нет в Docker, и не
            // удаляемые. Образ, добавленный при выключенной ВМ, попадает сюда
            // при следующем старте и пишется офлайн, без распаковки гостем.
            let fillRefs = LayerFillAppController.referencesToFill(
                stored: storedImages.map(\.reference),
                engine: engineImageTags,
                deleting: deletingImageIDs,
                pendingDeletions: pendingKeys
            )
            let filled = await fillLayersIfNeeded(references: fillRefs)
            resumeImageWaits()
            resumeImageWaits(forFilled: filled)
            var liveTags = tags
            if !filled.isEmpty {
                let filledKeys = Set(filled.map(ImageName.key))
                liveTags.formUnion(filledKeys)
                engineImageTags.formUnion(filledKeys)
            }
            liveEngine = liveTags
            for image in fromEngine {
                for tag in image.repoTags {
                    liveDigests[ImageName.key(tag), default: []].formUnion(image.manifestDigests)
                }
            }
            let reconcile = ImageReconcile.plan(
                stored: storedImages,
                engine: fromEngine,
                pendingDeletions: pendingKeys,
                busy: Set(importStates.keys).union(importQueue)
            )
            var removedKeys = Set<String>()
            for row in reconcile.imagesToRemove where !deletingImageIDs.contains(row.id) {
                do {
                    try await host.removeImage(id: row.id)
                    removedKeys.formUnion(row.repoTags.map(ImageName.key))
                    markGuestChanged(.images)
                    note(L("journal.image.reconciled.removed", row.repoTags.first ?? row.id))
                } catch {
                    continue
                }
            }
            if !removedKeys.isEmpty {
                // Убранные строки не должны считаться присутствующими ни в
                // кэше, ни при постановке импорта в очередь ниже.
                engineImageTags.subtract(removedKeys)
                knownImages.subtract(removedKeys)
                liveEngine = engineImageTags
            }
            // Полнота образа в хранилище: запись без части слоёв — `incomplete`,
            // его нужно доимпортировать, а не считать готовым.
            let catalog = ImageStore.catalog()
            var incomplete: Set<String> = []
            var storedDigests: [String: String] = [:]
            for image in storedImages {
                storedDigests[ImageName.key(image.reference)] = image.digest
                if let catalog, !catalog.isComplete(image) {
                    incomplete.insert(ImageName.key(image.reference))
                }
            }
            // Образ уже в Docker — помечаем готовым, чтобы интерфейс не держал
            // на нём «в очереди на импорт» и не грузил его снова. Только при
            // полном совпадении: имя, digest и не incomplete.
            let now = Date()
            for image in storedImages {
                guard ImageImport.isFullyPresent(
                    reference: image.reference,
                    storedDigest: image.digest,
                    engine: tags,
                    liveDigests: liveDigests,
                    incomplete: incomplete
                ),
                let job = importJobs[image.reference], job.state != .loaded else { continue }
                var loaded = job
                loaded.alreadyLoaded(at: now)
                importJobs[image.reference] = loaded
                importQueue.removeAll { ImageName.same($0, image.reference) }
            }
        }
        let catalog = ImageStore.catalog()
        var incomplete: Set<String> = []
        var storedDigests: [String: String] = [:]
        for image in storedImages {
            storedDigests[ImageName.key(image.reference)] = image.digest
            if let catalog, !catalog.isComplete(image) {
                incomplete.insert(ImageName.key(image.reference))
            }
        }
        // `oci.iso` гость подключает сам до старта dockerd; `docker load`
        // остаётся только аварийным флагом и по умолчанию не ставит образы в
        // очередь вовсе.
        let shared: Set<String> = DockerLoadFallback.isEnabled()
            ? []
            : Set(storedImages.map { ImageName.key($0.reference) })
        let queue = ImageImport.queuedForEngineStart(
            references: storedImages.map(\.reference),
            engine: engineReferences,
            liveEngine: liveEngine,
            states: importStates,
            liveDigests: liveDigests,
            storedDigests: storedDigests,
            incomplete: incomplete,
            shared: shared
        )
        guard !queue.isEmpty else { return }
        note(L("journal.images.import.queue", queue.count, queue.joined(separator: ", ")))
        for reference in queue {
            importStoredImage(reference)
        }
    }

    /// Останавливает сервис: одна кнопка, две ступени.
    ///
    /// Первое нажатие — мягкая остановка: стоп-сигнал (`SIGTERM` по умолчанию,
    /// `docker stop` послал бы именно его) и ожидание до ``StopButton/softGrace``
    /// секунд. Контейнер встал сам — кнопка снова «Запустить». Не встал — та же
    /// кнопка предлагает принудительную остановку; SIGKILL посылает только
    /// человек, автоматом больше не добиваем: под TCI демон отвечает медленно,
    /// и прежнее «жёстко через 3 с» убивало контейнер без спроса.
    func stopService(_ service: CatalogService) async {
        // Пока идёт остановка, второе нажатие ничего не ускоряет: принудительная
        // ступень появляется сама, через ``StopButton/softGrace`` секунд.
        guard stopSessions[service.id] == nil else { return }

        let containerID = runningService(for: service)?.containerID
            ?? containerID(for: service)
        guard let containerID else { return }

        serviceError = nil
        // Остановка — уже ответ на ошибку: причина «не удалось запустить» с
        // карточки уходит.
        startFailures[service.id] = nil
        imageWaits.removeValue(forKey: service.id)
        let startedAt = Date()
        stopSessions[service.id] = StopSession(
            containerID: containerID,
            startedAt: startedAt,
            button: .stopping(since: startedAt)
        )
        running.removeAll { $0.id == service.id }
        containers.removeAll { $0.id == containerID }
        // Карточка ушла из списка — кэш на диске тоже: иначе остановленный
        // контейнер с опубликованным портом «выживает» перезапуск приложения
        // (`t_b2002cb4`). Проброс снимаем: остановленный контейнер не держит
        // порт, а номер за сервисом остаётся — при запуске публикуем снова.
        saveCachedContainers()
        await releaseForward(serviceID: service.id)
        reachableServiceIDs.remove(service.id)
        let signal = service.options?.stopSignal ?? "SIGTERM"
        record(L("journal.stop.soft", signal, String(containerID.prefix(12))), for: service.id)
        note(L("journal.service.stopping.soft", service.resolvedDisplayName))

        // `docker stop` сам добил бы контейнер через `t` секунд, и принудительная
        // ступень была бы обманом: посылаем тот же сигнал, но без добивания.
        //
        // Попытка пишется в журнал и здесь: команда, код и время — иначе по
        // записям видно только принудительную ступень, а мягкая молчит
        // (`t_94b07ddc`).
        let signalStarted = Date()
        do {
            try await host.signal(containerID: containerID, signal: signal)
            recordStopAttempt(
                StopAttempt(
                    command: "kill --signal \(signal)",
                    outcome: .ok,
                    seconds: Date().timeIntervalSince(signalStarted)
                ),
                serviceID: service.id
            )
        } catch {
            record(L("journal.signal.undelivered", signal, error), for: service.id)
            recordStopAttempt(
                StopAttempt(
                    command: "kill --signal \(signal)",
                    outcome: ForceStop.outcome(for: error, callTimeout: StopButton.softGrace),
                    seconds: Date().timeIntervalSince(signalStarted)
                ),
                serviceID: service.id
            )
        }

        if await waitForExit(containerID: containerID, timeout: StopButton.softGrace) {
            finishStop(service, forced: false)
            return
        }
        guard stopSessions[service.id] != nil else { return }
        stopSessions[service.id]?.button = .forceReady(since: startedAt)
        record(L("journal.soft.stop.timeout", Int(StopButton.softGrace)), for: service.id)
        note(L("journal.service.soft.stop.failed", service.resolvedDisplayName))
        await refreshEngineState()
    }

    /// Принудительная остановка: SIGKILL → `rm -f` → проверка движка.
    ///
    /// Раньше здесь было три дефекта сразу (`t_94b07ddc`): `kill` шёл через
    /// `retrying` пять раз, каждый вызов ждал ответа демона до десяти минут
    /// (предел сессии), `rm -f` не пробовали вовсе, а неудачу глушил `try?` —
    /// карточка говорила «остановлен», контейнер продолжал работать, и
    /// следующий опрос статуса вставал в ту же очередь: «Docker не отвечает»
    /// навсегда. Теперь каждая ступень ограничена сроком, эскалация встроена, а
    /// отказ доходит до человека причиной и кнопкой «Пересоздать».
    func forceStopService(_ service: CatalogService) async {
        guard var session = stopSessions[service.id],
              case .forceReady = session.button.advanced(at: Date()) else { return }
        session.button = .forcing
        stopSessions[service.id] = session
        record(L("journal.stop.forced"), for: service.id)
        note(L("journal.service.stopping.forced", service.resolvedDisplayName))

        let containerID = session.containerID
        let host = self.host
        let stop = ForceStop(
            kill: { try await host.kill(containerID: containerID) },
            remove: { try await host.removeContainerForced(containerID: containerID) },
            isRunning: { try await host.isContainerRunning(containerID: containerID) },
            ping: { try await host.pingDaemon() }
        )
        let report = await stop.run()
        // Журнал ведётся по каждой попытке: команда, код и время. Без него
        // «не удалось остановить» — утверждение без доказательства.
        for attempt in report.attempts {
            recordStopAttempt(attempt, serviceID: service.id)
        }

        switch report.verdict {
        case .stopped:
            finishStop(service, forced: true)
        case .failed(let refusal):
            // Карточка больше не «останавливается»: остановка провалилась.
            // Кнопка предлагает единственный выход — пересоздание.
            stopSessions[service.id]?.button = .failed(refusal)
            record(L("journal.stop.failed", coreText(refusal.message)), for: service.id)
            note(L("journal.service.stop.failed", service.resolvedDisplayName, coreText(refusal.message)))
            if refusal.needsEngineRestart {
                await restartEngineAfterFailedStop(service)
            } else {
                // Демон отвечает — значит правду о контейнере можно узнать.
                await refreshEngineState()
            }
        }
    }

    /// Строка журнала об одной попытке остановки: команда, код и время.
    private func recordStopAttempt(_ attempt: StopAttempt, serviceID: String) {
        record(
            L(
                "journal.stop.attempt",
                attempt.command,
                coreText(attempt.code),
                String(format: "%.1f", attempt.seconds)
            ),
            for: serviceID
        )
    }

    /// Демон не отвечает вовсе: перезапуск движка, а не «Docker не отвечает»
    /// навсегда.
    ///
    /// Проверка движка уже сделана (`ForceStop` спросил `ping`): сюда попадаем
    /// только когда молчит сам демон. Среда поднимается заново — данные в
    /// папках живут на диске гостя и это переживают.
    private func restartEngineAfterFailedStop(_ service: CatalogService) async {
        record(L("journal.stop.engine.restart"), for: service.id)
        note(L("journal.engine.restart.after.stop"))
        toast = L("toast.engine.restart.after.stop")
        // Журнал сохраняем: строки попыток — единственный след того, на чём
        // именно встала остановка.
        await restart(resetAutomaticBudget: true)
    }

    /// Снимает «Не удалось остановить» с тех сервисов, чей контейнер уже не
    /// работает: снимок демона — доказательство, а старая причина — нет.
    private func clearSettledStopFailures() {
        for (serviceID, session) in stopSessions {
            guard case .failed = session.button else { continue }
            let stillRunning = containers.contains { $0.id == session.containerID && $0.state.isRunning }
            guard !stillRunning else { continue }
            stopSessions[serviceID] = nil
            record(L("journal.container.stopped"), for: serviceID)
        }
    }

    /// Завершает остановку: сессия снимается, карточка получает правду.
    private func finishStop(_ service: CatalogService, forced: Bool) {
        stopSessions[service.id] = nil
        markGuestChanged(.containers)
        record(
            forced ? L("journal.container.stopped.forced")
                   : L("journal.container.stopped"),
            for: service.id
        )
        note(forced ? L("journal.service.stopped.forced", service.resolvedDisplayName)
                    : L("journal.service.stopped", service.resolvedDisplayName))
        Task { [weak self] in
            guard let self else { return }
            await self.refreshEngineState()
            // Последний контейнер остановлен — Docker выключается после паузы.
            await self.scheduleIdleStop()
        }
    }

    /// Ждёт, пока контейнер перестанет работать: опрос раз в полсекунды.
    /// `false` — не дождались за `timeout` секунд (значит, нужен SIGKILL).
    ///
    /// Срок проверяется до опроса, а сам опрос ограничен по времени: раньше
    /// зависший демон держал `containers()` до десяти минут, и «мягкая
    /// остановка» превращалась в вечное ожидание вместо перехода к
    /// принудительной (`t_94b07ddc`).
    private func waitForExit(containerID: String, timeout: TimeInterval) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            // Отказ демона — не выход контейнера: ждём дальше и не врём карточке.
            if (try? await host.isContainerRunning(containerID: containerID)) == false {
                return true
            }
            try? await Task.sleep(for: .milliseconds(500))
        }
        return false
    }

    // MARK: - Docker по требованию: выключение по последнему контейнеру

    /// Работающих контейнеров нет: через ``EngineDemand/idleStopDelay`` Docker
    /// выключается.
    ///
    /// Вызывается после остановки и удаления контейнера. Пауза нужна не ради
    /// красоты: остановил один сервис, чтобы запустить другой, — Docker
    /// остаётся поднятым, и человек не ждёт холодной загрузки.
    func scheduleIdleStop() async {
        guard engineState == .ready else {
            cancelIdleStop()
            return
        }
        let running = (try? await host.containers())?.filter { $0.state.isRunning } ?? []
        guard running.isEmpty else {
            cancelIdleStop(reason: running.count == 1
                ? L("journal.idle.cancelled.one")
                : L("journal.idle.cancelled.many", running.count))
            return
        }
        let wasIdle = idleStop.idleSince != nil
        idleStop.arm(at: Date(), engine: engineState)
        guard !wasIdle, let deadline = idleStop.deadline else { return }
        note(L("journal.idle.scheduled", Int(idleStop.delay)))
        let wait = deadline.timeIntervalSinceNow
        idleStopTask?.cancel()
        idleStopTask = Task { [weak self] in
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
            guard !Task.isCancelled else { return }
            await self?.stopIdleEngine()
        }
    }

    /// Снимает отсчёт: контейнер снова работает (или Docker уже выключен).
    func cancelIdleStop(reason: String? = nil) {
        guard idleStop.idleSince != nil || idleStopTask != nil else { return }
        idleStop.cancel()
        idleStopTask?.cancel()
        idleStopTask = nil
        if let reason { note(reason) }
    }

    /// «Остановить сейчас»: окно простоя не дожидаемся — так решил человек.
    ///
    /// Тот же путь выключения, что по таймеру (`stopIdleEngine`): пауза гостя,
    /// снимок состояния, выход движка. Отличается только ожиданием — его нет.
    func stopIdleEngineNow() {
        guard idleStop.idleSince != nil || idleStopTask != nil else { return }
        note(L("journal.idle.stop.on.tap"))
        idleStopTask?.cancel()
        idleStopTask = nil
        Task { [weak self] in
            await self?.stopIdleEngine()
        }
    }

    /// Гасит Docker после паузы простоя.
    ///
    /// Снимок состояния снимается до выхода движка — тем же путём, что при уходе
    /// в фон: следующий подъём по требованию продолжит с этого места за секунды,
    /// а не будет грузить систему с нуля. Логику снимков это не меняет: та же
    /// `SnapshotSavePolicy` и та же съёмка.
    private func stopIdleEngine() async {
        idleStopTask = nil
        idleStop.cancel()
        guard engineState == .ready else { return }
        // Второй заход (таймер и «Остановить сейчас» совпали) не должен гасить
        // ту же машину дважды: снимок уже снимается первым.
        guard !isStoppingEngine else { return }
        // Таймер простоя не срабатывает, пока идёт активная операция (импорт,
        // скачивание, создание контейнера): в запуске #9 он выстрелил прямо во
        // время `docker load`. Перевзводим отсчёт через окно простоя.
        if hasActiveOperations {
            note(L("journal.idle.deferred.operation"))
            idleStop.cancel()
            await scheduleIdleStop()
            return
        }
        // Пока шла пауза, контейнер могли запустить снова.
        let running = (try? await host.containers())?.filter { $0.state.isRunning } ?? []
        guard running.isEmpty else {
            note(L("journal.idle.container.started"))
            return
        }
        isStoppingEngine = true
        defer { isStoppingEngine = false }
        note(L("journal.idle.stopping"))
        let backgroundTime = beginSnapshotBackgroundTask()
        // Пауза напрямую, а не `parkGuest`: тот снимает паузу, если экран «на
        // месте» (он писался для ухода в фон), а здесь приложение как раз
        // открыто. Снимок состояния снимается только со стоящей машины —
        // поэтому пауза идёт до съёмки, а не после.
        do {
            try await host.pause()
            engineState = .paused
            note(L("journal.idle.paused.before.snapshot"))
        } catch {
            note(L("journal.idle.pause.failed", error))
        }
        // Перед выключением — новый временный снимок с поводом «выключение»;
        // золотой и прошлые временные он не перезаписывает.
        await captureTemporarySnapshot(reason: .shutdown, backgroundTimeGranted: backgroundTime)
        endSnapshotBackgroundTask()
        try? await host.stop()
        clearBootAttempt()
        appendEngineLog()
        runLog.end(.idle)
        parkedInBackground = .none
        // Пробросы портов живут в QEMU: с выходом движка их нет.
        forwardedPorts.removeAll()
        engineState = .stopped
        dockerVersion = nil
        bootTicker = nil
        enginePhase = nil
        // Для следующего запуска диагноз считается по желаемым ресурсам: если
        // они менялись, причина холодного старта видна до нажатия.
        refreshSnapshotDiagnosis(snapshotLibrary)
        note(L("journal.docker.off.no.containers"))
    }

    /// Добавляет пользовательский сервис: проверяет ввод, сохраняет на диск.
    /// Ошибки проверки возвращаются текстом — форма показывает их под полем.
    @discardableResult
    func addCustomService(_ draft: ServiceDraft) throws -> CatalogService {
        let service = try draft.makeService(
            id: "custom-\(UUID().uuidString.prefix(8).lowercased())",
            taken: dockerNames()
        )
        customServices.append(service)
        if !CustomServiceStore.save(customServices) {
            customServices.removeLast()
            throw ServiceDraftError.couldNotSave(L("error.save.services"))
        }
        note(L("journal.service.added", service.resolvedDisplayName))
        return service
    }

    /// Docker-имена всех сервисов: новое имя проверяется только на их
    /// уникальность. Пользовательские имена могут совпадать — движок их не
    /// различает, это подпись на экране.
    private func dockerNames(excluding id: String? = nil) -> Set<String> {
        Set(allServices.filter { $0.id != id }.map(\.resolvedName))
    }

    // MARK: - Обмен настройками сервиса

    /// Файл настроек сервиса: то, что уходит в системный лист.
    ///
    /// Политика секретов — в ядре (`ConfigExporter`): значения переменных по
    /// умолчанию не выгружаются. Экран только переключает её и предупреждает.
    func configFile(for service: CatalogService, includeSecrets: Bool) -> ServiceConfigFile {
        ConfigExporter.file(
            for: service,
            includeSecrets: includeSecrets,
            appVersion: appVersion
        )
    }

    /// Записать файл настроек в каталог обмена и отдать ссылку для `ShareLink`.
    ///
    /// Свой временный каталог: чужие файлы (скриншоты, журналы) не смешиваются
    /// с нашими, и имя всегда одно и то же — повторный экспорт перезаписывает
    /// прошлый, а не плодит копии.
    func writeConfigFile(for service: CatalogService, includeSecrets: Bool) -> URL? {
        do {
            let file = configFile(for: service, includeSecrets: includeSecrets)
            let data = try file.data()
            let directory = FileManager.default.temporaryDirectory
                .appendingPathComponent("stead-share", isDirectory: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let url = directory.appendingPathComponent(file.suggestedFileName)
            try data.write(to: url, options: .atomic)
            return url
        } catch {
            note(L("config.export.failed", "\(error)"))
            return nil
        }
    }

    /// Разбор выбранного файла: состояние приложения не меняется.
    ///
    /// Файл приходит из «Файлов» по security-scoped ссылке — доступ берём и
    /// возвращаем сразу, чтобы чтение не зависело от того, где файл лежит.
    func readConfigFile(at url: URL) -> Result<ConfigImporter.Parsed, ServiceConfigError> {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else {
            return .failure(.malformedJSON(url.lastPathComponent))
        }
        return ConfigImporter.parse(data)
    }

    /// Сервис с тем же именем, что в файле: `nil` — конфликта нет.
    ///
    /// Сравниваем то, что видит человек: docker-имена всё равно выдаются заново.
    func configConflict(for file: ServiceConfigFile) -> CatalogService? {
        let name = file.service.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        return customServices.first {
            $0.resolvedDisplayName.compare(name, options: .caseInsensitive) == .orderedSame
        }
    }

    /// Имя для «сохранить оба»: `<имя> 2`, `<имя> 3` — занятые пропускаются.
    func freeDisplayName(for file: ServiceConfigFile) -> String {
        let base = file.service.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = base.isEmpty ? file.service.image : base
        let taken = Set(customServices.map { $0.resolvedDisplayName.lowercased() })
        var number = 2
        while true {
            let candidate = "\(stem) \(number)"
            if !taken.contains(candidate.lowercased()) { return candidate }
            number += 1
        }
    }

    /// Импорт файла настроек: создаёт или заменяет пользовательский сервис.
    ///
    /// Создание идёт тем же путём, что форма «свой сервис»
    /// (`ServiceDraft.makeService`): второго способа попасть в модель нет.
    /// Отказ на любом шаге возвращает отчёт и не меняет список сервисов.
    func importConfig(
        _ parsed: ConfigImporter.Parsed,
        conflict: ImportConflict
    ) -> ImportReport {
        let file = parsed.file
        let existing = configConflict(for: file)

        // Пропуск: ничего не меняется, но человек видит, что именно пропущено.
        if let existing, conflict == .skip {
            return ConfigImporter.report(
                for: file,
                service: existing,
                unknownFields: parsed.unknownFields,
                skipped: true
            )
        }

        // Замена сохраняет идентификаторы: контейнер, тома и ссылки остаются
        // привязаны к той же записи, меняется только рецепт.
        let replacing = existing != nil && conflict == .replace
        let id = replacing ? existing!.id : "custom-\(UUID().uuidString.prefix(8).lowercased())"
        let dockerName = replacing ? (existing?.dockerName ?? existing?.resolvedName) : nil

        var service: CatalogService
        switch ConfigImporter.service(
            from: file,
            id: id,
            taken: dockerNames(excluding: existing?.id),
            dockerName: dockerName
        ) {
        case .success(let value):
            service = value
        case .failure(let error):
            return ImportReport(rejected: [error.message])
        }

        if existing != nil, conflict == .rename {
            let name = freeDisplayName(for: file)
            guard let renamed = try? service.renamed(to: name) else {
                return ImportReport(rejected: [.text("config.error.name")])
            }
            service = renamed
        }

        let previous = customServices
        if let index = customServices.firstIndex(where: { $0.id == service.id }) {
            customServices[index] = service
        } else {
            customServices.append(service)
        }
        guard CustomServiceStore.save(customServices) else {
            customServices = previous
            return ImportReport(rejected: [LocalizedMessage("core.text.as.is", .text(L("error.save.services")))])
        }
        note(L("journal.service.imported", service.logLabel))
        return ConfigImporter.report(
            for: file,
            service: service,
            unknownFields: parsed.unknownFields
        )
    }


    /// Предупреждение о совпадении пользовательского имени — не ошибка.
    /// Показывается под полем, сохранять не мешает.
    func displayNameWarning(_ name: String, ignoringID: String?) -> String? {
        ContainerName.duplicateWarning(for: name, among: allServices, ignoringID: ignoringID)
    }

    /// Переименование сервиса: меняет **только** то имя, которое видит человек.
    ///
    /// Docker-имя остаётся прежним, поэтому движок не нужен: переименование
    /// работает при выключенном Docker и у запущенного контейнера, а список
    /// меняется сразу — второго источника правды больше нет. Возвращает
    /// предупреждение о совпадении имён (`nil` — совпадений нет).
    @discardableResult
    func renameService(id: String, to name: String) throws -> String? {
        guard let index = customServices.firstIndex(where: { $0.id == id }) else {
            // Поставляемый каталог — не наше дело: его записи не сохраняются.
            throw ServiceDraftError.couldNotSave(L("error.rename.builtin"))
        }
        let previous = customServices[index]
        let updated = try previous.renamed(to: name)
        customServices[index] = updated
        guard CustomServiceStore.save(customServices) else {
            customServices[index] = previous
            throw ServiceDraftError.couldNotSave(L("error.save.name"))
        }
        note(L("journal.service.renamed", updated.logLabel))
        return ContainerName.duplicateWarning(
            for: updated.resolvedDisplayName,
            among: allServices,
            ignoringID: updated.id
        )
    }

    /// Пользовательские имена, которые копия взять не может: с ними список
    /// выглядел бы двумя одинаковыми строками. Docker-имена при этом всё равно
    /// уникальны — их выдаёт `ContainerName.dockerName` при создании.
    private func takenDisplayNames(excluding service: CatalogService) -> Set<String> {
        Set(allServices.filter { $0.id != service.id }.map(\.resolvedDisplayName))
    }

    /// Предлагаемое имя клона: `<имя>-<id источника>-copy`.
    ///
    /// Токен — из id **источника**: видно, из какого контейнера сделана копия.
    /// Правила — в `CloneName` (ядро, покрыто тестами).
    func proposedCloneName(for service: CatalogService) -> String {
        CloneName.propose(
            root: service.resolvedDisplayName,
            sourceID: service.id,
            taken: takenDisplayNames(excluding: service)
        )
    }

    /// Клонирует сервис: тот же образ и настройки, но своё имя и свои порты.
    ///
    /// Имя выдаёт приложение (`proposedCloneName` — `<имя>-<id4>-copy`), шторки с
    /// предзаполненным именем больше нет: владелец просил клонировать сразу.
    /// Переименовать копию можно потом, в настройках, как любой контейнер.
    ///
    /// Порты сдвигаются на первый свободный: копия с тем же host-портом упадёт на
    /// «address already in use», и пользователь получит непонятную ошибку вместо
    /// второго контейнера. Правило то же, что у формы: ниже 1024 не выдаём.
    @discardableResult
    func cloneService(_ service: CatalogService) throws -> CatalogService {
        let name = proposedCloneName(for: service)
        let usedPorts = Set(
            allServices.flatMap { $0.ports.compactMap { try? PortMapping.parse($0) }.map { $0.hostPort } }
        ).union(containers.flatMap { $0.publicPorts })
        var ports: [String] = []
        var allocated = Set<Int>()
        for raw in service.ports {
            guard let mapping = try? PortMapping.parse(raw) else { continue }
            let preferred = min(mapping.hostPort + 1, PortPicker.validPorts.upperBound)
            let port = PortPicker.choose(
                preferred: preferred,
                containers: containers,
                extra: usedPorts.union(allocated)
            )
            allocated.insert(port)
            let proto = mapping.proto == .tcp ? "" : "/udp"
            ports.append("\(port):\(mapping.containerPort)\(proto)")
        }

        let draft = ServiceDraft(
            image: service.image,
            registry: service.registry ?? "",
            ports: ports,
            volumes: service.volumes,
            environment: service.environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" },
            memoryMB: service.memoryLimitMB,
            displayName: name,
            // Копия несёт параметры: иначе «клон с DNS» тихо терял бы DNS.
            options: service.options
        )
        let created = try addCustomService(draft)
        note(L("journal.service.cloned", service.resolvedDisplayName, name))
        return created
    }

    /// Проверяет, отвечает ли порт сервиса. Ссылка и статус «работает»
    /// появляются только после этого: контейнер может быть `running`, но сайт
    /// ещё не поднялся.
    private func probeReachability(serviceID: String, port: Int, attempts: Int = 30) async -> Bool {
        guard let url = URL(string: "http://127.0.0.1:\(port)/") else { return false }
        for _ in 0..<attempts {
            if Task.isCancelled { return false }
            var request = URLRequest(url: url)
            request.httpMethod = "HEAD"
            request.timeoutInterval = 3
            if (try? await URLSession.shared.data(for: request)) != nil {
                reachableServiceIDs.insert(serviceID)
                return true
            }
            try? await Task.sleep(for: .seconds(2))
        }
        return false
    }

    /// Подхватывает готовность уже запущенных контейнеров при обновлении списка.
    private func refreshReachability() {
        for card in cards where card.state?.isRunning == true {
            guard let port = card.hostPort, !reachableServiceIDs.contains(card.id),
                  !probingIDs.contains(card.id) else { continue }
            probingIDs.insert(card.id)
            let id = card.id
            Task { [weak self] in
                _ = await self?.probeReachability(serviceID: id, port: port, attempts: 3)
                self?.probingIDs.remove(id)
            }
        }
        reachableServiceIDs = reachableServiceIDs.filter { id in
            containers.contains { $0.labels["stead.service"] == id && $0.state.isRunning }
                || running.contains { $0.id == id }
        }
    }

    /// Сносит папки, которые приложение завело для сервиса само. Зовётся только
    /// при явном «сбросить данные»: иначе следующий запуск подхватил бы старые
    /// файлы из папки, которую `docker rm -v` не снял.
    private func removeAutomaticVolumes(of serviceID: String) async {
        let victims = volumes.filter { volume in
            let labels = volume.labels ?? [:]
            return labels[VolumeLabels.origin] == VolumeLabels.originAutomatic
                && labels[VolumeLabels.service] == serviceID
        }
        for volume in victims {
            try? await host.removeVolume(name: volume.name)
            note(L("journal.volume.removed.with.container", volume.name))
            markGuestChanged(.volumes)
        }
        let removed = Set(victims.map(\.name))
        volumes.removeAll { removed.contains($0.name) }
    }

    /// Сбрасывает данные контейнера: удаляет его вместе с томами. Сам сервис
    /// остаётся в списке — следующий запуск создаст контейнер с чистого листа.
    func resetData(for service: CatalogService) async {
        guard let id = containerID(for: service) else {
            record(L("journal.reset.nothing"), for: service.id)
            return
        }
        record(L("journal.reset.data"), for: service.id)
        try? await host.removeService(containerID: id, dropVolumes: true)
        // `docker rm -v` снимает только безымянные тома, а папки, заведённые для
        // `VOLUME` образа, названы. Без этого «сбросить данные» оставило бы их, и
        // следующий запуск подхватил бы старые файлы.
        await removeAutomaticVolumes(of: service.id)
        bindings[service.id] = nil
        saveBindings()
        running.removeAll { $0.id == service.id }
        await releaseForward(serviceID: service.id)
        forgetPort(service.id)
        removals.mark(id)
        saveCachedContainers()
        startFailures[service.id] = nil
        imageWaits.removeValue(forKey: service.id)
        await refreshEngineState()
    }

    /// Остаток прошлой попытки по снимку гостя: план лечения зависит от него.
    private func remnant(of service: CatalogService) -> ContainerRemnant {
        let id = containerID(for: service) ?? bindings[service.id]?.containerID
        // Остаток ищем не только по id привязки: контейнер мог остаться от
        // прошлой попытки, когда `create`/`start` не дошли до сохранения
        // привязки (409/таймаут), и тогда он живёт только под именем сервиса.
        let container = id.flatMap { id in containers.first { $0.id == id } }
            ?? containers.first {
                $0.displayName == service.resolvedName && $0.labels["stead.service"] == service.id
            }
        guard let container else { return .absent }
        switch container.state {
        case .running, .restarting, .paused:
            return .running
        case .removing:
            return .removing
        case .created, .exited, .dead:
            return .stopped
        }
    }

    /// «Пересоздать»: остаток сначала останавливается и убирается, затем
    /// создаётся новый контейнер с теми же образом, env, портами и томами.
    ///
    /// Конфиг берётся из записи сервиса (`ContainerConfig`), поэтому человеку
    /// не приходится вводить настройки заново. Тома не удаляются: пересоздание
    /// лечит контейнер, а не стирает данные. Идемпотентно: повторное нажатие —
    /// в том числе после частичного прохода — продолжает с того же места.
    func recreateService(_ service: CatalogService) async {
        guard !busyServiceIDs.contains(service.id), !recoveringServiceIDs.contains(service.id) else { return }
        recoveringServiceIDs.insert(service.id)
        defer { recoveringServiceIDs.remove(service.id) }
        // Свежий снимок: остаток мог исчезнуть, пока человек читал причину.
        await refreshEngineState()
        let config = ContainerConfig(service: service)
        let plan = StartRecovery.plan(for: .recreate, config: config, remnant: remnant(of: service))
        startFailures[service.id] = nil
        imageWaits.removeValue(forKey: service.id)
        serviceError = nil
        record(L("journal.container.recreated", plan.steps.map(\.rawValue).joined(separator: " → ")), for: service.id)
        note(L("journal.service.recreating", service.resolvedDisplayName))

        let boundID = containerID(for: service) ?? bindings[service.id]?.containerID
        let id = boundID.flatMap { id in containers.first { $0.id == id } }?.id
            ?? containers.first {
                $0.displayName == service.resolvedName && $0.labels["stead.service"] == service.id
            }?.id
            ?? boundID
        for step in plan.steps {
            guard step != .createContainer, let id else { break }
            servicePhases[service.id] = coreText(step.phase)
            switch step {
            case .stopRemnant:
                try? await host.stopOnly(containerID: id, graceSeconds: 3)
            case .removeRemnant:
                try? await host.removeService(containerID: id, dropVolumes: false)
            case .createContainer, .startExisting:
                break
            }
            record(L("journal.step.done", coreText(step.phase)), for: service.id)
        }
        bindings[service.id] = nil
        saveBindings()
        running.removeAll { $0.id == service.id }
        reachableServiceIDs.remove(service.id)
        stopSessions[service.id] = nil
        // Дальше — обычный запуск: он создаёт контейнер из той же записи
        // сервиса, поэтому конфиг совпадает с исходным.
        _ = await startService(service)
    }

    /// «Сбросить состояние»: убрать застрявшее состояние приложения и
    /// запустить снова, не удаляя контейнер.
    ///
    /// Застрявшим бывает разное: привязка к контейнеру, которого в госте уже
    /// нет, незаконченная остановка, повисшая на карточке фаза. Так же лечится
    /// причина «среда не отвечает»: после подъёма среды тот же запуск проходит.
    func resetServiceState(_ service: CatalogService) async {
        guard !busyServiceIDs.contains(service.id), !recoveringServiceIDs.contains(service.id) else { return }
        recoveringServiceIDs.insert(service.id)
        defer { recoveringServiceIDs.remove(service.id) }
        startFailures[service.id] = nil
        imageWaits.removeValue(forKey: service.id)
        serviceError = nil
        servicePhases[service.id] = nil
        stopSessions[service.id] = nil
        await refreshEngineState()
        // Привязка к контейнеру, которого в госте нет, — это и есть застрявшее
        // состояние: без неё запуск ищет остаток на пустом месте.
        if let binding = bindings[service.id],
           !containers.contains(where: { $0.id == binding.containerID }) {
            bindings[service.id] = nil
            saveBindings()
            record(L("journal.reset.container.missing", String(binding.containerID.prefix(12))), for: service.id)
        }
        let plan = StartRecovery.plan(
            for: .resetState,
            config: ContainerConfig(service: service),
            remnant: remnant(of: service)
        )
        servicePhases[service.id] = plan.steps.first.map { coreText($0.phase) }
        record(L("journal.reset.restarting"), for: service.id)
        note(L("journal.service.reset", service.resolvedDisplayName))
        _ = await startService(service)
    }

    /// Обновляет пользовательский сервис и возвращает сохранённую запись.
    ///
    /// Править можно только остановленный: конфигурация контейнера в docker
    /// неизменяема, для новых значений его пришлось бы пересоздавать — это уже
    /// не «правка», а другой запуск, и решать его должен пользователь. Поэтому
    /// запрет называет причину словами, а не просто гасит кнопку.
    ///
    /// Возврат записи нужен форме: подтверждение «Сохранено» называет имя,
    /// которое увидит человек (`displayName`, а у пустого — docker-имя).
    @discardableResult
    func updateCustomService(id: String, draft: ServiceDraft) throws -> CatalogService {
        guard let index = customServices.firstIndex(where: { $0.id == id }) else {
            throw ServiceDraftError.couldNotSave(L("error.service.not.found"))
        }
        let state = runtimeState(serviceID: id)
        guard state.allowsSettingsEdit else {
            throw ServiceDraftError.couldNotSave(
                L("error.container.running.stop.first", coreText(state.title))
            )
        }
        let previous = customServices[index]
        // Docker-имя не переписываем: оно выдано один раз. Форма правит только
        // пользовательское имя и прочие настройки.
        let updated = try draft.makeService(
            id: id,
            dockerName: previous.resolvedName,
            taken: dockerNames(excluding: id)
        )
        customServices[index] = updated
        guard CustomServiceStore.save(customServices) else {
            customServices[index] = previous
            throw ServiceDraftError.couldNotSave(L("error.save.services"))
        }
        markGuestChanged(.settings)
        note(L("journal.service.changed", updated.logLabel))
        return updated
    }

    /// Удаляет пользовательский сервис. Тома в госте остаются: удаляется только
    /// рецепт, а не данные.
    func deleteCustomService(id: String) {
        guard !readinessGate.isBlocked else {
            refuseOperationWhileSyncing()
            return
        }
        guard let service = customServices.first(where: { $0.id == id }) else { return }
        deleteService(service)
    }

    /// Удаление сервиса вместе с его контейнером — одна дорога для карточки
    /// списка и для «Выбрать несколько».
    ///
    /// Порядок важен:
    /// 1. незавершённые работы (запуск, загрузка, очередь пакетного запуска)
    ///    **отменяются** — иначе задача переживает сервис и создаёт контейнер
    ///    «вдогонку»: карточка «работает без сервиса», которую нельзя ни
    ///    остановить, ни удалить с первого раза;
    /// 2. контейнер запоминается до того, как сервис забыт;
    /// 3. сервис убирается из списка сразу — карточка исчезает на нажатии;
    /// 4. контейнер останавливается и удаляется в фоне; не вышло — сервис
    ///    возвращается с подписью «не удалось удалить: <причина>» и кнопкой
    ///    «Повторить» в диалоге.
    func deleteService(_ service: CatalogService) {
        cancelPendingWork(serviceID: service.id)
        // Контейнер мог пережить перезапуск приложения: тогда записи в
        // `running` нет, и искать надо по снимку гостя.
        let containerID = runningService(for: service)?.containerID
            ?? containerID(for: service)
            ?? containers.first { $0.labels["stead.service"] == service.id }?.id
        forgetService(service)
        guard let containerID else { return }
        Task { [weak self] in
            guard let self else { return }
            let removed = await self.removeContainer(
                id: containerID,
                title: service.resolvedDisplayName,
                serviceID: service.id,
                // Тома не трогаем: «удалить контейнер» не значит «стереть данные».
                dropVolumes: false
            )
            if !removed {
                // Вернуть запись сервиса: карточка с причиной честнее, чем
                // исчезнувший сервис при живом контейнере.
                self.restoreService(service)
            } else {
                self.servicePhases[service.id] = nil
            }
        }
    }

    /// Убирает запись сервиса из списков и с диска, не трогая контейнер.
    private func forgetService(_ service: CatalogService) {
        customServices.removeAll { $0.id == service.id }
        // Порт освобождается сразу и в файле: иначе после перезапуска приложения
        // удалённый сервис продолжает держать свой номер (`t_b2002cb4`).
        forgetPort(service.id)
        bindings[service.id] = nil
        running.removeAll { $0.id == service.id }
        reachableServiceIDs.remove(service.id)
        servicePhases[service.id] = nil
        startFailures[service.id] = nil
        imageWaits.removeValue(forKey: service.id)
        saveBindings()
        _ = CustomServiceStore.save(customServices)
        pruneGroups()
        note(L("journal.service.removed.list", service.resolvedDisplayName))
    }

    /// Возвращает запись сервиса, если контейнер удалить не удалось.
    private func restoreService(_ service: CatalogService) {
        guard !allServices.contains(where: { $0.id == service.id }) else { return }
        customServices.append(service)
        _ = CustomServiceStore.save(customServices)
        pruneGroups()
        note(L("journal.service.restored", service.resolvedDisplayName))
    }

    /// Отменяет всё незавершённое по сервису: запуск (в нём скачивание и
    /// распаковка), «скачать и запустить» из предложения и место в очереди
    /// пакетного запуска.
    ///
    /// Отмена, а не ожидание: задача жизненного цикла держала ссылку на
    /// контейнер и переживала удаление (`t_f41db789`, дефект 2).
    private func cancelPendingWork(serviceID: String) {
        startTasks[serviceID]?.cancel()
        startTasks[serviceID] = nil
        offerTasks[serviceID]?.cancel()
        offerTasks[serviceID] = nil
        if let queued = batchQueue.firstIndex(of: serviceID) {
            batchQueue.remove(at: queued)
            batchServices[serviceID] = nil
        }
        busyServiceIDs.remove(serviceID)
        servicePhases[serviceID] = nil
        // Кнопка запуска возвращается в покой без итоговой строки: сервиса
        // больше нет, показывать «Запуск отменён» некому.
        startOperations.clear(serviceID: serviceID)
        // Импорт, который ждал этот запуск: гасим сигнал и убираем из очереди,
        // чтобы `docker load` не шёл ради удалённого сервиса.
        for reference in importThenStart.filter({ $0.value == serviceID }).map(\.key) {
            if importRunningReference == reference {
                importCancelRequested.insert(reference)
                importTask?.cancel()
            }
            if let index = importQueue.firstIndex(of: reference) { importQueue.remove(at: index) }
            let key = ImageName.key(reference)
            pendingLayerFillRefs.removeAll { ImageName.key($0) == key }
            activeLayerFillController?.cancelPending(reference)
            importThenStart[reference] = nil
            if var job = importJobs[reference], job.canCancel {
                job.cancel(at: Date())
                importJobs[reference] = job
            }
        }
        for key in imageWaiters.filter({ $0.value == serviceID }).map(\.key) {
            imageWaiters[key] = nil
        }
        // Предложение скачать образ для этого сервиса больше не нужно.
        downloadOffers.removeAll { $0.serviceID == serviceID }
        // Загрузка, которая шла ради этого сервиса: останавливаем только если
        // образ не нужен остальным — образы общие.
        let remaining = allServices.filter { $0.id != serviceID }.map { $0.imageReference }
        let ownDownloads = downloads.records
            .filter { $0.serviceID == serviceID }
            .map(\.reference)
        for reference in ownDownloads where ContainerRemovalRules.shouldCancelDownload(
            reference: reference,
            remaining: remaining,
            wasManual: false
        ) {
            cancelDownload(reference, quiet: true)
        }
    }

    /// Убирает контейнеры сервисов, которых больше нет в списке.
    ///
    /// Нужно после удаления каталожного nginx: его контейнер `stead-nginx`
    /// остался в госте и держал порт. Трогаем только имена с префиксом `stead-`,
    /// остальное в госте — не наше.

    /// Подтягивает хвост лога Docker API (файл пишет `LoggingDockerTransport`).
    func refreshDockerLog() {
        dockerAPILog = LoggingDockerTransport.tail(lines: 60)
    }

    // MARK: - Группы

    /// Группа, в которой состоит сервис. nil — карточка в общем списке.
    func groupID(for serviceID: String) -> String? {
        groups.first { $0.memberIDs.contains(serviceID) }?.id
    }

    /// Создаёт группу из отмеченных сервисов; цвет — первый свободный.
    @discardableResult
    func createGroup(name: String, serviceIDs: [String]) throws -> ServiceGroup {
        let valid = try ServiceGroupRules.validateName(name, groups: groups)
        let group = ServiceGroup(
            id: "group-\(UUID().uuidString.prefix(8).lowercased())",
            name: valid,
            color: GroupColor.next(taken: groups.map { $0.color })
        )
        groups = try ServiceGroupRules.adding(serviceIDs, to: group.id, in: groups + [group])
        saveGroups()
        note(L("journal.group.created", valid, serviceIDs.count))
        return groups.first { $0.id == group.id } ?? group
    }

    func add(_ serviceIDs: [String], toGroup groupID: String) throws {
        groups = try ServiceGroupRules.adding(serviceIDs, to: groupID, in: groups)
        saveGroups()
    }

    func renameGroup(_ groupID: String, to name: String) throws {
        let valid = try ServiceGroupRules.validateName(name, groups: groups, ignoringID: groupID)
        guard let index = groups.firstIndex(where: { $0.id == groupID }) else {
            throw ServiceGroupError.groupNotFound
        }
        groups[index].name = valid
        saveGroups()
    }

    func setColor(_ color: GroupColor, forGroup groupID: String) {
        guard let index = groups.firstIndex(where: { $0.id == groupID }) else { return }
        groups[index].color = color
        saveGroups()
    }

    /// Удаляет группу: контейнеры и сервисы остаются как были.
    func deleteGroup(_ groupID: String) {
        guard let group = groups.first(where: { $0.id == groupID }) else { return }
        groups.removeAll { $0.id == groupID }
        saveGroups()
        note(L("journal.group.removed", group.name))
        // Сеть группы больше никому не нужна: убираем, если в ней никого нет.
        // Если контейнеры ещё живы, docker откажет — сеть доудалится позже.
        if group.sharesNetwork {
            Task { await dropGroupNetwork(group.id) }
        }
    }

    /// Включает или выключает общую сеть группы.
    ///
    /// Само переключение сети не создаёт контейнеров заново: контейнер получает
    /// сеть при следующем пересоздании — молча перезапускать работающие сервисы
    /// ради галочки нельзя. О чём и говорит строка в журнале.
    func setGroupNetwork(_ groupID: String, enabled: Bool) {
        guard let index = groups.firstIndex(where: { $0.id == groupID }) else { return }
        guard groups[index].sharesNetwork != enabled else { return }
        groups[index].sharesNetwork = enabled
        let group = groups[index]
        saveGroups()
        note(L("journal.group.network", group.name, enabled ? L("common.switched.on") : L("common.switched.off")))
        Task {
            if enabled {
                await ensureGroupNetwork(group.id)
            } else {
                await dropGroupNetwork(group.id)
            }
        }
    }

    /// Готовит сети всех групп, у которых включена общая сеть: при старте
    /// движка и после переключения. Идемпотентно.
    func prepareGroupNetworks() async {
        for group in groups where group.sharesNetwork {
            await ensureGroupNetwork(group.id)
        }
    }

    /// Создаёт сеть группы, если её нет. Отказ не валит запуск среды: контейнер
    /// получит обычную сеть, а карточка честно не обещает имён.
    private func ensureGroupNetwork(_ groupID: String) async {
        guard let group = groups.first(where: { $0.id == groupID }),
              let network = group.networkName else { return }
        do {
            try await host.prepareNetwork(name: network)
            note(L("journal.group.network.ready", group.name, network))
        } catch {
            note(L("journal.group.network.failed", group.name, Self.reason(for: error)))
        }
    }

    /// Убирает сеть группы, когда в ней не осталось участников.
    private func dropGroupNetwork(_ groupID: String) async {
        let network = GroupNetworkName.name(groupID: groupID)
        do {
            try await host.removeNetwork(name: network)
            note(L("journal.network.removed", network))
        } catch {
            // В сети ещё есть контейнеры: она уйдёт при следующей уборке.
            note(L("journal.network.busy", network, Self.reason(for: error)))
        }
    }

    /// Запускает всех остановленных участников группы.
    func startGroup(_ group: ServiceGroup) {
        let services = group.memberIDs.compactMap { id in allServices.first { $0.id == id } }
        startBatch(services)
    }

    private func saveGroups() {
        _ = ServiceGroupStore.save(groups)
    }

    /// Убирает из групп удалённые сервисы: счётчик не должен врать, а пустая
    /// группа остаётся — пользователь мог удалить все сервисы и добавить новые.
    private func pruneGroups() {
        let existing = Set(allServices.map { $0.id })
        let pruned = ServiceGroupRules.pruned(groups, existingServiceIDs: existing)
        guard pruned != groups else { return }
        groups = pruned
        saveGroups()
    }

    // MARK: - Пакетный запуск

    /// Не больше двух одновременных запусков: гостевая память по умолчанию
    /// 1 ГБ, контейнерам остаётся около 768 МБ, и пять параллельных стартов её
    /// переполняют и роняют демон.
    static let batchLimit = 2
    private var batchQueue: [String] = []
    private var batchServices: [String: CatalogService] = [:]
    private var batchRunning = 0

    /// Запускает набор сервисов через очередь: вся группа или «Запустить
    /// выбранное». Пропускаются только те, что уже работают или запускаются:
    /// остановленный сервис с сохранившимся контейнером запускается как обычно.
    func startBatch(_ services: [CatalogService]) {
        guard !readinessGate.isBlocked else {
            refuseOperationWhileSyncing()
            return
        }
        for service in services {
            guard !busyServiceIDs.contains(service.id),
                  !startOperations.isRunning(serviceID: service.id),
                  !hasLiveContainer(service.id),
                  !batchQueue.contains(service.id) else { continue }
            batchQueue.append(service.id)
            batchServices[service.id] = service
            servicePhases[service.id] = L("status.queued")
            // Участник очереди — тоже запуск: на его карточке та же кнопка
            // «Отменить», а нажатие убирает его из очереди.
            startOperations.begin(serviceID: service.id, stage: .queued, at: Date())
        }
        pumpBatch()
    }

    /// Контейнер сервиса жив прямо сейчас: очередь запуска не берёт занятый.
    private func hasLiveContainer(_ serviceID: String) -> Bool {
        isContainerLive(serviceID: serviceID)
            || stoppingServiceIDs.contains(serviceID)
    }

    private func pumpBatch() {
        while batchRunning < Self.batchLimit, !batchQueue.isEmpty {
            let id = batchQueue.removeFirst()
            guard let service = batchServices.removeValue(forKey: id) else { continue }
            batchRunning += 1
            servicePhases[service.id] = nil
            startOperations.advance(serviceID: service.id, to: engineState == .ready ? .starting : .engine)
            startTasks[service.id] = Task { [weak self] in
                guard let self else { return }
                let outcome = await self.startService(service)
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.completeStart(serviceID: service.id, outcome: outcome)
                    self.batchRunning = max(0, self.batchRunning - 1)
                    self.startTasks[service.id] = nil
                    self.pumpBatch()
                }
            }
        }
    }

    // MARK: - Логи

    /// Консоль гостя: то, как загружается ядро, initramfs, openrc и dockerd.
    /// Пишет сам QEMU в `console.log` рядом с образами.
    func guestConsoleTail(lines: Int = 200) -> [String] {
        Self.tail(
            of: GuestImage.guestDirectory()?.appendingPathComponent("console.log"),
            lines: lines,
            from: logCuts()["console"] ?? 0
        )
    }

    /// Собственный вывод QEMU (stderr движка), отдельно от консоли гостя.
    func engineLogTail(lines: Int = 100) -> [String] {
        Self.tail(of: engineLogURL, lines: lines, from: logCuts()["qemu"] ?? 0)
    }

    /// Хвост dockerd изнутри гостя: его пишет `stead-status` в консоль, поэтому
    /// отдельного файла нет — вытаскиваем строки про docker из консоли.
    func guestDockerLogTail(lines: Int = 120) -> [String] {
        guestConsoleTail(lines: 400).filter {
            $0.contains("level=") || $0.contains("dockerd") || $0.contains("containerd")
        }.suffix(lines).map { $0 }
    }

    /// Логи по идентификатору контейнера — для контейнеров без сервиса.
    func loadLogs(containerID: String, tail: Int = 200) async -> String {
        do {
            let text = try await host.logs(containerID: containerID, tail: tail)
            return text.isEmpty ? L("log.container.no.output") : text
        } catch {
            return Self.logsFailure(error)
        }
    }

    /// Снимок лога строками — для экрана, который за логом следит.
    ///
    /// `nil` — прочитать не удалось: следящий оставляет то, что уже показано,
    /// а не стирает экран из-за одного неудачного опроса.
    func containerLog(containerID: String, tail: Int = 300) async -> [String]? {
        guard let text = try? await host.logs(containerID: containerID, tail: tail) else {
            return nil
        }
        return text
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// Логи контейнера сервиса: stdout+stderr из Docker API.
    func loadServiceLogs(for service: CatalogService, tail: Int = 200) async -> String {
        var containerID = runningService(for: service)?.containerID ?? containerID(for: service)
        if containerID == nil, let fresh = try? await host.containers() {
            // Свежий снимок может отличаться от последнего: разбираем его по тем
            // же правилам, а не по совпадению образа.
            let owners = ContainerOwnership.resolve(
                services: allServices,
                containers: fresh,
                bindings: ContainerBindings.live(bindings.mapValues { $0.containerID }, containers: fresh)
            )
            containerID = owners.containerByService[service.id]
        }
        guard let containerID else {
            return L("log.container.not.found")
        }
        do {
            let text = try await host.logs(containerID: containerID, tail: tail)
            return text.isEmpty ? L("log.container.no.output") : text
        } catch {
            return Self.logsFailure(error)
        }
    }

    /// Текст неудачи на экране вывода контейнера: слова, без домена и `UserInfo`.
    ///
    /// Экран «ВЫВОД КОНТЕЙНЕРА» — тоже лицо приложения, а не «Подробности»: сырой
    /// `NSURLErrorDomain Code=-1005 … UserInfo=…` ему не место (P-02/P-26). Разбор
    /// тот же, что в алерте, поэтому текст совпадает с тем, что уже проверен на
    /// устройстве; сырой текст остаётся в журнале транспорта.
    static func logsFailure(_ error: Error) -> String {
        L("error.logs.failed") + reason(for: error)
    }

    /// Хвост файла, начиная с отметки «очищено» (смещение в байтах).
    ///
    /// Файлы логов пишет не приложение: консоль и stderr — QEMU, журнал
    /// запросов — транспорт. Обрезать их на ходу нельзя (у писателя остаётся
    /// свой offset, и файл поедет дырками), поэтому «очистка» — это отметка
    /// смещения: в интерфейсе остаются только строки после неё.
    private static func tail(of url: URL?, lines: Int, from offset: UInt64 = 0) -> [String] {
        guard let url, let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd() else { return [] }
        let start = min(offset, size)
        let window: UInt64 = 128 * 1024
        let readStart = size > window ? max(start, size - window) : start
        try? handle.seek(toOffset: readStart)
        guard let data = try? handle.readToEnd(),
              let text = String(data: data, encoding: .utf8) else { return [] }
        return text
            .replacingOccurrences(of: "\r", with: "")
            .replacingOccurrences(of: "\u{0}", with: "")
            .split(separator: "\n")
            .map(String.init)
            .filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .suffix(lines)
            .map { $0 }
    }

    /// Отметки «очищено» по файлам логов: консоль, stderr QEMU, журнал API.
    private func logCuts() -> [String: UInt64] {
        guard let url = Self.logCutsURL,
              let data = try? Data(contentsOf: url),
              let cuts = try? JSONDecoder().decode([String: UInt64].self, from: data) else { return [:] }
        return cuts
    }

    private static var logCutsURL: URL? {
        GuestImage.guestDirectory()?.appendingPathComponent("logs.cut.json")
    }

    /// «Очистить все логи»: удаляет журналы всех запусков движка.
    ///
    /// Трогает только файлы журналов: образы среды (`guest.img`,
    /// `docker-data.img`), контейнеры, образы и тома живут в гостевой файловой
    /// системе, а настройки — в своих файлах; их этот вызов не касается.
    func clearAllLogs() {
        runLog.clearAll()
        dockerAPILog = []
        // Отметки «очищено» по файлам QEMU больше не нужны: журналы запусков
        // удалены целиком, а новые файлы начнутся с нуля.
        if let url = Self.logCutsURL { try? FileManager.default.removeItem(at: url) }
        guestLog.notice("\(L("journal.runs.cleared"), privacy: .public)")
    }

    /// Один факт для диагностики: последняя ошибка текущего запуска одной
    /// строкой. `nil` — ошибок не было.
    var lastErrorLine: String? {
        guard let id = runLog.currentRunID ?? runLog.runs.first?.id else { return nil }
        return runLog.tail(of: id, limit: 200)
            .last(where: LogFilter.isError)
            .map(RunLogLine.text(of:))
    }

    /// Сколько идёт текущий запуск движка. `nil` — движок не поднимали.
    var currentRunUptime: TimeInterval? {
        guard let id = runLog.currentRunID, let run = runLog.run(id: id) else { return nil }
        return run.duration()
    }

    /// Свободное место там, где лежит образ среды: по нему решают, влезет ли
    /// ещё один образ. Внутри гостя места не спросить без ответа демона.
    func imageFreeSpace() -> (free: Int64, total: Int64)? {
        guard let directory = GuestImage.guestDirectory(),
              let values = try? directory.resourceValues(forKeys: [
                .volumeAvailableCapacityForImportantUsageKey,
                .volumeTotalCapacityKey
              ]),
              let free = values.volumeAvailableCapacityForImportantUsage,
              let total = values.volumeTotalCapacity else { return nil }
        return (Int64(free), Int64(total))
    }

    /// Собирает цифры о том, что реально лежит в бандле и на диске,
    /// и проверяет декодер на первых мегабайтах образа.
    ///
    /// Проба декодера читает мегабайты: на главном потоке это заметный
    /// простой интерфейса в первые секунды после запуска.
    func runDiagnostics() async {
        let lines = await Task.detached(priority: .utility) { Self.collectDiagnostics() }.value
        // Восстановление после закрытия — первым делом: это то, на что
        // смотрит владелец, когда «среда загружается заново».
        diagnostics = snapshotDiagnosticLines + lines
        for line in diagnostics { guestLog.notice("\(line, privacy: .public)") }
    }

    private nonisolated static func collectDiagnostics() -> [String] {
        var lines: [String] = []
        lines.append(L("diag.bundle.header"))
        for name in [GuestImage.kernelAsset, GuestImage.compressedAsset,
                     GuestImage.dataStreamAsset, GuestImage.dataMapAsset] {
            if let url = Bundle.main.url(forResource: name, withExtension: nil) {
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                lines.append(L("diag.entry", name, size / 1_000_000))
            } else {
                lines.append(L("diag.missing", name))
            }
        }

        lines.append(L("diag.decoder.header"))
        if let url = Bundle.main.url(forResource: GuestImage.compressedAsset, withExtension: nil) {
            do {
                let reader = try InflateReader(url: url)
                var produced = 0
                for _ in 0..<4 {
                    guard let piece = try reader.read(upTo: 1 << 20) else { break }
                    produced += piece.count
                }
                reader.close()
                lines.append(L("diag.stream.first.bytes", produced))
            } catch {
                lines.append(L("journal.error", error))
            }
        } else {
            lines.append(L("diag.skipped.no.image"))
        }

        if let log = GuestImage.guestDirectory()?.appendingPathComponent("qemu.log"),
           !FileTail.lines(of: log, lines: 6).isEmpty {
            lines.append("— qemu.log —")
            lines.append(contentsOf: FileTail.lines(of: log, lines: 6))
        }

        lines.append(L("diag.docker.dir.header"))
        lines.append(contentsOf: GuestImage.describeContents())
        return lines
    }

    /// Можно ли явно сбросить диск контейнеров: только при выключенном движке
    /// и когда не идёт распаковка среды.
    var canResetContainers: Bool {
        engineState == .stopped && !isPreparingGuest
    }

    /// Docker-тома, которые исчезнут вместе с `docker-data.img`: из текущего
    /// списка томов Docker и из записей об автоматически созданных томах.
    var resetContainersVolumes: [String] {
        var names = Set(volumes.map(\.name))
        for records in adoptedVolumeRecords.values {
            for record in records { names.insert(record.dockerName) }
        }
        return names.sorted()
    }

    /// Предупреждение перед сбросом: какие тома Docker будут потеряны.
    var resetContainersWarning: String {
        let names = resetContainersVolumes
        if names.isEmpty { return L("containers.disk.reset.message.none") }
        return L("containers.disk.reset.message", names.joined(separator: ", "))
    }

    /// Явная команда «Сбросить контейнеры» (этап 1 immutable-vm): удаляет
    /// только `docker-data.img` при остановленном движке. Определения сервисов,
    /// `bindings.json`, `ports.json`, `adopted-volumes.json`, образы на iPhone
    /// и папки `Store/volumes` не трогаются; устаревшие привязки игнорируются.
    func resetContainers() async {
        guard engineState == .stopped else {
            containerResetStatus = L("containers.disk.reset.running")
            return
        }
        guard let directory = GuestImage.guestDirectory() else {
            containerResetStatus = L("containers.disk.reset.running")
            return
        }
        do {
            let removed = try GuestDisk.resetDataDisk(
                in: directory,
                confirmed: true,
                engineStopped: true
            )
            containers = []
            running.removeAll()
            volumes.removeAll()
            staleBindingsNoted.removeAll()
            saveCachedContainers()
            containerResetStatus = L(
                removed ? "containers.disk.reset.done" : "containers.disk.reset.done.empty"
            )
            note(L("journal.containers.reset.done"))
        } catch {
            let reason = LocalizedMessage.of(error).logText
            containerResetStatus = L("journal.containers.reset.failed", reason)
            note(L("journal.containers.reset.failed", reason))
        }
    }

    /// Сброс распакованного: снимает только `guest.img` и `image.stamp`, чтобы
    /// распаковка прошла заново.
    ///
    /// Каталог среды целиком удалять нельзя: рядом лежит `docker-data.img` —
    /// 64 ГиБ контейнеров, образов и томов. Так их и потеряли 13.12.2026.
    /// Правило и защита по имени — в `GuestDisk.resetUnpacked`, там же тесты.
    func resetGuest() {
        guard let directory = GuestImage.guestDirectory() else { return }
        let removed = GuestDisk.resetUnpacked(in: directory)
        guestStatus = removed.isEmpty ? L("guest.status.nothing.to.reset") : L("guest.status.reset")
        guestLog.notice(
            "\(L("journal.guest.reset", removed.joined(separator: ", ")), privacy: .public)"
        )
        Task { await runDiagnostics() }
    }

    /// Разворачивает гостевой образ в Application Support и сообщает,
    /// сколько это заняло. Полезно и без движка: проверяет, что артефакты
    /// в бандле целы и что распаковка укладывается во время и место.
    ///
    /// Распаковка идёт вне главного потока: это минуты работы с диском, и на
    /// главном потоке она держала бы интерфейс — вкладки не переключались бы,
    /// а iOS убивал бы приложение за неотрисованный кадр.
    func prepareGuest() async {
        guard !isPreparingGuest else { return }
        isPreparingGuest = true
        guestStatus = L("guest.status.preparing")
        guestLog.notice("\(L("journal.prepare.started"), privacy: .public)")
        let started = Date()
        let status = await Task.detached(priority: .userInitiated) { () -> String in
            do {
                _ = try GuestImage.kernelURL()
                let system = try GuestImage.diskURL()
                let data = try GuestImage.dataDiskURL()
                let systemMB = Double((try? FileManager.default.attributesOfItem(atPath: system.path)[.size] as? NSNumber)??.int64Value ?? 0) / 1_000_000
                let dataMB = Double((try? data.resourceValues(forKeys: [.fileAllocatedSizeKey]).fileAllocatedSize) ?? 0) / 1_000_000
                let seconds = Date().timeIntervalSince(started)
                return L(
                    "guest.prepare.ready",
                    String(format: "%.1f", seconds),
                    String(format: "%.0f", systemMB),
                    String(format: "%.0f", dataMB)
                )
            } catch {
                return "\(error)"
            }
        }.value
        guestStatus = status
        guestLog.notice("Docker: \(status, privacy: .public)")
        isPreparingGuest = false
    }

    func stop() async {
        cancelIdleStop()
        stopDockerWait()
        deferredPark = nil
        criticalSections.forceEnd(.engineStart)
        criticalSections.forceEnd(.imageImport)
        criticalSections.forceEnd(.imageDownload)
        criticalSections.forceEnd(.snapshotSave)
        try? await host.stop()
        clearBootAttempt()
        // Что QEMU успел сказать перед выходом — в журнал этого запуска, пока
        // файл ещё не переписан следующим.
        appendEngineLog()
        runLog.end(.manual)
        parkedInBackground = .none
        engineState = .stopped
        runningResources = nil
        // Среды больше нет — и фактов о её готовности тоже.
        readiness.forget()
        daemonHealth.forget()
        dockerVersion = nil
        bootTicker = nil
        // Ручная остановка закрывает шлюз: интерфейс не должен остаться в
        // «Получаю состояние…» после того, как среды уже нет.
        readinessGate.finish()
        // Среды больше нет: диагноз снимка пересчитываем по желаемым ресурсам,
        // чтобы причина холодного старта была видна до нажатия.
        refreshSnapshotDiagnosis(snapshotLibrary)
    }
}

extension DeviceProfile {
    static var current: DeviceProfile {
        let memory = ProcessInfo.processInfo.physicalMemory
        let version = Int(ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
        return DeviceProfile(
            totalRAMBytes: Int64(memory),
            osMajorVersion: version,
            modelIdentifier: "unknown",
            // os_proc_available_memory() + занятое приложением: это предел до
            // jetsam, из которого считается допустимая RAM гостя.
            appMemoryLimitBytes: GuestLoad.appMemoryLimitBytes()
        )
    }
}