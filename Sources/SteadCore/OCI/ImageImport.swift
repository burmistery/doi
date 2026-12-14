// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Что делать с образом, который нужен контейнеру.
///
/// Три случая и только три: образ уже в демоне, образ лежит в хранилище iPhone
/// и его надо импортировать, образа нет нигде. До `t_969daa28` проверка знала
/// только демон, поэтому скачанный на iPhone образ при запуске контейнера снова
/// «предлагался к скачиванию».
public enum ImageImportPlan: Equatable, Sendable {
    /// Образ в демоне — запускаем сразу.
    case present
    /// Образ в хранилище iPhone, но не в демоне — импортировать (`docker load`).
    case importFromStore
    /// Образа нет нигде — единственный случай, когда предлагаем скачать.
    case download
}

/// Что происходит с импортом конкретного образа прямо сейчас.
public enum ImageImportState: Equatable, Sendable {
    /// Импорт не начинался (или ждёт старта среды).
    case idle
    /// Идёт `docker load`.
    case importing
    /// `docker load` закончился и `docker image inspect` подтвердил образ.
    case loaded
    /// Импорт не удался: причина словами, человеку показывается с «Повторить импорт».
    case failed(reason: String)
}

/// Честный статус образа для интерфейса: он и подпись, и решение о кнопках.
///
/// Статус — производная от наблюдаемого состояния (что ответил демон, что лежит
/// в хранилище, что происходит с импортом), а не сохранённый флаг: иначе UI
/// показывал бы «в хранилище» для образа, который уже загружен, и наоборот.
///
/// Здесь же два признака места — «в хранилище» и/или «в Docker» (`t_7d63356c`):
/// раздел «Образы» показывает всё, что реально доступно, и одна строка может
/// лежать сразу в двух местах. Подпись и признаки — одна модель, а не третья
/// реализация рядом с импортом.
public struct ImageStatus: Equatable, Sendable {
    public enum Phase: Equatable, Sendable {
        /// Нет ни в демоне, ни в хранилище.
        case missing
        /// Лежит в хранилище iPhone, в демоне его нет.
        case stored
        /// Идёт импорт в демон.
        case importing
        /// Подтверждён в демоне.
        case loaded
        /// Импорт не удался.
        case importFailed
    }

    public var phase: Phase
    /// Подпись для строки списка. `nil` — говорить нечего (образа нет нигде).
    public var title: LocalizedMessage?
    /// Причина отказа импорта — только у `.importFailed`.
    public var failureReason: String?
    /// Образ лежит в хранилище iPhone.
    public var inStore: Bool
    /// Образ есть в Docker.
    public var inDocker: Bool

    public init(
        phase: Phase,
        title: LocalizedMessage?,
        failureReason: String? = nil,
        inStore: Bool = false,
        inDocker: Bool = false
    ) {
        self.phase = phase
        self.title = title
        self.failureReason = failureReason
        self.inStore = inStore
        self.inDocker = inDocker
    }

    /// Предложение скачать — единственный случай, когда образа нет нигде.
    public var canDownload: Bool { phase == .missing }
    /// «Повторить импорт» — только после отказа импорта.
    public var canRetryImport: Bool { phase == .importFailed }
    /// Импорт уже идёт: второй раз его не запускаем.
    public var isImporting: Bool { phase == .importing }

    /// Признаки места словами: «в хранилище», «в Docker» или оба.
    /// `nil` — образа нет нигде.
    public var presence: LocalizedMessage? {
        ImageStatus.presence(inStore: inStore, inDocker: inDocker)
    }

    /// Те же слова без строки списка: ими пользуются и правила, и интерфейс.
    public static func presence(inStore: Bool, inDocker: Bool) -> LocalizedMessage? {
        switch (inStore, inDocker) {
        case (true, true): return .text("images.presence.both")
        case (true, false): return .text("images.presence.store")
        case (false, true): return .text("images.presence.docker")
        case (false, false): return nil
        }
    }
}

/// Правила «где образ и что с ним делать». Ядро без SwiftUI и без движка —
/// поэтому три случая проверки запускаются тестами на Linux.
public enum ImageImport {
    /// Развилка запуска контейнера.
    ///
    /// Порядок важен: демон — первый источник правды. Если он образ подтвердил,
    /// импортировать нечего, даже когда в хранилище лежит та же ссылка. И
    /// наоборот: непустое хранилище — это уже не повод предлагать скачивание.
    public static func plan(
        reference: String,
        engine: Set<String>,
        stored: Set<String>
    ) -> ImageImportPlan {
        // Сравнение — по канонической ссылке, а не строкой: `codercom/code-server`
        // и `codercom/code-server:latest` — один образ, и второй загрузки быть не
        // должно (`t_322a4e89`).
        let wanted = ImageName.key(reference)
        if engine.contains(where: { ImageName.key($0) == wanted }) { return .present }
        if stored.contains(where: { ImageName.key($0) == wanted }) { return .importFromStore }
        return .download
    }

    /// Имя, под которым образ лежит в хранилище iPhone: то же правило сравнения,
    /// что в ``plan(reference:engine:stored:)``.
    ///
    /// Нужно вызывающему: импорт (`docker load`) ищет архив в индексе по тому
    /// написанию, которое записано при скачивании, а не по канонической ссылке.
    public static func storedSpelling(of reference: String, in stored: [String]) -> String? {
        let wanted = ImageName.key(reference)
        return stored.first { ImageName.key($0) == wanted }
    }

    /// Статус строки списка образов.
    ///
    /// Отказ импорта не перекрывает «есть в демоне»: если образ всё-таки
    /// загрузился, статус честный «загружен», а старая ошибка — история.
    /// Импорт в процессе тоже старше хранилища: иначе строка говорила бы
    /// «в хранилище», пока идёт `docker load`.
    public static func status(
        reference: String,
        engine: Set<String>,
        stored: Set<String>,
        importState: ImageImportState = .idle
    ) -> ImageStatus {
        let wanted = ImageName.key(reference)
        return status(
            reference: reference,
            inStore: stored.contains(where: { ImageName.key($0) == wanted }),
            inDocker: engine.contains(where: { ImageName.key($0) == wanted }),
            importState: importState
        )
    }

    /// То же по признакам места строки списка: они уже посчитаны при сведении
    /// хранилища и движка (`ImageCatalog.merge`), и второй раз гадать по тегам
    /// незачем.
    public static func status(
        reference: String,
        inStore: Bool,
        inDocker: Bool,
        importState: ImageImportState = .idle
    ) -> ImageStatus {
        if inDocker {
            // В Docker образ есть — значит, запускать можно сразу; подпись
            // называет место (одно или оба), а не действие.
            return ImageStatus(
                phase: .loaded,
                title: ImageStatus.presence(inStore: inStore, inDocker: true),
                inStore: inStore,
                inDocker: true
            )
        }
        switch importState {
        case .failed(let reason):
            return ImageStatus(
                phase: .importFailed,
                // Причина — ответ Docker как есть; переводится только фраза.
                title: LocalizedMessage("images.import.failed", .text(reason)),
                failureReason: reason,
                inStore: inStore,
                inDocker: false
            )
        case .importing:
            return ImageStatus(
                phase: .importing,
                title: .text("status.importing.image"),
                inStore: inStore,
                inDocker: false
            )
        case .idle, .loaded:
            // `.loaded` без образа в демоне — рассинхрон (образ удалили из
            // Docker руками). Правду говорит демон: образ снова в хранилище.
            break
        }
        guard inStore else {
            return ImageStatus(phase: .missing, title: nil)
        }
        return ImageStatus(
            phase: .stored,
            title: .text("images.presence.store"),
            inStore: true,
            inDocker: false
        )
    }

    /// Что импортировать сразу после готовности среды.
    ///
    /// Берём всё, что лежит в хранилище и чего нет в демоне. Отказ прошлой
    /// попытки не повторяем здесь: его повторяет человек кнопкой. Среда
    /// запустилась заново — это новая попытка, и снимать `failed` должен тот,
    /// кто её начал (`AppModel`), а не этот расчёт: правило про очередь не
    /// должно само решать, когда прощать ошибку.
    public static func queuedForEngineStart(
        references: [String],
        engine: Set<String>,
        states: [String: ImageImportState] = [:]
    ) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for reference in references {
            // Ключ — каноническая ссылка: `nginx` и `nginx:latest` в очередь не
            // встают дважды (`t_322a4e89`).
            let key = ImageName.key(reference)
            guard seen.insert(key).inserted else { continue }
            guard !engine.contains(where: { ImageName.key($0) == key }) else { continue }
            switch states[reference] {
            case .importing?, .failed?:
                continue
            case .idle?, .loaded?, nil:
                result.append(reference)
            }
        }
        return result
    }
}
