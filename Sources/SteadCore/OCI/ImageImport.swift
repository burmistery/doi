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
    /// Подпись для строки списка. `nil` — говорить нечего (образ только в демоне).
    public var title: String?
    /// Причина отказа импорта — только у `.importFailed`.
    public var failureReason: String?

    public init(phase: Phase, title: String?, failureReason: String? = nil) {
        self.phase = phase
        self.title = title
        self.failureReason = failureReason
    }

    /// Предложение скачать — единственный случай, когда образа нет нигде.
    public var canDownload: Bool { phase == .missing }
    /// «Повторить импорт» — только после отказа импорта.
    public var canRetryImport: Bool { phase == .importFailed }
    /// Импорт уже идёт: второй раз его не запускаем.
    public var isImporting: Bool { phase == .importing }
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
        if engine.contains(reference) { return .present }
        if stored.contains(reference) { return .importFromStore }
        return .download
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
        if engine.contains(reference) {
            // Про образ, который просто лежит в демоне, говорить нечего.
            return ImageStatus(
                phase: .loaded,
                title: stored.contains(reference) ? "загружен в Docker" : nil
            )
        }
        switch importState {
        case .failed(let reason):
            return ImageStatus(phase: .importFailed, title: "ошибка импорта: \(reason)", failureReason: reason)
        case .importing:
            return ImageStatus(phase: .importing, title: "импортирую образ…")
        case .idle, .loaded:
            // `.loaded` без образа в демоне — рассинхрон (образ удалили из
            // Docker руками). Правду говорит демон: образ снова в хранилище.
            break
        }
        guard stored.contains(reference) else {
            return ImageStatus(phase: .missing, title: nil)
        }
        return ImageStatus(phase: .stored, title: "в хранилище")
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
            guard seen.insert(reference).inserted else { continue }
            guard !engine.contains(reference) else { continue }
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
