// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import Observation
import os
import SteadCore
#if canImport(UIKit)
import UIKit
#endif

/// os.Logger, а не NSLog: при запуске через `developer dvt launch` NSLog пишет
/// в stderr и в syslog не попадает — по логам видно только системные фреймворки.
private let guestLog = Logger(subsystem: "dev.stead.app", category: "guest")

/// App-level state: what the screen shows and what the engine is doing.
///
/// The engine itself is provided by the platform layer (QEMU inside the app).
/// This type talks to it through ``EngineHosting`` so the UI compiles and runs
/// against a stub in previews and tests.
@MainActor
@Observable
final class AppModel {
    var engineState: EngineState = .stopped
    var catalog: Catalog = Catalog(services: [])
    /// Сервисы, добавленные пользователем: хранятся на диске, переживают
    /// перезапуск и запускаются тем же путём, что и каталожные.
    var customServices: [CatalogService] = []
    /// Группы контейнеров: имя, цвет и состав. Хранятся на диске рядом с
    /// пользовательскими сервисами и переживают перезапуск.
    var groups: [ServiceGroup] = []
    /// Состояние подготовки гостевой среды (распаковка образа).
    var guestStatus: String = "не подготовлена"
    var isPreparingGuest = false
    /// Строки экрана диагностики: ресурсы бандла, проба декодера, файлы среды.
    var diagnostics: [String] = []
    /// Хвост лога Docker API: что приложение отправило демону и что он ответил.
    var dockerAPILog: [String] = []
    /// Ход запуска текущего захода: то же, что пишется в журнал запуска, но в
    /// памяти — для строк на главном экране. Файл журнала — источник правды для
    /// экрана «Логи»: он переживает и уход в фон, и убийство приложения.
    var launchLog: [String] = []
    /// Журналы запусков движка: файл на запуск, номера по возрастанию.
    /// Каталог — рядом с образами среды, поэтому `resetGuest` их не касается, а
    /// кнопка «Очистить все логи» не касается образов.
    let runLog: RunLogStore
    /// Когда демон последний раз ответил: по этому числу на диагностике видно,
    /// «молчит давно» или «молчит только что».
    private(set) var dockerLastOKAt: Date?
    private var launchStarted = false
    var loadError: String?
    var budget: SectionBudget
    var device: DeviceProfile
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
    /// Был ли прошлый запуск. На первом запуске после установки сообщение
    /// «восстановление недоступно» — шум: восстанавливать было нечего.
    private(set) var hadPreviousRun = false
    /// Открытые страницы сервисов: живут дольше окна просмотра.
    let browser = BrowserSessionStore()
    /// Среда приостановлена системой: приложение побывало в фоне, и запрос к
    /// демону ещё не подтвердил, что он жив. Пока это так, карточки не пишут
    /// «работает» — приложение этого не знает.
    private(set) var isSuspended = false

    /// Приложение сейчас на экране. Нужен паузе: она уходит в QMP отдельной
    /// задачей, и за это время пользователь может вернуться. Тогда паузу
    /// снимаем сразу, иначе гость останется стоять при живом экране.
    private var isOnScreen = true

    init(host: EngineHosting = QEMUEngineHost(), device: DeviceProfile = .current) {
        self.host = host
        self.device = device
        // Гостевая память: dockerd с containerd под эмуляцией съедает
        // несколько сотен мегабайт, на 512 МБ демон стартует крайне медленно и
        // упирается в OOM. 1 ГБ — проверенный минимум; больше выставляет
        // пользователь на экране ресурсов.
        self.budget = SectionBudget(guestMemoryMB: 1024)
        let logsDirectory = (GuestImage.guestDirectory() ?? FileManager.default.temporaryDirectory)
            .appendingPathComponent("logs", isDirectory: true)
        self.runLog = RunLogStore(directory: logsDirectory)
        self.containerStore = Self.makeContainerStore()
        self.customServices = CustomServiceStore.load()
        self.groups = ServiceGroupStore.load()
        // Хранилище на телефоне: каталоги, чистка недокачанных хвостов и список
        // образов, скачанных без движка.
        ImageStore.prepare()
        loadCachedImages()
        loadCachedContainers()
        reloadStoredVolumes()
        loadContainerRecords()
        loadPorts()
        loadBindings()
        // Прошлый процесс мог оставить запуск открытым (приложение убили, среду
        // не остановив): закрываем причиной, иначе список вечно показывает
        // «текущий» запуск, которого уже нет.
        runLog.closeAbandoned()
        // Прошлые запуски есть — значит, этот запуск мог быть восстановлением
        // из состояния, и причина холодного старта должна быть видна.
        hadPreviousRun = !runLog.runs.isEmpty
    }

    /// Все сервисы, которые показывает список: поставляемый каталог плюс
    /// добавленные пользователем.
    var allServices: [CatalogService] { catalog.services + customServices }

    func loadCatalog() {
        do {
            catalog = try Catalog.bundled()
            loadError = nil
            pruneGroups()
        } catch {
            loadError = "\(error)"
        }
    }

    /// Весь путь запуска без нажатий: каталог, распаковка среды, движок.
    /// Каждый шаг попадает в `launchLog`, поэтому результат виден на экране,
    /// а не только в syslog.
    func startIfNeeded() async {
        guard !launchStarted else { return }
        launchStarted = true
        loadCatalog()
        note("каталог: \(catalog.services.count) контейнер(ов)")

        if GuestImage.isPrepared() {
            note("Docker: образ уже распакован")
        } else {
            note("Docker: распаковка…")
            await prepareGuest()
        }
        note("Docker: \(guestStatus)")

        guard device.isSupported else {
            engineState = .failed
            note("Docker: устройство не поддерживается")
            return
        }

        // Восстановимся ли — считаем до журнала прошлого запуска: от этого
        // зависит, ждать ли 8 секунд ради читаемости лога. Требование владельца
        // «до готовности ≤10 с» эта пауза съела бы почти целиком.
        let restoreAhead = restoreReadyForNextStart

        // Движок падал через exit(), поэтому лог прошлого запуска показываем
        // до попытки старта: иначе узнать причину неоткуда.
        if let log = engineLogURL, fileSize(log) > 0 {
            note("Docker: прошлый запуск оставил свой журнал")
            appendEngineLog()
            // Разбор хвоста прошлого запуска: знакомый фатальный отказ значит,
            // что в тех же условиях новый запуск даст тот же `exit()` — и
            // приложение исчезнет снова, не показав ни строки. Честнее сказать
            // причину сразу после открытия и дать кнопку перезапуска.
            if let failure = EngineLogScan.firstFailure(in: QEMUEngineHost.engineLogTail(lines: 60)) {
                note("отказ прошлого запуска опознан по журналу Docker")
                bootFailed(failure)
                return
            }
            if engineRestartNote == nil {
                if restoreAhead {
                    // Это журнал запуска, который сохранил состояние, а не
                    // улика отказа: новый движок допишет его сам.
                    note("Docker: журнал прошлого запуска не удаляю — следующий старт продолжается с сохранённого места")
                } else {
                    // Даём время прочитать лог на экране, затем пробуем снова.
                    try? await Task.sleep(nanoseconds: 8_000_000_000)
                    try? FileManager.default.removeItem(at: log)
                    note("Docker: повторная попытка")
                }
            } else {
                // Автоматический перезапуск: это не лог упавшего движка, а
                // журнал застрявшего — файл открыт им на запись, и в нём
                // единственный след того, почему QMP перестал отвечать.
                // Удаление стёрло бы ровно то, ради чего он нужен.
                note("Docker: журнал сохраняю — в нём причина отказа QMP")
            }
        }

        // Проверки до запуска. QEMU при плохом образе вызывает `exit()` и уносит
        // с собой приложение: единственное место, где отказ ещё объясним
        // словами, — здесь, до старта движка.
        if let failure = preflightFailure() {
            note("проверка перед запуском не пройдена")
            bootFailed(failure)
            return
        }

        engineState = .preparing
        bootFailure = nil
        // Новый подъём — новый счётчик: накопленное время прошлой попытки к
        // нему отношения не имеет.
        bootTicker = nil
        bootStage = 0
        // Настоящий подъём: прогресс показывается сразу, паузы возврата здесь нет.
        showBootProgressNow()
        // Восстановление вместо загрузки: снимок состояния снимается при уходе
        // в фон, поэтому следующий процесс продолжает работу, а не грузит
        // систему с нуля девяносто секунд.
        let stateURL = prepareRestoreSource()
        // Каждый подъём движка — новый номер запуска и новый файл журнала.
        beginRun()
        note("Docker: запуск…")
        do {
            try await host.start(budget: budget, restoreFrom: stateURL)
            bootStage = 1
            // Пока среда распаковывалась, приложение могли свернуть. Тогда
            // гостя сразу ставим на паузу: иначе он жжёт CPU в фоне.
            if isSuspended {
                try? await host.pause()
                parkedInBackground = .paused
                engineState = .paused
                note("Docker: приостановлен — приложение в фоне")
                return
            }
            // Гость загружен, но `dockerd` ещё стартует. «Готова» до ответа
            // демона — ложь: в прогоне так набегало 112 секунд из 127, и
            // «Запустить» было доступно при неготовой среде.
            engineState = .booting
            bootStage = 2
            note("Docker: загружен, жду демон")
            waitForDocker()
        } catch {
            // Отказ движка — не текст исключения на экране, а причина с
            // классификацией: у неё есть «что случилось» и «что делать».
            if let stateURL {
                // Восстановление не поднялось: файл состояния непригоден.
                // Оставлять его нельзя — следующий старт упал бы так же, и
                // приложение застряло бы на «Среда не запустилась».
                let reason = "\(error)"
                SnapshotStore(directory: stateURL.deletingLastPathComponent()).discard()
                snapshotDiagnosis = SnapshotDiagnosis(
                    restoreBlockers: [.engineRefused(reason)],
                    saveBlockers: snapshotDiagnosis?.saveBlockers ?? []
                )
                note(SnapshotJournal.restoreRefused(.engineRefused(reason)))
            }
            bootFailed(BootFailure(kind: .engineExited(code: nil, signal: nil), detail: "\(error)"))
        }
    }

    /// Отказ запуска движка как причина с советом.
    ///
    /// Шов отказывает словами, когда библиотеку QEMU не удалось выгрузить из
    /// памяти: второй `qemu_init` в том же образе зовёт `abort()` («ran out of
    /// space in drive_config_groups»), и это не «попробуйте ещё раз», а
    /// «нужно новое приложение». Всё остальное — движок не запустился.
    private func startFailure(_ error: Error) -> BootFailure {
        if let hostError = error as? QEMUEngineHost.HostError,
           case .restartBlocked(let detail) = hostError {
            return BootFailure(kind: .restartBlocked(detail), detail: detail)
        }
        return BootFailure(kind: .engineExited(code: nil, signal: nil), detail: "\(error)")
    }

    /// Повторный прогон запуска после ошибки.
    ///
    /// - Parameter resetAutomaticBudget: ручной запуск («Перезапустить движок»)
    ///   снова даёт одну автоматическую попытку; автоматический перезапуск
    ///   бюджета не возвращает — иначе получился бы цикл.
    func restart(resetAutomaticBudget: Bool = true) async {
        if resetAutomaticBudget {
            automaticRestarts = 0
            engineRestartNote = nil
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
        let liveness = await host.engineLiveness()
        switch EngineRestart.plan(alive: liveness.alive) {
        case .resetGuest:
            // Движок жив: гость перезагружается на месте (`system_reset`), без
            // нового `qemu_init` — QEMU его в том же образе библиотеки не
            // переживает (abort на drive_config_groups, крэши 13.12).
            bootFailure = nil
            bootTicker = nil
            do {
                try await host.reset()
                // Гость мог стоять на паузе после отказа: снимаем её, иначе
                // перезагрузка начнётся и сразу замрёт.
                try? await host.resume()
                note(EngineRestart.journalLine(for: .resetGuest))
                engineRestartNote = nil
                dockerVersion = nil
                engineState = .booting
                bootStage = 2
                beginRun("перезапуск Docker")
                waitForDocker()
                return
            } catch {
                note("перезапуск: сброс гостя не удался — \(error)")
            }
        case .coldStart:
            break
        }
        // Движка нет (умер или не запускался): холодный запуск. Остановка здесь
        // не формальность — она выгружает библиотеку QEMU, а свежий образ
        // (запасной файл из бандла) и есть условие повторного `qemu_init`.
        // Не удалось ни выгрузить, ни взять запасной — `host.start` откажет
        // словами (`BootFailure.restartBlocked`), а не позовёт abort().
        note(EngineRestart.journalLine(for: .coldStart))
        do {
            try await host.stop()
        } catch {
            // Движок не вышел за предел остановки: запустить новый в этом же
            // процессе нельзя (порты монитора и hostfwd), и `startIfNeeded`
            // честно откажет словами из `EngineStop.refusal`.
            note("Docker: не остановился — \(error)")
        }
        parkedInBackground = .none
        launchStarted = false
        engineState = .stopped
        bootFailure = nil
        bootTicker = nil
        dockerVersion = nil
        // Автоматический перезапуск не стирает экранный журнал: строки «почему
        // QMP не ответил» — то, ради чего человек смотрит «Диагностику».
        if resetAutomaticBudget { launchLog.removeAll() }
        await startIfNeeded()
    }

    /// Порт, который QEMU пробрасывает на Docker API гостя.
    private let dockerPort = 23750

    /// Секундомеры подъёма: пока идёт ожидание демона, здесь опорные метки.
    ///
    /// Цифра на экране считается от них («сейчас − метка») и обновляется своим
    /// таймером во вью. Опрос демона лишь сдвигает метки, а идёт он раз в 3 с:
    /// раньше подпись тикала ровно с его частотой — секундомер шёл рывками
    /// (дефект 13.12).
    private(set) var bootTicker: BootTicker?
    // MARK: - Состояние машины: снимок вместо загрузки с нуля

    /// Строка на экран ровно в том виде, который просил владелец:
    /// «Восстановление недоступно: <причина>». `nil` — восстановление возможно.
    var snapshotNotice: String? {
        guard let diagnosis = snapshotDiagnosis, !diagnosis.isRestorable else { return nil }
        return diagnosis.notice
    }

    /// Показывать ли причину на главном экране.
    ///
    /// Только когда прошлый запуск был: закрыл и открыл — единственный случай,
    /// когда человек ждёт восстановления. На первом запуске после установки
    /// восстанавливать было нечего, и баннер был бы шумом.
    var showsSnapshotNotice: Bool {
        hadPreviousRun && snapshotNotice != nil
            && (engineState == .ready || engineState == .paused)
    }

    /// Технические причины — для «Подробностей»: формат, файл, байты.
    var snapshotDetails: String? {
        guard let diagnosis = snapshotDiagnosis, !diagnosis.isRestorable else { return nil }
        var lines = diagnosis.restoreBlockers.map(\.technical)
        lines += diagnosis.saveBlockers.map { "сохранение: \($0.technical)" }
        return lines.joined(separator: "\n")
    }

    /// Строки для экрана «Диагностика»: причина видна без открытия журнала
    /// запусков — в том числе после того, как приложение перезапустили.
    var snapshotDiagnosticLines: [String] {
        guard let diagnosis = snapshotDiagnosis else { return [] }
        var lines = ["— восстановление после закрытия —"]
        if diagnosis.isRestorable {
            lines.append("возможно: файл состояния на месте")
        } else {
            for blocker in diagnosis.restoreBlockers {
                lines.append("отказ: \(blocker.technical)")
            }
        }
        for blocker in diagnosis.saveBlockers {
            lines.append("сохранение: \(blocker.technical)")
        }
        return lines
    }

    /// Файлы состояния: пара «состояние + отпечаток» рядом с образами среды.
    private var snapshotStore: SnapshotStore? {
        guard let directory = GuestImage.guestDirectory() else { return nil }
        return SnapshotStore(directory: directory)
    }

    /// Отпечаток сборки, движка и гостевого образа: по нему решается, можно ли
    /// продолжать снимок или изменилось то, с чем он снят.
    private var currentFingerprint: RuntimeFingerprint {
        RuntimeFingerprint(
            appVersion: (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? "0",
            qemuVersion: QEMUEngineHost.engineVersion,
            guestImageDigest: GuestImage.bundleStamp()
        )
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
    /// Холодный старт без причины — то, на что жаловался владелец: «система
    /// молча уходит в холодный старт». Поэтому здесь нет ветки, которая просто
    /// `return nil`: любое решение получает строку `boot.cold` со причиной, а
    /// причина сохранения (`snapshot.save`) называет формат дисков и место.
    ///
    /// Несовместимый снимок — это **один** холодный старт со словами «состояние
    /// несовместимо»: тихий сброс выглядел бы как потеря данных, а повторные
    /// попытки восстановления — как бесконечный цикл.
    private func prepareRestoreSource() -> URL? {
        restoreStartedAt = nil
        restoredFromSnapshot = false
        guard let store = snapshotStore else {
            note(SnapshotJournal.saveSkipped("каталог среды недоступен"))
            return nil
        }
        let diagnosis = makeDiagnosis(store: store)
        snapshotDiagnosis = diagnosis
        // Причины сохранения называются всегда: «почему состояние не
        // снимается» — не догадка владельца, а строка журнала.
        for blocker in diagnosis.saveBlockers {
            note(SnapshotJournal.saveRefused(blocker))
        }
        guard let primary = diagnosis.primary else {
            restoreStartedAt = Date()
            restoredFromSnapshot = true
            note(SnapshotJournal.restored(file: SnapshotFiles.stateName))
            return store.stateURL
        }
        note(SnapshotJournal.coldBoot(primary))
        note(SnapshotJournal.restoreRefused(primary))
        // Несовместимый снимок — единственный случай, когда файлы удаляются:
        // иначе следующая попытка упадёт так же.
        if case .stale(let reason) = primary {
            store.discard()
            note(RunRecord.restoreDiscarded(reason: reason.description).line)
            toast = SnapshotPolicy.incompatibleMessage
        }
        return nil
    }

    /// Восстановимся ли на следующем старте — по фактам, без запуска движка.
    private var restoreReadyForNextStart: Bool {
        guard let store = snapshotStore else { return false }
        return makeDiagnosis(store: store).isRestorable
    }

    /// Одна проверка «восстановиться можно или нет» — по фактам на диске.
    ///
    /// Чистое правило живёт в ядре (`SnapshotGate`), здесь только сбор фактов:
    /// что движок умеет, что лежит рядом с образами, что было в прошлой попытке.
    private func makeDiagnosis(store: SnapshotStore) -> SnapshotDiagnosis {
        let manifest = store.loadManifest()
        // Манифест есть, а не читается — это не «снимка нет», а повреждённый
        // отпечаток: разные причины, и обе должны называться по-своему.
        let manifestError: String? = (manifest == nil && store.manifestBytes != nil)
            ? "vmstate.json есть, но не читается"
            : nil
        return SnapshotGate.diagnose(
            capability: host.snapshotCapability,
            stateBytes: store.stateBytes,
            partialBytes: store.partialBytes,
            manifest: manifest,
            manifestError: manifestError,
            currentFingerprint: currentFingerprint,
            requestedMemoryMB: budget.guestMemoryMB,
            requestedCPUCount: 2,
            requestedDiskSizeGB: dataDiskSizeGB,
            lastSaveFailure: store.loadAttempt()?.failureReason,
            freeMB: Int(Self.freeBytes(at: store.directory) / 1_000_000)
        )
    }

    /// Снимает состояние машины в файл — при уходе в фон.
    ///
    /// Момент выбран не случайно: убийство из переключателя приложений идёт
    /// через фон, а снимать состояние по ходу работы значило бы останавливать
    /// VCPU каждые несколько секунд.
    ///
    /// Каждый выход из этой функции оставляет строку `snapshot.save`: раньше
    /// молчаливый `return` при неготовой среде и молчаливое удаление `.part`
    /// оставляли владельца с холодным стартом без причины.
    private func captureSnapshotForRestore() async {
        guard let store = snapshotStore else {
            note(SnapshotJournal.saveSkipped("каталог среды недоступен"))
            return
        }
        guard engineState == .ready || engineState == .paused else {
            let reason = "Docker ещё не готов (\(engineState.rawValue))"
            note(SnapshotJournal.saveSkipped(reason))
            store.writeAttempt(SnapshotAttempt(result: .skipped, reason: reason))
            return
        }
        // Проверка перед съёмкой: формат дисков и место важны до вызова движка,
        // а не после его отказа.
        var diagnosis = makeDiagnosis(store: store)
        if let blocker = diagnosis.saveBlockers.first {
            note(SnapshotJournal.saveRefused(blocker))
            store.writeAttempt(SnapshotAttempt(result: .skipped, reason: blocker.technical))
            snapshotDiagnosis = diagnosis
            return
        }
        // Запись гигабайта памяти длится секунды, а приложение уже в фоне: без
        // этой просьбы iOS усыпит его на середине, и останется `.part`, из
        // которого восстанавливаться нечем.
        #if canImport(UIKit)
        let task = UIApplication.shared.beginBackgroundTask(withName: "stead-snapshot")
        defer {
            if task != .invalid { UIApplication.shared.endBackgroundTask(task) }
        }
        #endif
        let started = Date()
        do {
            try await host.saveState(to: store.partialURL)
            let bytes = store.partialBytes ?? 0
            try store.commit()
            try store.writeManifest(
                SnapshotManifest(
                    fingerprint: currentFingerprint,
                    memoryMB: budget.guestMemoryMB,
                    cpuCount: 2,
                    diskSizeGB: dataDiskSizeGB
                )
            )
            let seconds = Date().timeIntervalSince(started)
            store.writeAttempt(
                SnapshotAttempt(result: .saved, reason: nil, bytes: bytes, seconds: seconds)
            )
            note(SnapshotJournal.saved(file: SnapshotFiles.stateName, bytes: bytes, seconds: seconds))
        } catch {
            try? FileManager.default.removeItem(at: store.partialURL)
            store.writeAttempt(SnapshotAttempt(result: .failed, reason: "\(error)"))
            note(SnapshotJournal.saveFailed("\(error)"))
        }
        // Экран показывает причину: после успеха её нет, после отказа — есть.
        diagnosis = makeDiagnosis(store: store)
        snapshotDiagnosis = diagnosis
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
                note("восстановление: работающих контейнеров нет")
                return
            }
            note("восстановление: останавливаю \(running.count) контейнер(ов)")
            for container in running {
                try? await host.stopOnly(containerID: container.id, graceSeconds: 5)
            }
        } catch {
            note("восстановление: список контейнеров не получен (\(error))")
        }
        await refreshEngineState()
    }


    /// Состояние ожидания, которое видно на экране: спиннер и текст.
    var enginePhase: String?

    /// Метка для тикающей подписи: `nil` — секунды сейчас не показываются
    /// (нет ожидания демона, среда готова или отказала).
    var bootTickAnchor: Date? { bootTicker?.tickAnchor }

    /// Версия Docker API, которую отдал демон. nil — он ещё не ответил.
    private(set) var dockerVersion: String?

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
            if let failure = bootFailure { return "Docker не запустился: \(failure.headline)" }
            return "Docker не запустился"
        }
        if engineState == .paused { return "Docker на паузе" }
        // Пока идёт автоматический перезапуск, секунды загрузки ничего не
        // объясняют: человек должен видеть, что происходит и сколько ждать.
        if let restart = engineRestartNote { return restart }
        guard let ticker = bootTicker else { return "Docker загружается" }
        return ticker.bannerText(at: now)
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
        var limits = BootWatch.Limits()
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
        note("возврат: гость ещё грузится — снова спрашиваю демона")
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
        note("возврат: QMP не отвечает — перезапускаю Docker (\(automaticRestarts) из \(BootResume.AutoRestart.limit))")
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
                attempt: 1
            )
        } else {
            bootTicker?.timer.resume(at: resumedAt)
            bootTicker?.stallLimit = limits.stallLimit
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
            note("сторож подъёма: пороги уменьшены проверкой — «нет ответа» через \(Int(limits.stallLimit)) с, отказ через \(Int(limits.hardLimit)) с")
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
            let liveness = await host.engineLiveness()
            // `alive == nil` — движок ещё не заведён; это не смерть.
            let alive = liveness.alive ?? true
            let consoleSize = consoleLogSize()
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
                        stage: bootStage,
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
                    note("сторож: нет признаков прогресса \(silent) с (ждали \(seconds) с)")
                }
            case .waiting:
                lastLoggedSilence = -1
            }

            // Пока ждём — показываем последнюю строку консоли гостя: видно,
            // что ядро дошло, OpenRC стартует и на чём всё стоит.
            if attempts % 3 == 0 { appendConsoleTail() }

            // Известный отказ в логах движка и в консоли гостя разбираем сразу:
            // ждать тайм-аута, когда причина уже написана, — та же тишина.
            if let failure = engineTrouble(sinceLogOffset: logBaseline) {
                bootFailed(failure)
                return
            }

            if let version = await probeDocker() {
                bootTicker = nil
                engineRestartNote = nil
                bootFailure = nil
                dockerVersion = version
                dockerLastOKAt = now
                engineState = .ready
                note("docker: \(version)")
                // Образы, скачанные на iPhone, отдаём движку уже после
                // готовности: `ready` не ждёт передачи, иначе сервисы
                // открывались бы только после сотен мегабайт.
                startImageLoad()
                // Восстановление закончилось готовностью демона: это и есть
                // замер «перезаход до ready», и здесь же останавливаются
                // контейнеры — контракт владельца после восстановления.
                if let started = restoreStartedAt {
                    restoreStartedAt = nil
                    note(RunRecord.restore(seconds: Int(Date().timeIntervalSince(started))).line)
                    Task { await stopContainersAfterRestore() }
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

    /// Один запрос к Docker API.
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
        request.timeoutInterval = 4
        do {
            let (data, _) = try await URLSession.shared.data(for: request)
            let text = String(decoding: data, as: UTF8.self)
            if let range = text.range(of: "\"Version\":\"[^\"]*\"", options: .regularExpression) {
                // `"Version":"1.57"` → `1.57`: бейдж показывает версию API,
                // а не кусок JSON.
                return String(text[range])
                    .split(separator: ":")
                    .last
                    .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"")) }
            }
            return "ответ без версии"
        } catch {
            return nil
        }
    }

    private var engineLogURL: URL? {
        GuestImage.guestDirectory()?.appendingPathComponent("qemu.log")
    }

    /// Строки `qemu.log` с указанного смещения: только этот запуск, без хвоста
    /// прошлого (файл дописывается).
    private func engineLogLines(since offset: UInt64) -> [String] {
        guard let url = engineLogURL, let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        guard size > offset else { return [] }
        try? handle.seek(toOffset: offset)
        let data = (try? handle.readToEnd()) ?? Data()
        return String(decoding: data, as: UTF8.self).split(separator: "\n").suffix(400).map(String.init)
    }

    /// Хвост консоли гостя: последние ~2000 байт. Полная консоль на устройстве
    /// читается дороже, а причина паники видна и в хвосте.
    private func consoleLines() -> [String] {
        guard let url = GuestImage.guestDirectory()?.appendingPathComponent("console.log"),
              let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let window: UInt64 = 2000
        try? handle.seek(toOffset: size > window ? size - window : 0)
        let data = (try? handle.readToEnd()) ?? Data()
        return String(decoding: data, as: UTF8.self).split(whereSeparator: { $0 == "\n" || $0 == "\r" })
            .suffix(200)
            .map(String.init)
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
        bootTicker = nil
        engineRestartNote = nil
        dockerVersion = nil
        bootFailure = failure
        engineState = .failed
        loadError = failure.message
        note("отказ: \(failure.headline)")
        if let detail = failure.detail { note("отказ, деталь: \(detail)") }
        // Журнал запуска обязан сохранить техническую деталь и хвост: по нему
        // отвечают «Показать логи», и его копируют в разбор.
        appendEngineLog(lines: 20)
        appendLastEngineLines(20)
        runLog.end(.crashed)
        // Попытку останавливаем, но процесс движка НЕ убиваем: загрузку не
        // продолжает никто (VCPU на паузе), а живой QEMU нужен кнопке
        // «Перезапустить среду» — второй `qemu_init` в том же процессе QEMU
        // зовёт abort(), поэтому после уничтожения движка среда в этом
        // приложении не поднимется вовсе.
        Task { [host] in
            // Пауза, а не остановка: VCPU стоя́т (CPU не жжётся, сторож iOS
            // доволен), но живой QEMU остаётся — иначе «Перезапустить среду»
            // нечего сбрасывать.
            guard await host.engineLiveness().alive == true else { return }
            try? await host.pause()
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
            return BootFailure(kind: .unknown("каталог Docker недоступен"))
        }
        // Проверочный крючок: `-steadInjectFailure imageCorrupt` имитирует
        // повреждённый образ, чтобы экран отказа проверялся на устройстве без
        // порчи настоящего диска (данные среды после сегодняшней потери не
        // трогаем). Дальше идёт ровно тот же путь, что и у настоящей проверки.
        if let injected = UserDefaults.standard.string(forKey: "steadInjectFailure"), !injected.isEmpty {
            note("проверка перед запуском: имитация отказа «\(injected)»")
            switch injected {
            case "imageCorrupt":
                return BootFailure(
                    kind: .imageCorrupt(directory.appendingPathComponent(GuestImage.diskFileName).path),
                    detail: "проверка: имитация повреждённого образа (аргумент запуска)"
                )
            case "imageMissing":
                return BootFailure(
                    kind: .imageMissing(directory.appendingPathComponent(GuestImage.diskFileName).path),
                    detail: "проверка: имитация отсутствующего образа (аргумент запуска)"
                )
            case "noSpace":
                return BootFailure(
                    kind: .noSpace(freeMB: 120, neededMB: 2_800),
                    detail: "проверка: имитация нехватки места (аргумент запуска)"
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
        note("проверка перед запуском: образы на месте, свободно \(free / 1_000_000) МБ")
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
        note("гость: " + line.trimmingCharacters(in: .whitespaces))
    }

    /// Хвост `qemu.log`: QEMU пишет туда свои причины отказа, а сам при этом
    /// вызывает exit() без крэш-лога.
    func appendEngineLog(lines: Int = 10) {
        guard let url = GuestImage.guestDirectory()?.appendingPathComponent("qemu.log"),
              let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        for line in text.split(separator: "\n").suffix(lines) where !line.isEmpty {
            note("qemu: " + line)
        }
    }

    /// Строки, сказанные до начала запуска («каталог: 8 сервисов», «среда:
    /// распакована»): они относятся к подъёму, который вот-вот начнётся, и
    /// попадают в его журнал первыми.
    private var pendingRunLines: [String] = []

    /// Записывает шаг запуска в журнал текущего запуска и в syslog.
    ///
    /// В журнале строка получает номер запуска и время (`#12 10:40:31`): по
    /// скопированному куску видно, к какому подъёму он относится.
    func note(_ line: String) {
        launchLog.append(line)
        if runLog.currentRunID == nil {
            pendingRunLines.append(line)
        } else {
            runLog.append(line)
        }
        NSLog("Stead: %@", line)
    }

    /// Начинает новый запуск движка: свой номер, свой файл журнала.
    private func beginRun(_ line: String = "запуск Docker") {
        runLog.begin(note: line)
        let early = pendingRunLines
        pendingRunLines.removeAll()
        for text in early { runLog.append(text) }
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

    func isBusy(serviceID: String) -> Bool { busyServiceIDs.contains(serviceID) }
    /// Запуски, которые идут прямо сейчас: по ним работает кнопка «отменить».
    private var startTasks: [String: Task<Void, Never>] = [:]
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

    /// Демон ответил, что образа нет: только тогда имеет смысл его качать.
    private static func isMissingImage(_ error: Error) -> Bool {
        let text = "\(error)".lowercased()
        // Демон отвечает `No such image: …`, хост переводит это в «образ … не
        // скачался» — ловим обе формы.
        return text.contains("no such image") || text.contains("не скачал")
    }

    /// Человеческий текст ошибки: что не вышло, почему и что делать.
    ///
    /// Сырой текст (`NSURLErrorDomain Code=-999`, адрес демона, `UserInfo=`)
    /// пользователю ничего не говорит — он уходит в `failureDetails`, то есть на
    /// экран «Подробности». Здесь только слова.
    static func reason(for error: Error) -> String {
        if isCancellation(error) { return "Действие отменено." }
        // Занятый порт — самая частая причина отказа запуска. Демон отвечает
        // сырым «Bind for 0.0.0.0:8080 failed: port is already allocated»:
        // отсюда уходит номер порта и действие, сырой текст — в «Подробности».
        if let busy = PortBusyMessage.message(for: error) { return busy }
        // Отказ проверки уже сформулирован словами для человека (например,
        // образ собран для другой архитектуры) — переписывать его незачем.
        if let draft = error as? ServiceDraftError { return draft.description }
        // Значение расширенного параметра не прошло проверку: текст уже
        // называет параметр по-человечески.
        if let option = error as? ContainerOptionError { return option.description }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorTimedOut:
                return "Docker не отвечает. Крупный образ качается минутами — при повторе "
                    + "уже скачанные слои не качаются."
            case NSURLErrorNetworkConnectionLost, NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost:
                return "Связь с Docker пропала. Проверь, что Stead на экране, и попробуй снова."
            case NSURLErrorNotConnectedToInternet:
                return "Нет доступа в интернет. Проверь мобильную сеть."
            case NSURLErrorSecureConnectionFailed, NSURLErrorServerCertificateUntrusted:
                return "Реестр образов не принял соединение. Попробуй ещё раз позже."
            default:
                break
            }
        }
        if isMissingImage(error) {
            return "В реестре нет такого образа. Проверь имя и тег."
        }
        return "Docker не смог выполнить действие. Попробуй ещё раз или открой «Подробности»."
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
    private(set) var servicePorts: [String: Int] = [:]

    func phase(for serviceID: String) -> String? {
        servicePhases[serviceID]
    }
    /// id сервисов, которые останавливаются прямо сейчас.
    var stoppingServiceIDs: Set<String> = []
    /// Сервисы, чей порт уже отвечает. Пока контейнер не начал принимать
    /// соединения, показывать «работает» и давать ссылку нельзя: сайт ещё не
    /// открывается.
    private(set) var reachableServiceIDs: Set<String> = []
    /// Проверки готовности, которые уже идут, — чтобы не плодить запросы.
    private var probingIDs: Set<String> = []

    /// Контейнер, который сейчас останавливается: второе нажатие убивает его.
    private var stoppingContainers: [String: String] = [:]

    /// Контейнеры, которые уже убираются как «без сервиса»: не трогаем повторно.
    private var pruningIDs: Set<String> = []
    /// Контейнеры в госте — так, как их видит демон.
    private(set) var containers: [ContainerSummary] = []
    /// Образы, уже скачанные в гостя.
    private(set) var images: [ImageSummary] = []
    /// Образы, скачанные на сам iPhone (`Store/oci`). Их видно и без движка:
    /// это и есть смысл хранилища.
    private(set) var storedImages: [StoredImage] = []
    /// Тома гостя.
    private(set) var volumes: [VolumeSummary] = []
    /// Свои записи о контейнерах из `Store/containers.json`: живут на iPhone и
    /// читаются без движка. Движок их только уточняет, поэтому список виден,
    /// даже когда среда не запущена.
    private(set) var containerRecords: [ContainerRecord] = []
    /// Хранилище этих записей. `nil` — каталог приложения недоступен.
    private let containerStore: ContainerStore?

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
        /// Контейнер есть (в своих записях или в ответе движка), но состояние не
        /// подтверждено: среда не отвечала. Отличается от «контейнера нет» —
        /// карточка говорит «неизвестно», а не «остановлен».
        let stateUnknown: Bool
        /// Строка состояния от докера (`Exited (1) 5 seconds ago`): из неё берётся
        /// код выхода для причины вместо «мёртвой» кнопки.
        let status: String?
        let url: URL?
        let hostPort: Int?
        /// Имя контейнера в docker — то, что видно в `docker ps`.
        let name: String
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
        /// Строка «задано: DNS 1.1.1.1 · ещё 2»: только заданные параметры,
        /// пустые не занимают место в карточке. nil — параметров нет.
        let optionsSummary: String?

        var isRunning: Bool { !stopping && (state?.isRunning ?? false) }
        /// Работает и уже отвечает на запросы.
        var isServing: Bool { isRunning && reachable && !suspended }
        /// Почему контейнер не работает: «завершился, код 0», «упал, код 1».
        /// nil — работает (или ещё не создан).
        var stoppedReason: String? {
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
    }

    /// Что показать в карточке из расширенных параметров: не больше двух
    /// значений и счётчик остальных. Сырые флаги и пустые параметры — не
    /// показываем: карточка отвечает на вопрос «что задано», а не «что есть».
    static func optionsSummary(_ options: ContainerOptions?) -> String? {
        guard let options else { return nil }
        let labels = options.assignedKeys.compactMap { options.shortLabel(for: $0) }
        guard !labels.isEmpty else { return nil }
        let shown = labels.prefix(2).joined(separator: ", ")
        let rest = labels.count - min(labels.count, 2)
        return rest > 0 ? "задано: \(shown) · ещё \(rest)" : "задано: \(shown)"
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
            // Состояние процесса подтверждает только демон: пока среда не готова,
            // карточка говорит «неизвестно», а не «остановлен».
            let state = engineState == .ready ? container?.state : nil
            let remembered = containerRecords.contains { $0.serviceID == service.id }
            result.append(
                ServiceCard(
                    id: service.id,
                    title: service.title,
                    subtitle: service.imageReference,
                    service: service,
                    containerID: container?.id,
                    state: state,
                    stateUnknown: state == nil && engineState != .ready && (container != nil || remembered),
                    status: container?.status,
                    url: runningService(for: service)?.url ?? self.url(for: service),
                    hostPort: runningService(for: service)?.hostPort ?? servicePorts[service.id],
                    name: container?.displayName ?? service.resolvedName,
                    startBlock: StartBlock.of(engineState),
                    reachable: reachableServiceIDs.contains(service.id)
                        || servicePorts[service.id] == nil,
                    stopping: stoppingServiceIDs.contains(service.id),
                    suspended: isSuspended,
                    groupID: groupID(for: service.id),
                    optionsSummary: Self.optionsSummary(service.options)
                )
            )
        }
        // Контейнеры, у которых нет записи сервиса, тоже показываем: они живут
        // и ими нужно управлять, иначе они становятся невидимыми. Список берётся
        // из хранилища и ответа движка (`containerRows`), а состояние — только из
        // движка: без него честное слово одно — «неизвестно».
        let ownedNames = Set(
            containers.filter { owners.serviceByContainer[$0.id] != nil }.map(\.displayName)
        )
        for row in containerRows {
            guard row.serviceID == nil,
                  row.containerID.map({ owners.serviceByContainer[$0] == nil }) ?? true,
                  !ownedNames.contains(row.name) else { continue }
            result.append(
                ServiceCard(
                    id: row.id,
                    title: row.name,
                    subtitle: Self.imageTitle(row.image),
                    service: nil,
                    containerID: row.containerID,
                    state: row.state.status,
                    stateUnknown: row.state == .unknown,
                    status: nil,
                    url: nil,
                    hostPort: nil,
                    name: row.name,
                    startBlock: StartBlock.of(engineState),
                    reachable: true,
                    stopping: false,
                    suspended: isSuspended,
                    groupID: nil,
                    optionsSummary: nil
                )
            )
        }
        return result.sorted { lhs, rhs in
            if lhs.isRunning != rhs.isRunning { return lhs.isRunning }
            return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
        }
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
            knownImages.formUnion(cached.flatMap { $0.repoTags })
        }
        // Образы на самом телефоне читаются без движка и дополняют снимок.
        reloadStoredImages()
    }

    /// Перечитывает `Store/oci` и подмешивает скачанное на iPhone к строкам
    /// движка. Источник правды для этих строк — индекс хранилища, движок о них
    /// пока не знает (`docker load` — этап 4).
    func reloadStoredImages() {
        guard let catalog = ImageStore.catalog() else { return }
        let loaded: [StoredImage]
        do {
            loaded = try catalog.load()
        } catch {
            // Битый индекс — ошибка, а не «образов нет»: говорим вслух, но
            // список движка не трогаем.
            note("список образов iPhone: \(error)")
            return
        }
        storedImages = loaded
        let engineRows = images.filter { !ImageCatalog.isStoredID($0.id) }
        images = ImageCatalog.merge(stored: loaded, engine: engineRows)
        knownImages.formUnion(loaded.map(\.reference))
    }

    /// Перечитывает томы с диска. Том — каталог `Store/volumes/<имя>/`, поэтому
    /// список виден и без движка: он нужен форме сервиса и вкладке «Тома», а
    /// `docker volume ls` такие тома не показывает.
    func reloadStoredVolumes() {
        guard let store = ImageStore.volumeStore() else { return }
        volumes = store.summaries().sorted { $0.name < $1.name }
    }

    /// Отдаёт движку образы, скачанные на iPhone.
    ///
    /// Вызывается, когда среда стала `.ready`: готовность от передачи не
    /// зависит, человек уже открывает сервисы, а образы едут фоном. По одному —
    /// гость под TCI один, и канал 21–22 Мбит/с у всех общий.
    func startImageLoad() {
        guard imageLoadTask == nil, engineState == .ready else { return }
        imageLoadTask = Task { [weak self] in
            guard let self else { return }
            // Сначала спрашиваем демон, что у него уже есть: второй старт
            // среды не должен гнать тот же образ по каналу заново.
            await self.refreshEngineState()
            self.reloadStoredImages()
            let pending = self.imagesWaitingForEngine()
            guard !pending.isEmpty else {
                self.imageLoadTask = nil
                return
            }
            self.note("образы: отдаю движку \(pending.count) шт. — по одному, фоном")
            await self.loadImagesIntoEngine(pending)
            self.imageLoadTask = nil
        }
    }

    /// Что ещё не в движке: лежит в хранилище, а `docker images` о нём не знает.
    ///
    /// Решает список демона, а не отметка `loadedIntoEngineAt`: диск данных
    /// могли пересоздать (сброс среды), и тогда отметка врёт — образ нужно
    /// отдать снова. Отметка нужна журналу и `images.json`, а не решению.
    func imagesWaitingForEngine() -> [StoredImage] {
        let inEngine = Set(
            images.filter { !ImageCatalog.isStoredID($0.id) }.flatMap { $0.repoTags }
        )
        return storedImages.filter { !inEngine.contains($0.reference) }
    }

    /// Останавливает передачу: среду гасят, приложение уходит в фон или человек
    /// нажал «отменить».
    func cancelImageLoad() {
        guard let task = imageLoadTask else { return }
        task.cancel()
        imageLoadTask = nil
        if let imageLoad {
            note("образ \(imageLoad.reference): передача в движок отменена")
        }
        imageLoad = nil
    }

    private func loadImagesIntoEngine(_ pending: [StoredImage]) async {
        guard let layout = ImageStore.layout() else { return }
        let archive = DockerArchive(layout: layout)
        for (offset, image) in pending.enumerated() {
            guard !Task.isCancelled else { return }
            imageLoad = ImageLoad(
                reference: image.reference,
                remaining: pending.count - offset - 1,
                started: Date(),
                progress: nil
            )
            let started = Date()
            do {
                let body = try archive.body(for: image.reference)
                let names = try await host.loadImage(body: body) { [weak self] snapshot in
                    Task { @MainActor [weak self] in
                        guard var current = self?.imageLoad,
                              current.reference == image.reference else { return }
                        current.progress = snapshot
                        self?.imageLoad = current
                    }
                }
                let seconds = Date().timeIntervalSince(started)
                let mebibytes = Double(image.sizeBytes) / 1_048_576
                note(
                    String(
                        format: "образ %@ отдан движку за %.0f с, %.0f МиБ",
                        image.reference, seconds, mebibytes
                    )
                )
                markImageLoaded(image.reference, confirmed: names)
            } catch {
                guard !Self.isCancellation(error) else {
                    note("образ \(image.reference): передача в движок отменена")
                    imageLoad = nil
                    return
                }
                // Остальные не гоним: причина (среда пропала, места нет) одна
                // на всех, и повторять её N раз — шум в журнале.
                note("образ \(image.reference): не отдан движку — \(Self.reason(for: error))")
                imageLoad = nil
                return
            }
        }
        imageLoad = nil
        // Список образов — из движка: после передачи строки `oci:` должны
        // превратиться в строки демона, иначе человек видит «ещё не в движке».
        await refreshEngineState()
    }

    /// Отметка в `Store/images.json` и в списке на экране.
    private func markImageLoaded(_ reference: String, confirmed names: [String]) {
        if let catalog = ImageStore.catalog() {
            do {
                try catalog.markLoaded(reference: reference, at: Date())
            } catch {
                note("образ \(reference): отметка о передаче не записалась — \(error)")
            }
        }
        knownImages.formUnion(names)
        reloadStoredImages()
    }

    private func saveCachedImages() {
        // Запись на диск — не дело главного потока: при уходе в фон он в этот
        // момент обслуживает снимок сцены, и любая задержка здесь стоит кадра.
        // Строки идущих загрузок не сохраняем: после перезапуска загрузки нет,
        // а строка «скачивается» осталась бы навсегда.
        let settled = images.filter { !$0.id.hasPrefix("downloading-") && !$0.id.hasPrefix("pending-") }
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
        if containers.isEmpty { containers = cached }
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

    // MARK: - Свои записи о контейнерах

    /// Хранилище своих записей: `Application Support/Store`, рядом с `Guest/` —
    /// распаковка образа гостя заново не должна стирать список контейнеров.
    private static func makeContainerStore() -> ContainerStore? {
        guard let guest = GuestImage.guestDirectory() else { return nil }
        return ContainerStore(
            directory: guest.deletingLastPathComponent()
                .appendingPathComponent("Store", isDirectory: true)
        )
    }

    /// Читает свои записи до первого ответа демона. Файла нет — пустой список
    /// без ошибки; битый файл — строкой в журнал приложения, а не тишиной.
    func loadContainerRecords() {
        guard let containerStore else { return }
        do {
            containerRecords = try containerStore.load()
        } catch {
            note("хранилище контейнеров: \(error)")
        }
    }

    /// Пишет то, что ответил демон: имена, образы и владельцев. Демон
    /// перечислил всё, что у него есть, — записи без пары устарели.
    private func saveContainerRecords(_ fetched: [ContainerSummary]) {
        guard let containerStore else { return }
        let owners = ContainerOwnership.resolve(
            services: allServices,
            containers: fetched,
            bindings: bindings.mapValues { $0.containerID }
        )
        let records = fetched.map { container in
            ContainerRecord(
                id: container.id,
                name: container.displayName,
                image: container.image,
                serviceID: owners.serviceByContainer[container.id]
            )
        }
        containerRecords = records
        do {
            try containerStore.save(records)
        } catch {
            note("хранилище контейнеров: \(error)")
        }
    }

    /// Список контейнеров на экране: свои записи плюс ответ движка. Готовность
    /// среды решает, можно ли назвать состояние или честнее сказать «неизвестно».
    var containerRows: [ContainerRow] {
        ContainerList.rows(stored: storedContainerRecords, live: containers, engine: engineState)
    }

    /// Пояснение к вкладке: «Docker не запущен — состояние неизвестно».
    var containerListNote: String? { ContainerList.note(engine: engineState) }

    /// Свои записи; пока их нет (первый запуск после обновления), годится прежний
    /// кэш ответа демона — он тоже лежит на iPhone.
    private var storedContainerRecords: [ContainerRecord] {
        guard containerRecords.isEmpty else { return containerRecords }
        let owners = ownership
        return containers.map { container in
            ContainerRecord(
                id: container.id,
                name: container.displayName,
                image: container.image,
                serviceID: owners.serviceByContainer[container.id]
            )
        }
    }

    /// Создаёт том. Тома живут в госте и переживают контейнеры: сюда кладут
    /// данные, которые должны остаться после пересоздания.
    func createVolume(name raw: String) async {
        let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        do {
            _ = try await host.createVolume(name: name)
            note("папка с данными \(name): создана")
        } catch {
            fail("Не удалось создать папку с данными \(name): \(Self.reason(for: error))", error: error)
        }
        await refreshEngineState()
    }

    /// Убирает контейнеры, у которых нет записи сервиса. Действие по кнопке:
    /// сами по себе такие контейнеры живут, пока пользователь их не уберёт.
    ///
    /// Владелец считается теми же правилами, что и на карточках: контейнер
    /// прошлой сборки, который разбор отдал сервису по образу, остаётся.
    func removeContainersWithoutService() async {
        let owners = ownership
        let victims = containers.filter { owners.serviceByContainer[$0.id] == nil }
        guard !victims.isEmpty else {
            note("контейнеров без записи нет")
            return
        }
        for container in victims {
            try? await host.removeService(containerID: container.id, dropVolumes: false)
            note("убран контейнер без записи: \(container.displayName)")
        }
        containers.removeAll { container in victims.contains { $0.id == container.id } }
        await refreshEngineState()
    }

    /// Убирает образы, которые не нужны ни одному сервису и не используются
    /// контейнерами.
    func removeUnusedImages() async {
        let wanted = Set(allServices.map { $0.imageReference })
        let inUse = Set(containers.map { $0.image })
        let victims = images.filter { image in
            guard !image.id.hasPrefix("pending-"), !image.id.hasPrefix("downloading-") else { return false }
            // Скачанные на iPhone убираются по одной: здесь чистка движка.
            guard !ImageCatalog.isStoredID(image.id) else { return false }
            let tags = Set(image.repoTags)
            if !tags.isDisjoint(with: wanted) { return false }
            if !tags.isDisjoint(with: inUse) { return false }
            if inUse.contains(image.id) { return false }
            return true
        }
        guard !victims.isEmpty else {
            note("неиспользуемых образов нет")
            return
        }
        let before = images
        images.removeAll { image in victims.contains { $0.id == image.id } }
        saveCachedImages()
        var failed: Error?
        for image in victims {
            do {
                try await host.removeImage(id: image.id)
                // Убранный образ больше не «есть в госте» — иначе предложение
                // скачать его не вернулось бы (дефект 1).
                knownImages.subtract(image.repoTags)
                note("убран неиспользуемый образ: \(image.repoTags.first ?? image.id)")
            } catch {
                failed = error
            }
        }
        if let failed {
            images = before
            saveCachedImages()
            fail("Не удалось убрать образ: \(Self.reason(for: failed))", error: failed)
        }
        await refreshEngineState()
    }

    /// Сбрасывает том: данные пропадают, каталог остаётся пустым.
    func resetVolume(name: String) async {
        try? await host.resetVolume(name: name)
        note("том \(name): данные сброшены")
        await refreshEngineState()
    }

    /// Убирает тома, которые не указаны ни в одном сервисе.
    func removeUnusedVolumes() async {
        var used = Set<String>()
        for service in allServices {
            for raw in service.volumes {
                let name = raw.split(separator: ":").first.map(String.init) ?? raw
                if !name.isEmpty { used.insert(name) }
            }
        }
        let victims = volumes.filter { !used.contains($0.name) }
        guard !victims.isEmpty else {
            note("неиспользуемых папок с данными нет")
            return
        }
        for volume in victims {
            try? await host.removeVolume(name: volume.name)
            note("убрана неиспользуемая папка с данными: \(volume.name)")
        }
        volumes.removeAll { volume in victims.contains { $0.name == volume.name } }
        await refreshEngineState()
    }

    /// Удаляет том. Данные внутри него пропадают навсегда.
    func deleteVolume(_ volume: VolumeSummary) async {
        do {
            try await host.removeVolume(name: volume.name)
            note("папка с данными \(volume.name): удалена")
        } catch {
            fail("Не удалось удалить папку с данными \(volume.name): \(Self.reason(for: error))", error: error)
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
                note("папка с данными \(name): удалена")
            } catch {
                if failed == nil { failed = (name, error) }
            }
        }
        if let failed {
            fail("Не удалось удалить папку с данными \(failed.name): \(Self.reason(for: failed.error))", error: failed.error)
        }
        await refreshEngineState()
    }

    /// Удаляет образ из гостя.
    ///
    /// Контейнеры из этого образа остаются жить: docker позволяет снять образ
    /// силой, а работающий контейнер продолжает работать на уже распакованных
    /// слоях. Так «удалить образ» не убивает сервис неожиданно.
    func deleteImage(_ image: ImageSummary) async {
        guard !image.id.hasPrefix("pending-"), !image.id.hasPrefix("downloading-") else {
            images.removeAll { $0.id == image.id }
            saveCachedImages()
            return
        }

        // Образ, скачанный на iPhone, лежит в хранилище телефона, а не в движке:
        // удалять его нужно там же, и движок для этого не нужен.
        if ImageCatalog.isStoredID(image.id) {
            deleteStoredImage(reference: image.repoTags.first ?? "")
            return
        }

        let imagesBefore = images
        let tags = Set(image.repoTags)
        deletingImageIDs.insert(image.id)
        tags.forEach { deletingImageIDs.insert("tag:\($0)") }
        images.removeAll { $0.id == image.id }
        saveCachedImages()

        var failed: Error?
        do {
            try await host.removeImage(id: image.id)
            note("образ \(tags.first ?? image.id): удалён")
        } catch {
            failed = error
        }

        deletingImageIDs.remove(image.id)
        tags.forEach { deletingImageIDs.remove("tag:\($0)") }

        if let failed {
            note("образ не удалился — \(failed)")
            images = imagesBefore
            saveCachedImages()
            fail("Не удалось удалить образ: \(Self.reason(for: failed))", error: failed)
            return
        }
        // Образа в госте больше нет — и «мы точно знаем, что он есть» тоже нет:
        // иначе сервис, которому он нужен, никогда не получит предложения
        // скачать его заново.
        knownImages.subtract(tags)
        await refreshEngineState()
    }

    /// Удаляет образ из хранилища iPhone вместе с его блобами (общие с другими
    /// образами слои остаются — это считает `ImageLayout`).
    private func deleteStoredImage(reference: String) {
        guard !reference.isEmpty, let layout = ImageStore.layout() else { return }
        do {
            try layout.removeImage(reference: reference)
            note("образ \(reference): удалён с iPhone")
        } catch {
            fail("Не удалось удалить образ \(reference): \(error)", error: error)
            return
        }
        reloadStoredImages()
        saveCachedImages()
    }

    /// Контейнеры, которые живут из этого образа (по тегу или по id).
    ///
    /// Нужно перед удалением образа: docker снимает образ даже под живыми
    /// контейнерами, и молчать об этом нельзя — перезапустить их без образа
    /// не получится.
    func containerNames(using image: ImageSummary) -> [String] {
        let tags = Set(image.repoTags)
        return containers
            .filter { tags.contains($0.image) || $0.image == image.id }
            .map(\.displayName)
    }

    /// Подпись образа на карточке: сырой `sha256:…` ничего не говорит, и это
    /// признак того, что образа в госте больше нет.
    static func imageTitle(_ reference: String) -> String {
        reference.hasPrefix("sha256:") ? "образ удалён" : reference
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
        case failed(String)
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
        // Убираем карточку сразу: ответ демона под TCI идёт десятки секунд, и
        // держать человека у «удаляется…» незачем. Не вышло — вернём ниже.
        let before = containers
        containers.removeAll { $0.id == id }
        running.removeAll { $0.containerID == id }

        // Удаление начинаем сразу, без предварительного опроса «среда
        // отвечает»: под TCI живая, но занятая среда отвечает на список
        // контейнеров за 5–18 с, и короткий опрос объявлял её мёртвой —
        // удаление не начиналось, контейнер оставался жить, сервис
        // возвращался в список с «среда не отвечает». Замер 13.12 14:50:
        // опрос дал отказ, а через секунду демон ответил 200. Поэтому
        // опрашиваем не «до», а само удаление: молчание дольше
        // `removalSilenceLimit` показываем человеку, но запрос не отменяем —
        // среда может просто долго думать, и запоздавший успех снимает ошибку.
        let removal = Task { [host] () -> RemovalStep in
            do {
                try await host.removeService(containerID: id, dropVolumes: dropVolumes)
                return .removed
            } catch {
                note("контейнер \(String(id.prefix(12))) не удалился — \(error)")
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
            note("удаление контейнера \(String(id.prefix(12))): Docker не отвечает")
            failDelete(
                id: id,
                title: title,
                reason: "Docker не отвечает",
                serviceID: serviceID,
                dropVolumes: dropVolumes
            )
            let late = await removal.value
            if case .removed = late {
                deleteFailure = nil
                note("контейнер \(String(id.prefix(12))): удалён (ответ пришёл с опозданием)")
                if let serviceID { servicePhases[serviceID] = nil }
                await refreshEngineState()
                return true
            }
            return false
        }

        switch step {
        case .removed:
            note("контейнер \(String(id.prefix(12))): удалён")
            deleteFailure = nil
            if let serviceID { servicePhases[serviceID] = nil }
            await refreshEngineState()
            return true
        case .failed(let reason):
            // Демон ответил отказом — контейнер в госте остался: вернуть строку
            // списка, иначе исчезнувшая карточка врёт, что его нет.
            containers = before
            note("удаление контейнера \(String(id.prefix(12))): \(reason)")
            failDelete(id: id, title: title, reason: reason, serviceID: serviceID, dropVolumes: dropVolumes)
            return false
        }
    }

    /// Запоминает неудачу удаления: причина на карточке + диалог с «Повторить».
    private func failDelete(
        id: String,
        title: String?,
        reason: String,
        serviceID: String?,
        dropVolumes: Bool
    ) {
        if let serviceID {
            servicePhases[serviceID] = "не удалось удалить: \(reason)"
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
        var reason: String
        var containerID: String
        var serviceID: String?
        var dropVolumes: Bool

        var message: String { "«\(title)»: \(reason)" }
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
            bindings: bindings.mapValues { $0.containerID }
        )
    }

    /// Контейнер сервиса, если он есть в госте.
    func containerID(for service: CatalogService) -> String? {
        ownership.containerByService[service.id]
    }

    func isStopping(serviceID: String) -> Bool {
        stoppingServiceIDs.contains(serviceID)
    }

    /// Перечитывает контейнеры и образы. Вызывается после каждого действия и по
    /// кнопке «обновить»: под эмуляцией состояние меняется медленно и асинхронно.
    func refreshEngineState() async {
        // Тома читаются с диска и видны без движка; остальное — только от демона.
        reloadStoredVolumes()
        guard engineState == .ready else { return }
        guard let fetched = try? await host.containers() else { return }
        containers = fetched
        // Демон ответил — значит среда жива, и «на паузе» больше не правда.
        isSuspended = false
        saveCachedContainers()
        saveContainerRecords(fetched)
        if let fetchedVolumes = try? await host.volumes() {
            volumes = fetchedVolumes.sorted { $0.name < $1.name }
        }
        if let fetchedImages = try? await host.images() {
            let fromEngine = fetchedImages.filter { image in
                !deletingImageIDs.contains(image.id)
                    && !image.repoTags.contains(where: { tag in
                        deletingImageIDs.contains("tag:\(tag)")
                    })
            }
            // Строки движка — его правда; скачанные на iPhone дополняют список:
            // образ может лежать в хранилище и ещё не быть в движке. Идущие
            // загрузки движок не знает вовсе — их строки возвращаем сами, иначе
            // образ пропадает из списка на очередном обновлении.
            images = ImageCatalog.merge(stored: storedImages, engine: fromEngine) + downloadingRows
            knownImages = Set(fromEngine.flatMap { $0.repoTags })
                .union(storedImages.map(\.reference))
            saveCachedImages()
        } else if let retry = try? await host.images() {
            images = ImageCatalog.merge(stored: storedImages, engine: retry) + downloadingRows
            knownImages = Set(retry.flatMap { $0.repoTags })
                .union(storedImages.map(\.reference))
            saveCachedImages()
        }
        let alive = Set(fetched.map { $0.id })
        // Записи о запущенном держим только пока контейнер существует.
        running.removeAll { item in
            !alive.contains(item.containerID) && !stoppingServiceIDs.contains(item.id)
        }
        refreshReachability()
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
        guard !busyServiceIDs.contains(service.id) else { return }
        startTasks[service.id] = Task { [weak self] in
            await self?.startService(service)
            await MainActor.run { self?.startTasks[service.id] = nil }
        }
    }

    /// Отменяет запуск: пользователь передумал, пока шло скачивание или создание.
    ///
    /// Отмена останавливает только работу приложения. Уже созданный контейнер и
    /// его тома остаются в госте — убирать их отсюда нельзя: «передумал ждать»
    /// не значит «удали данные», и раньше именно так и происходило
    /// (`dropVolumes: true` без вопроса).
    func cancelStart(_ service: CatalogService) {
        // Участник ещё в очереди пакетного запуска: убираем его до старта,
        // освобождать слот не нужно — он его не занимал.
        if let queued = batchQueue.firstIndex(of: service.id) {
            batchQueue.remove(at: queued)
            batchServices[service.id] = nil
        }
        startTasks[service.id]?.cancel()
        startTasks[service.id] = nil
        servicePhases[service.id] = nil
        busyServiceIDs.remove(service.id)
        record("запуск отменён", for: service.id)
        note("контейнер \(service.title): запуск отменён")
        flash("Запуск отменён")
    }

    /// Запускает сервис: контейнер в госте и проброс порта в loopback.
    ///
    /// Два шага обязательны оба: docker публикует порт внутри гостя (`-p`),
    /// QEMU — на телефоне (`hostfwd`). Пока не сделан второй, `http://127.0.0.1`
    /// отвечает отказом, поэтому адрес появляется только после публикации.
    func startService(_ service: CatalogService) async {
        // Запусков может быть несколько сразу: каждый контейнер — своя
        // последовательность запросов к демону, и ждать чужой pull бессмысленно.
        guard !busyServiceIDs.contains(service.id) else { return }
        serviceError = nil
        busyServiceIDs.insert(service.id)
        // Фаза ставится сразу: между нажатием и первым запросом проходит время,
        // и карточка успевала показать «остановлен».
        servicePhases[service.id] = "запуск…"
        defer {
            busyServiceIDs.remove(service.id)
        }

        do {
            // Свежий снимок гостя: он нужен и для портов, и для имён. Один
            // запрос на запуск, а не по одному на каждый порт.
            let live = (try? await host.containers()) ?? containers
            let livePorts = Set(live.flatMap { $0.publicPorts })
            // «80» значит «тот же номер, если свободен, иначе ближайший»: держать
            // на телефоне тот же порт, что внутри контейнера, удобно — адрес
            // предсказуем, а занятый соседним сервисом получает соседний номер.
            var allocated = Set<Int>()
            var ports: [PortMapping] = []
            for raw in service.ports {
                var mapping = try PortMapping.parse(raw)
                if !raw.contains(":") {
                    mapping.hostPort = hostPort(
                        preferring: mapping.hostPort,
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
                bindings: bindings.mapValues { $0.containerID }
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
            let reference = service.imageReference
            let print = fingerprint(service)

            // Тот же контейнер, те же настройки — просто запускаем его. Иначе
            // терялись анонимные тома: аккаунты и данные внутри сервиса.
            if let binding = bindings[service.id],
               binding.fingerprint == print,
               containers.contains(where: { $0.id == binding.containerID }) {
                servicePhases[service.id] = "запускаю контейнер…"
                record("контейнер \(String(binding.containerID.prefix(12))): запускаю существующий (данные сохранятся)", for: service.id)
                try await host.startExisting(containerID: binding.containerID)
                if let port = service.ports.first, let mapping = try? PortMapping.parse(port) {
                    let hostPort = servicePorts[service.id] ?? mapping.hostPort
                    try? await host.publish(localPort: hostPort, guestPort: hostPort)
                    storePort(hostPort, for: service.id)
                    running.removeAll { $0.id == service.id }
                    running.append(
                        RunningService(
                            id: service.id,
                            title: service.title,
                            containerID: binding.containerID,
                            hostPort: hostPort,
                            url: URL(string: LocalNetwork.serviceURL(port: hostPort)
                                       ?? "http://127.0.0.1:\(hostPort)")
                        )
                    )
                }
                await refreshEngineState()
                servicePhases[service.id] = nil
                return
            }

            try Task.checkCancellation()
            servicePhases[service.id] = "создаю контейнер…"
            record("создаю контейнер \(name) из \(reference)", for: service.id)
            note("контейнер \(service.title): создаю")

            // Сначала просто создаём: образ может уже лежать в госте, и тогда в
            // сеть не идём вовсе. Если демон ответил «нет образа» — скачиваем и
            // повторяем. Кэш образов для этого решения не используется: он
            // бывает устаревшим и приводил к «образ не скачан» при живом образе.
            var containerID: String
            do {
                containerID = try await host.startService(
                    image: reference,
                    name: name,
                    ports: ports,
                    volumes: service.volumes,
                    environment: service.environment,
                    memoryMB: service.memoryLimitMB,
                    serviceID: service.id,
                    imagePresent: true,
                    replaceContainerID: replaceContainerID,
                    options: service.options
                )
            } catch {
                guard Self.isMissingImage(error) else { throw error }
                // Образа нет: не качаем молча, а спрашиваем. Пользователь мог
                // ошибиться в имени — тогда скачивание только добавит мусор.
                record("образа \(reference) нет в госте — спрашиваю про скачивание", for: service.id)
                // Архитектуру узнаём ещё до вопроса о скачивании: `amd64`-образ
                // тянется сотнями мегабайт и падает на старте сырым текстом
                // Docker. Отказ — словами и сразу, без похода в реестр за слоями.
                try await ensureImageRunsOnPhone(reference: reference)
                offerDownload(DownloadOffer(
                    reference: reference,
                    serviceID: service.id,
                    serviceTitle: service.title
                ))
                servicePhases[service.id] = nil
                return
            }

            // Пока качался образ и создавался контейнер, сервис могли удалить.
            // Тогда контейнер — сирота: он «всё равно запустился» и висел в
            // списке как «работает без сервиса», ни остановить, ни удалить
            // (жалоба владельца, 13.12). Убираем его сразу и молча выходим:
            // задача жизненного цикла не переживает свой объект.
            if Task.isCancelled || !allServices.contains(where: { $0.id == service.id }) {
                try? await host.removeService(containerID: containerID, dropVolumes: true)
                record("контейнер удалён во время запуска: контейнер убран", for: service.id)
                note("контейнер \(service.title): удалён во время запуска — контейнер убран")
                return
            }
            var hostPort: Int?
            var url: URL?
            if let mapping = ports.first(where: { $0.proto == .tcp }) {
                // Порт публикуется дважды: docker слушает его в госте, QEMU
                // пробрасывает в телефон на всех интерфейсах.
                try await host.publish(localPort: mapping.hostPort, guestPort: mapping.hostPort)
                hostPort = mapping.hostPort
                url = URL(string: LocalNetwork.serviceURL(port: mapping.hostPort)
                          ?? "http://127.0.0.1:\(mapping.hostPort)")
                storePort(mapping.hostPort, for: service.id)
                record("порт \(mapping.hostPort): телефон → гость", for: service.id)
                servicePhases[service.id] = "жду ответа контейнера…"
                if await probeReachability(serviceID: service.id, port: mapping.hostPort) {
                    record("контейнер отвечает на \(mapping.hostPort)", for: service.id)
                } else {
                    record("контейнер запущен, но не ответил на \(mapping.hostPort)", for: service.id)
                }
            }

            bindings[service.id] = ContainerBinding(containerID: containerID, fingerprint: print)
            saveBindings()
            running.removeAll { $0.id == service.id }
            running.append(
                RunningService(
                    id: service.id,
                    title: service.title,
                    containerID: containerID,
                    hostPort: hostPort,
                    url: url
                )
            )
            await refreshEngineState()
        } catch is CancellationError {
            note("контейнер \(service.title): запуск отменён")
        } catch {
            // Отмена своей же операции — не ошибка: молчим, тост покажет вызывающий.
            guard !Self.isCancellation(error) else {
                note("контейнер \(service.title): запуск отменён")
                servicePhases[service.id] = nil
                return
            }
            serviceError = "\(service.title): \(Self.reason(for: error))"
            record("ошибка: \(error)", for: service.id)
            note("контейнер \(service.title): ошибка — \(error)")
            fail("\(service.title): \(Self.reason(for: error))", error: error)
        }
        servicePhases[service.id] = nil
    }

    /// Образы, которые скачиваются прямо сейчас: имя образа → название сервиса.
    /// Показываются во вкладке «Образы» до того, как появятся в госте.
    /// Образ, который нужен сервису, но в госте его нет.
    struct MissingImage: Identifiable, Equatable {
        var reference: String
        var serviceTitle: String
        var id: String { reference }
    }

    struct Download: Equatable {
        /// Название сервиса, который начал скачивание. Пусто — скачали кнопкой.
        var serviceTitle: String
        var started: Date
        /// Последний снимок прогресса: байты, слои, фаза. Живёт здесь, в модели,
        /// а не во вьюхе: ушёл с вкладки и вернулся — видишь настоящий прогресс.
        var snapshot: PullProgress?
        /// Почему загрузка не удалась. Запись с причиной остаётся на месте:
        /// ошибка видна, пока человек её не закрыл или не повторил.
        var failure: String?
        /// Сервис, ради которого идёт загрузка. nil — скачали кнопкой: такую
        /// загрузку удаление контейнера не отменяет, она не его.
        var serviceID: String?
        /// Когда байты последний раз росли. По этой метке видно паузу: демон
        /// отдаёт байты пачками, и между ними процент не должен выглядеть
        /// зависшим.
        var bytesGrewAt: Date

        init(
            serviceTitle: String,
            started: Date,
            snapshot: PullProgress? = nil,
            failure: String? = nil,
            serviceID: String? = nil,
            bytesGrewAt: Date? = nil
        ) {
            self.serviceTitle = serviceTitle
            self.started = started
            self.snapshot = snapshot
            self.failure = failure
            self.serviceID = serviceID
            self.bytesGrewAt = bytesGrewAt ?? started
        }

        /// Идёт ли загрузка прямо сейчас (не закончилась отказом).
        var isRunning: Bool { failure == nil }

        /// Доля скачанного для индикатора. `nil` — размеры слоёв ещё неизвестны.
        /// Монотонность держит `apply(_:)`, а не вид.
        var progress: Double? {
            guard let snapshot, snapshot.hasBytes else { return nil }
            return snapshot.fraction
        }

        /// Байты не растут дольше порога, хотя идёт скачивание: процент
        /// показывать нечестно, надо назвать фазу.
        func isStalled(at now: Date) -> Bool {
            guard let snapshot else { return false }
            return snapshot.bytesAreStalled(now: now, since: bytesGrewAt)
        }

        /// Кто начал скачивание: словами, а не служебным «вручную».
        var sourceLabel: String {
            serviceTitle.isEmpty ? "по запросу" : "для «\(serviceTitle)»"
        }

        /// Принимает новый снимок прогресса.
        ///
        /// Проценты никогда не убывают: снимки сводятся по максимуму
        /// (`PullProgress.merged(with:)`). Рост знаменателя (нашли новые слои)
        /// не откатывает число — он отмечается как «размер уточняется». Новая
        /// попытка (`attempt`) — не откат, а явно новое состояние: она
        /// начинается с нуля честно.
        mutating func apply(_ next: PullProgress) {
            guard let current = snapshot else {
                snapshot = next
                bytesGrewAt = Date()
                return
            }
            let merged = current.merged(with: next)
            if merged.attempt != current.attempt || merged.downloadedBytes > current.downloadedBytes {
                bytesGrewAt = Date()
            }
            snapshot = merged
        }
    }

    private(set) var downloading: [String: Download] = [:]

    /// Передача скачанных на iPhone образов в движок: по одному, фоном, после
    /// того как среда стала `.ready`.
    ///
    /// Отдельно от `downloading`: скачивание — это сеть и хранилище, а здесь
    /// работает уже готовый демон и диск телефона. Смешивать их в одном
    /// индикаторе значит показывать «скачиваю» там, где ничего не качается.
    struct ImageLoad: Equatable {
        var reference: String
        /// Сколько образов ещё ждут очереди после этого.
        var remaining: Int
        var started: Date
        var progress: ImageLoadProgress?

        /// Доля отправленного для индикатора. `nil` — размер неизвестен.
        var fraction: Double? { progress?.fraction }

        /// Строка для вкладки «Образы»: что и сколько уже ушло.
        var title: String {
            var text = "Отдаю движку \(reference)"
            if let fraction {
                text += " · \(Int((fraction * 100).rounded())) %"
            }
            if remaining > 0 {
                let plural = RussianPlural.form(remaining, one: "образ", few: "образа", many: "образов")
                text += " · ещё \(remaining) \(plural)"
            }
            return text
        }
    }

    /// Идущая передача образа в движок. `nil` — ничего не передаётся.
    private(set) var imageLoad: ImageLoad?
    /// Задача передачи: по ней работает отмена.
    private var imageLoadTask: Task<Void, Never>?

    /// Строки «скачивается» для идущих загрузок.
    ///
    /// Список образов приходит от движка и из хранилища iPhone — про идущую
    /// загрузку не знает ни тот, ни другой. Поэтому её строку держим сами: образ
    /// не пропадает из списка, пока качается, и после завершения становится
    /// обычной строкой хранилища («скачан»).
    private var downloadingRows: [ImageSummary] {
        downloading.keys.sorted().map { reference in
            images.first { $0.id == "downloading-\(reference)" }
                ?? ImageSummary(id: "downloading-\(reference)", repoTags: [reference], sizeBytes: 0)
        }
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
    /// Привязка сервиса к его контейнеру. Нужна, чтобы при повторном запуске не
    /// создавать контейнер заново: вместе с ним пропадали анонимные тома, то есть
    /// аккаунты и настройки внутри сервиса.
    struct ContainerBinding: Codable, Equatable {
        var containerID: String
        var fingerprint: String
    }

    private(set) var bindings: [String: ContainerBinding] = [:]

    /// Порт на телефоне для сервиса: тот же номер, что внутри, если свободен,
    /// иначе ближайший свободный (`80` занят → `81` или `79`).
    ///
    /// Занятость — из последнего снимка контейнеров и из настроек сервисов, то
    /// есть из памяти. Под TCI один запрос списка контейнеров — это сетевой
    /// раунд-трип к демону в госте; на каждое нажатие в поле порта он и делал
    /// ввод невыносимым («слишком долго ищет свободные порты»). Снимок обновляют
    /// опрос карточки (раз в 15 с) и каждое действие.
    ///
    /// Отвечает мгновенно — без обращения к движку: правило — `PortPicker`.
    /// `extra` — свежий снимок контейнеров, когда он уже под рукой (запуск).
    func hostPort(
        preferring preferred: Int,
        avoiding taken: Set<Int> = [],
        serviceID: String? = nil,
        alsoOccupied extra: Set<Int> = []
    ) -> Int {
        var used = Set(containers.flatMap { $0.publicPorts })
        // Свой порт не считается занятым: сервис перезапускают на том же номере.
        used.formUnion(servicePorts.filter { $0.key != (serviceID ?? "") }.values)
        used.formUnion(taken)
        used.formUnion(extra)
        if let port = PortPicker.nearestFree(preferred: preferred, taken: used) {
            return port
        }
        // Рядом всё занято — далёкий порт из пула, как раньше.
        for port in 8000...9999 where !used.contains(port) {
            return port
        }
        var port = 10_000
        while used.contains(port) && port < 60_000 { port += 1 }
        return port
    }

    /// Отпечаток настроек: если он изменился, контейнер придётся пересоздать.
    private func fingerprint(_ service: CatalogService) -> String {
        [
            service.imageReference,
            service.resolvedName,
            service.ports.joined(separator: ","),
            service.volumes.joined(separator: ","),
            service.environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ","),
            String(service.memoryLimitMB),
            // Параметры входят в отпечаток: иначе «сохранил DNS, а контейнер
            // остался прежним» — молчаливая потеря настройки.
            Self.fingerprint(of: service.options)
        ].joined(separator: "|")
    }

    /// Отпечаток параметров: стабильный порядок ключей, чтобы один и тот же
    /// набор всегда давал одну строку.
    private static func fingerprint(of options: ContainerOptions?) -> String {
        guard let options, !options.isEmpty else { return "" }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(options) {
            return String(decoding: data, as: UTF8.self)
        }
        return options.assignedKeys.map(\.rawValue).joined(separator: ",")
    }

    private func saveBindings() {
        guard let url = GuestImage.guestDirectory()?.appendingPathComponent("bindings.json"),
              let data = try? JSONEncoder().encode(bindings) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private func loadBindings() {
        guard let url = GuestImage.guestDirectory()?.appendingPathComponent("bindings.json"),
              let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode([String: ContainerBinding].self, from: data) else { return }
        bindings = stored
    }

    /// Образы, которые удаляются прямо сейчас: демон отвечает секундами, и
    /// без этого списка обновление возвращало карточку («моргнула и вернулась»).
    private var deletingImageIDs: Set<String> = []

    /// Адрес сервиса в локальной сети, если порт уже опубликован.
    ///
    /// Это адрес для другого устройства и для системного браузера. Внутри
    /// приложения используется loopback — см. ``browserTarget(for:)``.
    func url(for service: CatalogService) -> URL? {
        guard let port = servicePorts[service.id] else { return nil }
        return URL(string: LocalNetwork.serviceURL(port: port) ?? ServiceAddress.loopback(port: port))
    }

    /// Окно просмотра для карточки: страница открывается по loopback, а для
    /// «Поделиться» остаётся адрес телефона в локальной сети, если он есть.
    func browserTarget(for card: ServiceCard) -> BrowserTarget? {
        guard let port = card.hostPort else { return nil }
        return browserTarget(id: card.id, title: card.title, port: port)
    }

    /// То же для экрана сервиса, где карточки под рукой нет.
    func browserTarget(for service: CatalogService) -> BrowserTarget? {
        guard let port = servicePorts[service.id] else { return nil }
        return browserTarget(id: service.id, title: service.title, port: port)
    }

    private func browserTarget(id: String, title: String, port: Int) -> BrowserTarget? {
        guard let loopback = URL(string: ServiceAddress.loopback(port: port)) else { return nil }
        let host = LocalNetwork.address()
        let external = ServiceAddress.hasExternalHost(host)
            ? URL(string: ServiceAddress.external(port: port, host: host))
            : nil
        return BrowserTarget(id: id, title: title, url: loopback, externalURL: external)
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
    private(set) var notifyExplanation: String?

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
        notifyExplanation = NotifySwitch
            .apply(enabled: notifyOnPause, permission: permission)
            .explanation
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
        guard case .pause = ScenePark.action(phase: .inactive, guest: engineState, parked: scenePark) else {
            return
        }
        isOnScreen = false
        note("неактивен: останавливаю гостя перед уходом в фон")
        Task { await parkGuest(unloadIfPauseFails: false) }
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
        isSuspended = true
        isOnScreen = false
        saveCachedContainers()
        saveCachedImages()
        browser.releaseAll()
        let working = cards.filter { $0.isRunning }.count
        PauseNotifier.notifyPaused(serviceCount: working)
        note("фон: Docker приостановлен, работающих контейнеров: \(working)")
        // Снимок состояния — здесь: убийство из переключателя приложений идёт
        // через фон, и следующий процесс продолжит с этого места, а не будет
        // грузить систему с нуля.
        Task { await captureSnapshotForRestore() }
        // У системы есть секунды на завершение работы, а не минуты: пауза —
        // это один запрос в QMP.
        guard case .pause(let unload) = ScenePark.action(
            phase: .background, guest: engineState, parked: scenePark
        ) else { return }
        Task { await parkGuest(unloadIfPauseFails: unload) }
    }

    /// Останавливает VCPU гостя, пока приложение не на экране.
    ///
    /// - Parameter unloadIfPauseFails: выгружать ли гостя, когда пауза не
    ///   удалась. В фоне — да (жечь CPU хуже, чем потерять контейнеры), в
    ///   `.inactive` — нет: пауза там обратима, а выгрузка нет.
    private func parkGuest(unloadIfPauseFails: Bool) async {
        // Ожидание демона в фоне не двигается, и строка «среда загружается ·
        // N с» замирает на числе, на котором приложение ушло в фон.
        stopDockerWait()
        // Передача образа встанет вместе с гостем: недоделанная загрузка врала
        // бы «отдаю», пока VCPU стоят.
        cancelImageLoad()
        guard engineState.canPark else { return }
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
                note("пауза отменена: экран вернулся")
                // Гость остался жив и всё ещё грузится, а опрос демона уже
                // отменён: возврат на экран его не перезапускает, потому что
                // паузы не было (`parkedInBackground == .none`).
                restartDockerWaitIfBooting()
                return
            }
            parkedInBackground = .paused
            // «Готова» в фоне — неправда: VCPU стоят, и демон не отвечает.
            // Счётчик подъёма остаётся на паузе (его заморозил `freezeBootTicker`
            // до паузы гостя) и продолжается после возврата.
            engineState = .paused
            note("гость на паузе")
        case .keptRunning:
            // Экран потерян, но приложение вот-вот вернётся (или это
            // `.inactive`): врать про «паузу» нельзя, а убивать контейнеры
            // ради этого — тем более. Чем кончилась каждая попытка — в журнал.
            logFailedPauses(outcome, limit: retry.attempts)
            note("пауза не удалась (\(outcome.lastError ?? "неизвестная ошибка")) — гость продолжает работать")
        case .unload:
            logFailedPauses(outcome, limit: retry.attempts)
            try? await host.stop()
            parkedInBackground = .unloaded
            engineState = .stopped
            dockerVersion = nil
            enginePhase = nil
            engineWaitingSeconds = nil
            // Гостя нет — числа ожидания тоже: подъём начнётся заново.
            bootTicker = nil
            note("фон: пауза не удалась после \(outcome.attempts) попыток (\(outcome.lastError ?? "неизвестная ошибка")) — Docker выгружен")
        }
    }

    /// Строки журнала о провалившихся попытках паузы: сколько было и чем
    /// кончилась каждая. Один отказ на `.inactive` — это одна строка ниже, без
    /// списка: повтор там не делается.
    private func logFailedPauses(_ outcome: BootResume.ParkRetry.Outcome, limit: Int) {
        guard outcome.failures.count > 1 else { return }
        for (index, failure) in outcome.failures.enumerated() {
            let next = index + 1 < outcome.failures.count ? " — повторяю" : ""
            note("пауза не удалась (\(failure)), попытка \(index + 1) из \(limit)\(next)")
        }
    }

    /// Вернулись на экран: сначала снимаем паузу, потом спрашиваем демон.
    /// Что показывать, решает ответ демона, а не догадка.
    func didReturnToForeground() async {
        PauseNotifier.clear()
        isSuspended = false
        isOnScreen = true

        switch ScenePark.action(phase: .active, guest: engineState, parked: scenePark) {
        case .resume:
            parkedInBackground = .none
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
                    // Гость ожил, но демону нужно ответить, прежде чем карточки
                    // снова станут «работает». Если не ответит — сработает
                    // ``BootWatch`` и экран честно позовёт перезапустить среду.
                    //
                    // Это возврат к живому гостю, а не подъём: демон отвечает
                    // за десятые доли секунды (замер 13.12 — 301 мс), и баннер
                    // загрузки на это время — мигание. Поэтому прогресс молчит
                    // ``BootBanner/quietMilliseconds``; не ответил за них —
                    // баннер появится сам, с секундами.
                    holdBootProgressAfterReturn()
                    engineState = .booting
                    dockerVersion = nil
                    note("возврат: гость снят с паузы")
                    waitForDocker()
                    return
                } catch {
                    lastError = "\(error)"
                    note("возврат: пауза не снялась (\(error)), попытка \(attempt + 1) из \(retry.attempts)")
                    guard retry.shouldRetry(afterFailedAttempt: attempt) else { break }
                    try? await Task.sleep(nanoseconds: UInt64(retry.delay * 1_000_000_000))
                }
            }
            // Пауза не снимается: QMP не принимает подключение, снять её нечем.
            // Один автоматический холодный перезапуск делает симптом
            // невидимым; если и он не поднял среду — честный отказ с кнопкой,
            // а не вечное «среда загружается» (замер 13.12: 20 минут без
            // единого запроса к демону).
            note("возврат: пауза не снялась после \(retry.attempts) попыток — Docker не отвечает")
            if await restartAutomaticallyIfAllowed() { return }
            engineState = .failed
            loadError = "Docker не снялся с паузы: \(lastError ?? "неизвестная ошибка"). Закройте приложение и откройте заново."
            enginePhase = nil
            engineWaitingSeconds = nil
            bootTicker = nil
            dockerVersion = nil
            note("возврат: пауза не снялась — Docker не поднялся, нужен перезапуск приложения")
            return
        case .restart:
            parkedInBackground = .none
            // Гостя выгрузили в фоне: возврат — это холодный старт. Иначе
            // среда осталась бы остановленной без объяснения почему.
            note("возврат: Docker был выгружен в фоне — поднимаю заново")
            await restart()
            return
        case .none, .pause:
            break
        }

        guard engineState == .ready else {
            // Среда ещё не готова — об этом говорит баннер над списком, но
            // огонь по демону должен идти: в сценарии «пауза отменилась
            // сама» его никто не возобновил, и ожидание не закончится никогда.
            restartDockerWaitIfBooting()
            return
        }
        await refreshEngineState()
    }

    private func storePort(_ port: Int, for serviceID: String) {
        servicePorts[serviceID] = port
        guard let url = GuestImage.guestDirectory()?.appendingPathComponent("ports.json"),
              let data = try? JSONEncoder().encode(servicePorts) else { return }
        try? data.write(to: url, options: .atomic)
    }

    private func loadPorts() {
        guard let url = GuestImage.guestDirectory()?.appendingPathComponent("ports.json"),
              let data = try? Data(contentsOf: url),
              let stored = try? JSONDecoder().decode([String: Int].self, from: data) else { return }
        servicePorts = stored
    }

    /// Задания скачивания образов: по ним работает кнопка «отменить».
    private var downloadTasks: [String: Task<Void, Never>] = [:]

    /// Скачивает образ по имени в отдельной задаче, чтобы скачивание можно было
    /// отменить. Отдельное действие: запуск контейнера работает с тем, что уже
    /// лежит в госте.
    func downloadImage(image raw: String, registry server: String = "") {
        let image = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let server = server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !image.isEmpty else { return }
        let reference = server.isEmpty ? image : "\(server)/\(image)"
        guard downloadTasks[reference] == nil else { return }

        downloading[reference] = Download(serviceTitle: "", started: Date())
        if !images.contains(where: { $0.repoTags.contains(reference) }) {
            images.insert(
                ImageSummary(id: "downloading-\(reference)", repoTags: [reference], sizeBytes: 0),
                at: 0
            )
        }

        downloadTasks[reference] = Task { [weak self] in
            guard let self else { return }
            do {
                // Образ качается напрямую из реестра в хранилище телефона, а не
                // через `dockerd`: при выключенной среде `docker pull` невозможен
                // (`connectedClient()` бросает `engineMissing`), а образ нужен.
                let stored = try await self.pullFromRegistry(reference: reference)
                self.knownImages.insert(reference)
                self.storedImages.removeAll { $0.reference == stored.reference }
                self.storedImages.append(stored)
                self.reloadStoredImages()
                self.saveCachedImages()
                self.note("образ \(reference): скачан на iPhone — в движок попадёт при запуске")
            } catch is CancellationError {
                self.note("образ \(reference): скачивание отменено")
            } catch {
                guard !Self.isCancellation(error) else {
                    self.note("образ \(reference): скачивание отменено")
                    self.downloading[reference] = nil
                    self.images.removeAll { $0.id == "downloading-\(reference)" }
                    self.downloadTasks[reference] = nil
                    return
                }
                self.note("образ \(reference): не скачался — \(error)")
                // Отказ не прячем: запись с причиной остаётся в модели, и блок
                // загрузки показывает её на любой вкладке с «Повторить».
                self.failDownload(reference, message: Self.downloadFailure(reference: reference, error: error))
                self.downloadTasks[reference] = nil
                await self.refreshEngineState()
                return
            }
            self.downloading[reference] = nil
            self.images.removeAll { $0.id == "downloading-\(reference)" }
            self.downloadTasks[reference] = nil
            await self.refreshEngineState()
        }
    }

    /// Скачивает образ в хранилище iPhone по OCI Distribution API.
    ///
    /// Движок здесь не участвует: `RegistryClient` сам ходит за токеном,
    /// манифестом и слоями, проверяет платформу (`amd64` отклоняется словами до
    /// скачивания) и контрольные суммы. Сеть — `URLSessionRegistryTransport`.
    private func pullFromRegistry(reference: String) async throws -> StoredImage {
        guard let layout = ImageStore.layout() else {
            throw RegistryError.badReference("хранилище на iPhone недоступно")
        }
        let client = RegistryClient(
            transport: URLSessionRegistryTransport(),
            availableBytes: { ImageStore.availableBytes() }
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
        if let draft = error as? ServiceDraftError { return draft.description }
        if let registry = error as? RegistryError { return registry.description }
        let reason = Self.reason(for: error)
        // `/distribution` молчал (закрытый реестр, старый API), а демон при
        // `platform=linux/arm64` не нашёл варианта: это тот же отказ по
        // архитектуре, и текст должен быть человеческим.
        if ImagePlatformInfo.isMissingARM64(reason) {
            return "образ «\(reference)» не запустится на iPhone: в реестре нет варианта arm64. "
                + "Возьми образ с arm64-сборкой — эмуляцию мы ещё не добавили"
        }
        return "Не удалось скачать \(reference): \(reason)"

    }

    /// Выполняет команду в контейнере: `/bin/sh -c <команда>`.
    func runCommand(containerID: String, command: String, shell: String = "/bin/sh") async -> String {
        let trimmed = command.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        do {
            let result = try await host.exec(containerID: containerID, command: [shell, "-c", trimmed])
            var text = result.output
            if result.exitCode != 0 {
                text += text.isEmpty ? "" : "\n"
                text += "[код возврата \(result.exitCode)]"
            }
            return text
        } catch {
            return "ошибка: \(error)"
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

        servicePhases[service.id] = "скачивание образа…"
        downloading[offer.reference] = Download(
            serviceTitle: offer.serviceTitle,
            started: Date(),
            serviceID: service.id
        )
        images.insert(
            ImageSummary(id: "downloading-\(offer.reference)", repoTags: [offer.reference], sizeBytes: 0),
            at: 0
        )
        do {
            // Архитектура — до скачивания: так же, как в `downloadImage`.
            // Иначе `amd64`-образ тянулся целиком ради сырого текста на старте.
            try await ensureImageRunsOnPhone(reference: offer.reference)
            try await host.pullImage(reference: offer.reference) { [weak self] snapshot in
                Task { @MainActor [weak self] in
                    self?.applyProgress(snapshot, to: offer.reference)
                }
            }
            knownImages.insert(offer.reference)
        } catch {
            servicePhases[offer.serviceID] = nil
            // Отмена — не ошибка: либо человек нажал «отменить», либо сервис
            // удалили, пока шла загрузка. Молчим, объяснять нечего.
            guard !Self.isCancellation(error) else {
                note("образ \(offer.reference): скачивание отменено")
                downloading[offer.reference] = nil
                images.removeAll { $0.id == "downloading-\(offer.reference)" }
                return
            }
            // Отказ остаётся в блоке загрузки с причиной: человек увидит, что
            // не так, и повторит, не разыскивая сообщение в журнале.
            failDownload(
                offer.reference,
                message: Self.downloadFailure(reference: offer.reference, error: error)
            )
            return
        }
        downloading[offer.reference] = nil
        images.removeAll { $0.id == "downloading-\(offer.reference)" }
        servicePhases[offer.serviceID] = nil

        // Пока шёл образ, сервис могли удалить: тогда запускать нечего, а
        // контейнер, созданный «вдогонку», стал бы сиротой с красной корзиной —
        // тем самым «удалился со второго раза». Загрузку в этом случае не
        // бросаем: образы общие, и остальным сервисам он нужен.
        guard !Task.isCancelled,
              allServices.contains(where: { $0.id == offer.serviceID }) else {
            note("образ \(offer.reference): скачан, но запускать нечего — контейнер удалён")
            return
        }

        start(service)
    }

    /// Новый снимок прогресса для записи загрузки.
    ///
    /// Снимок кладём через `Download.apply(_:)`: проценты в модели не убывают,
    /// даже если события пришли не по порядку (каждое идёт своей задачей).
    private func applyProgress(_ snapshot: PullProgress, to reference: String) {
        guard var download = downloading[reference] else { return }
        download.apply(snapshot)
        downloading[reference] = download
    }

    /// Загрузка не удалась: запись остаётся, причина — в ней.
    private func failDownload(_ reference: String, message: String) {
        guard var download = downloading[reference] else { return }
        download.failure = message
        downloading[reference] = download
        // Недокачанный образ в списке не нужен: место занимает блок загрузки.
        images.removeAll { $0.id == "downloading-\(reference)" || $0.id == "pending-\(reference)" }
    }

    /// Повтор после отказа: запись снимаем и начинаем честно с нуля.
    ///
    /// Если образ качали ради сервиса («Скачать и запустить»), повтор — это
    /// продолжение того же действия: контекст сервиса сохраняется, и после
    /// успеха сервис запускается. Иначе после «Повторить» блок писал бы «по
    /// запросу», а сервис, ради которого нажимали, так и стоял бы.
    func retryDownload(_ reference: String) {
        guard let failed = downloading[reference], failed.failure != nil else { return }
        downloading[reference] = nil
        if let serviceID = failed.serviceID,
           let service = allServices.first(where: { $0.id == serviceID }) {
            beginDownloadAndStart(
                DownloadOffer(
                    reference: reference,
                    serviceID: service.id,
                    serviceTitle: failed.serviceTitle.isEmpty ? service.title : failed.serviceTitle
                )
            )
            return
        }
        downloadImage(image: reference)
    }

    /// Человек прочитал причину и закрыл: запись об отказе убираем.
    func dismissDownloadFailure(_ reference: String) {
        guard downloading[reference]?.failure != nil else { return }
        downloading[reference] = nil
        images.removeAll { $0.id == "downloading-\(reference)" }
    }

    /// Отменяет скачивание образа: пользователь передумал ждать.
    ///
    /// `quiet` — отмена не по нажатию человека (например, удалили контейнер):
    /// итог уже назван в журнале, и тост «Скачивание отменено» был бы вторым
    /// голосом про то же самое.
    func cancelDownload(_ reference: String, quiet: Bool = false) {
        downloadTasks[reference]?.cancel()
        downloadTasks[reference] = nil
        downloading[reference] = nil
        images.removeAll { $0.id == "downloading-\(reference)" }
        note("образ \(reference): скачивание отменено")
        guard !quiet else { return }
        // Отмена без подтверждения и без алерта: человек только что нажал сам.
        flash("Скачивание отменено")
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
            downloading: Set(downloading.keys)
        ).map { MissingImage(reference: $0.reference, serviceTitle: $0.serviceTitle) }
    }

    /// Останавливает сервис: интерфейс меняется сразу, работа идёт в фоне.
    ///
    /// Под TCI демон отвечает на stop/remove десятки секунд, и раньше кнопка
    /// выглядела «мёртвой» — пользователь жал её снова и получал 409 «уже
    /// удаляется». Теперь первое нажатие сразу убирает контейнер из списков, а
    /// повторные нажатия отсекаются до конца операции.
    func stopService(_ service: CatalogService) async {
        // Второе нажатие, пока идёт остановка, — жёсткая: SIGKILL.
        if stoppingServiceIDs.contains(service.id) {
            guard let id = stoppingContainers[service.id] else { return }
            record("жёсткая остановка (SIGKILL)", for: service.id)
            try? await host.kill(containerID: id)
            return
        }

        let containerID = runningService(for: service)?.containerID
            ?? containerID(for: service)
        guard let containerID else { return }

        serviceError = nil
        stoppingServiceIDs.insert(service.id)
        stoppingContainers[service.id] = containerID
        running.removeAll { $0.id == service.id }
        containers.removeAll { $0.id == containerID }
        reachableServiceIDs.remove(service.id)
        record("останавливаю контейнер \(String(containerID.prefix(12)))", for: service.id)
        note("контейнер \(service.title): останавливаю в фоне")

        do {
            try await host.stopOnly(containerID: containerID, graceSeconds: 3)
            record("контейнер остановлен (данные сохранены)", for: service.id)
            note("контейнер \(service.title): остановлен")
        } catch {
            // Не уложился в три секунды — добиваем, чтобы не висело.
            record("SIGTERM не сработал за 3 с — добиваю SIGKILL", for: service.id)
            try? await host.kill(containerID: containerID)
        }
        stoppingServiceIDs.remove(service.id)
        stoppingContainers[service.id] = nil
        await refreshEngineState()
    }

    /// Добавляет пользовательский сервис: проверяет ввод, сохраняет на диск.
    /// Ошибки проверки возвращаются текстом — форма показывает их под полем.
    @discardableResult
    func addCustomService(_ draft: ServiceDraft) throws -> CatalogService {
        let service = try draft.makeService(id: "custom-\(UUID().uuidString.prefix(8).lowercased())")
        try validateName(of: service, ignoringID: nil)
        customServices.append(service)
        if !CustomServiceStore.save(customServices) {
            customServices.removeLast()
            throw ServiceDraftError.badEnvironment("не удалось сохранить список контейнеров на диск")
        }
        note("контейнер \(service.title): добавлен пользователем")
        return service
    }

    /// Имя контейнера не должно совпадать с именем другого сервиса.
    ///
    /// Два сервиса с одним именем — не косметика: запуск второго сносил
    /// контейнер первого, и карточки показывали один контейнер дважды.
    private func validateName(of service: CatalogService, ignoringID: String?) throws {
        guard let owner = ContainerName.conflictingService(
            for: service.resolvedName,
            among: allServices,
            ignoringID: ignoringID
        ) else { return }
        throw ServiceDraftError.nameTaken(service.resolvedName, owner.title)
    }

    /// Имена, которые копия взять не может: имена всех сервисов (включая
    /// клонируемый — копия не носит имя источника) и имена контейнеров,
    /// которые принадлежат другим сервисам.
    ///
    /// Считается на месте: между открытием шторки клонирования и нажатием
    /// «Клонировать» имя могли занять.
    private func takenContainerNames(excluding service: CatalogService) -> Set<String> {
        let owners = ownership
        var taken = Set(allServices.map { $0.resolvedName })
        for container in containers where owners.serviceByContainer[container.id] != service.id {
            taken.insert(container.displayName)
        }
        return taken
    }

    /// Предлагаемое имя клона: `<имя>-<id источника>-copy`.
    ///
    /// Токен — из id **источника**: видно, из какого контейнера сделана копия.
    /// Правила — в `CloneName` (ядро, покрыто тестами).
    func proposedCloneName(for service: CatalogService) -> String {
        CloneName.propose(
            root: service.containerName ?? Self.slug(service.title),
            sourceID: service.id,
            taken: takenContainerNames(excluding: service)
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
    /// второго контейнера.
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
            let port = PortPicker.nearestFree(
                preferred: preferred,
                taken: usedPorts.union(allocated)
            ) ?? preferred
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
            containerName: name,
            // Копия несёт параметры: иначе «клон с DNS» тихо терял бы DNS.
            options: service.options
        )
        let created = try addCustomService(draft)
        note("контейнер \(service.title): клонирован как \(name)")
        return created
    }

    /// Имя-основа для клона: только допустимые docker символы.
    private static func slug(_ text: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
        let slug = text.lowercased().filter { allowed.contains($0) }
        return slug.isEmpty ? "container" : slug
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

    /// Сбрасывает данные контейнера: удаляет его вместе с томами. Сам сервис
    /// остаётся в списке — следующий запуск создаст контейнер с чистого листа.
    func resetData(for service: CatalogService) async {
        guard let id = containerID(for: service) else {
            record("сбрасывать нечего: контейнера нет", for: service.id)
            return
        }
        record("сбрасываю данные: удаляю контейнер и его данные", for: service.id)
        try? await host.removeService(containerID: id, dropVolumes: true)
        bindings[service.id] = nil
        saveBindings()
        running.removeAll { $0.id == service.id }
        servicePorts[service.id] = nil
        await refreshEngineState()
    }

    /// Обновляет пользовательский сервис.
    ///
    /// Править можно только остановленный: конфигурация контейнера в docker
    /// неизменяема, для новых значений его пришлось бы пересоздавать — это уже
    /// не «правка», а другой запуск, и решать его должен пользователь. Поэтому
    /// запрет называет причину словами, а не просто гасит кнопку.
    func updateCustomService(id: String, draft: ServiceDraft) throws {
        guard let index = customServices.firstIndex(where: { $0.id == id }) else {
            throw ServiceDraftError.badEnvironment("контейнер не найден")
        }
        let state = runtimeState(serviceID: id)
        guard state.allowsSettingsEdit else {
            throw ServiceDraftError.badEnvironment(
                "контейнер \(state.title) — сначала останови его: docker не меняет настройки живого контейнера"
            )
        }
        let updated = try draft.makeService(id: id)
        try validateName(of: updated, ignoringID: id)
        let previous = customServices[index]
        customServices[index] = updated
        guard CustomServiceStore.save(customServices) else {
            customServices[index] = previous
            throw ServiceDraftError.badEnvironment("не удалось сохранить список контейнеров на диск")
        }
        note("контейнер \(updated.title): изменён")
    }

    /// Удаляет пользовательский сервис. Тома в госте остаются: удаляется только
    /// рецепт, а не данные.
    func deleteCustomService(id: String) {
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
                title: service.title,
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
        servicePorts[service.id] = nil
        bindings[service.id] = nil
        running.removeAll { $0.id == service.id }
        reachableServiceIDs.remove(service.id)
        servicePhases[service.id] = nil
        saveBindings()
        _ = CustomServiceStore.save(customServices)
        pruneGroups()
        note("контейнер \(service.title): удалён из списка")
    }

    /// Возвращает запись сервиса, если контейнер удалить не удалось.
    private func restoreService(_ service: CatalogService) {
        guard !allServices.contains(where: { $0.id == service.id }) else { return }
        customServices.append(service)
        _ = CustomServiceStore.save(customServices)
        pruneGroups()
        note("контейнер \(service.title): возвращён в список — контейнер не удалился")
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
        // Предложение скачать образ для этого сервиса больше не нужно.
        downloadOffers.removeAll { $0.serviceID == serviceID }
        // Загрузка, которая шла ради этого сервиса: останавливаем только если
        // образ не нужен остальным — образы общие.
        let remaining = allServices.filter { $0.id != serviceID }.map { $0.imageReference }
        let ownDownloads = downloading.compactMap { reference, download in
            download.serviceID == serviceID ? reference : nil
        }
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
        note("группа \(valid): создана, участников \(serviceIDs.count)")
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
        note("группа \(group.name): удалена")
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
        for service in services {
            guard !busyServiceIDs.contains(service.id),
                  !hasLiveContainer(service.id),
                  !batchQueue.contains(service.id) else { continue }
            batchQueue.append(service.id)
            batchServices[service.id] = service
            servicePhases[service.id] = "в очереди"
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
            startTasks[service.id] = Task { [weak self] in
                await self?.startService(service)
                await MainActor.run { [weak self] in
                    guard let self else { return }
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
            return text.isEmpty ? "контейнер пока ничего не печатал" : text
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
                bindings: bindings.mapValues { $0.containerID }
            )
            containerID = owners.containerByService[service.id]
        }
        guard let containerID else {
            return "контейнер не найден: он не запущен"
        }
        do {
            let text = try await host.logs(containerID: containerID, tail: tail)
            return text.isEmpty ? "контейнер пока ничего не печатал" : text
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
        "Не удалось получить логи. " + reason(for: error)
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
        launchLog.removeAll()
        pendingRunLines.removeAll()
        dockerAPILog = []
        // Отметки «очищено» по файлам QEMU больше не нужны: журналы запусков
        // удалены целиком, а новые файлы начнутся с нуля.
        if let url = Self.logCutsURL { try? FileManager.default.removeItem(at: url) }
        guestLog.notice("журналы запусков удалены")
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
        lines.append("— бандл —")
        for name in [GuestImage.kernelAsset, GuestImage.compressedAsset,
                     GuestImage.dataStreamAsset, GuestImage.dataMapAsset] {
            if let url = Bundle.main.url(forResource: name, withExtension: nil) {
                let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                lines.append("\(name): \(size / 1_000_000) МБ")
            } else {
                lines.append("\(name): НЕТ В БАНДЛЕ")
            }
        }

        lines.append("— декодер —")
        if let url = Bundle.main.url(forResource: GuestImage.compressedAsset, withExtension: nil) {
            do {
                let reader = try InflateReader(url: url)
                var produced = 0
                for _ in 0..<4 {
                    guard let piece = try reader.read(upTo: 1 << 20) else { break }
                    produced += piece.count
                }
                reader.close()
                lines.append("первые \(produced) байт из потока")
            } catch {
                lines.append("ошибка: \(error)")
            }
        } else {
            lines.append("пропущено: нет образа")
        }

        if let log = GuestImage.guestDirectory()?.appendingPathComponent("qemu.log"),
           let text = try? String(contentsOf: log, encoding: .utf8), !text.isEmpty {
            lines.append("— qemu.log —")
            lines.append(contentsOf: text.split(separator: "\n").suffix(6).map(String.init))
        }

        lines.append("— файлы Docker —")
        lines.append(contentsOf: GuestImage.describeContents())
        return lines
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
        guestStatus = removed.isEmpty ? "сбрасывать нечего" : "сброшена"
        guestLog.notice(
            "сброс: снято \(removed.joined(separator: ", "), privacy: .public); диск данных не тронут"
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
        guestStatus = "подготовка…"
        guestLog.notice("подготовка Docker начата")
        let started = Date()
        let status = await Task.detached(priority: .userInitiated) { () -> String in
            do {
                _ = try GuestImage.kernelURL()
                let system = try GuestImage.diskURL()
                let data = try GuestImage.dataDiskURL()
                let systemMB = Double((try? FileManager.default.attributesOfItem(atPath: system.path)[.size] as? NSNumber)??.int64Value ?? 0) / 1_000_000
                let dataMB = Double((try? data.resourceValues(forKeys: [.fileAllocatedSizeKey]).fileAllocatedSize) ?? 0) / 1_000_000
                let seconds = Date().timeIntervalSince(started)
                return String(
                    format: "готова за %.1f с: система %.0f МБ, данные %.0f МБ",
                    seconds, systemMB, dataMB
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
        stopDockerWait()
        cancelImageLoad()
        try? await host.stop()
        // Что QEMU успел сказать перед выходом — в журнал этого запуска, пока
        // файл ещё не переписан следующим.
        appendEngineLog()
        runLog.end(.manual)
        parkedInBackground = .none
        engineState = .stopped
        dockerVersion = nil
        bootTicker = nil
    }

    func changeResources(memoryMB: Int, cpus: Int) {
        budget = SectionBudget(guestMemoryMB: memoryMB)
        engineState = .preparing
        dockerVersion = nil
        // Смена ресурсов — новый подъём, то есть и новый счётчик секунд.
        bootTicker = nil
        stopDockerWait()
        // Смена ресурсов — пересоздание среды, то есть новый подъём движка.
        beginRun("перезапуск с новыми ресурсами")
        Task {
            try? await host.restart(budget: budget, cpus: cpus)
            // Та же дорога, что и при первом запуске: «готова» — только после
            // ответа демона.
            engineState = .booting
            waitForDocker()
        }
    }
}

extension DeviceProfile {
    static var current: DeviceProfile {
        let memory = ProcessInfo.processInfo.physicalMemory
        let version = Int(ProcessInfo.processInfo.operatingSystemVersion.majorVersion)
        return DeviceProfile(
            totalRAMBytes: Int64(memory),
            osMajorVersion: version,
            modelIdentifier: "unknown"
        )
    }
}