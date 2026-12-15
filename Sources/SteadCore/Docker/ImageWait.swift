// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Сервис ждёт свой образ: в Docker его ещё нет, и это не ошибка запуска.
///
/// Владелец: «когда я создал контейнер без образа — он выдал ОШИБКУ, а не
/// предупреждение, и не захотел дальше запускаться без пересоздания
/// контейнера». Поэтому отсутствие образа — отдельное состояние карточки
/// («ждёт образ» / «образ подготавливается»), а не «Не удалось запустить» с
/// «Пересоздать» и «Сбросить состояние».
///
/// Когда образ появился в Docker, ожидание заканчивается запуском без
/// пересоздания контейнера: контейнера ещё нет, терять нечего.
public struct ImageWait: Equatable, Sendable {
    /// Откуда придёт образ.
    public enum Stage: String, Equatable, Sendable {
        /// Образа нет в Docker: он скачивается из реестра или будет скачан по
        /// нажатию (предложение «Скачать и запустить»).
        case downloading
        /// Образ уже в хранилище телефона — подключается/импортируется в Docker.
        case preparing
    }

    /// Ссылка на образ, как её показывает сервис.
    public var reference: String
    public var stage: Stage
    /// Когда началось ожидание: по нему видно, что оно не мгновенное.
    public var since: Date

    public init(reference: String, stage: Stage, since: Date = Date()) {
        self.reference = reference
        self.stage = stage
        self.since = since
    }

    /// Строка состояния карточки. Прогресс (сколько скачано, этап импорта)
    /// показывает экран своими средствами, здесь — только само ожидание.
    public var title: LocalizedMessage {
        switch stage {
        case .downloading: return .text("card.status.waitingImage")
        case .preparing: return .text("card.status.preparingImage")
        }
    }
}

/// Правила ожидания образа — без SwiftUI и без движка: проверяются тестом на
/// Linux, без телефона.
public enum ImageWaitRules {
    /// Демон сказал «образа нет» — в каком бы виде он это ни сказал.
    ///
    /// Раньше распознавались только `no such image` и русское «не скачал», а
    /// английский текст хоста (`image … was not downloaded`) доходил до
    /// карточки как «the cause is in Details».
    public static func isMissingImage(_ error: Error) -> Bool {
        let text = "\(error)".lowercased()
        return text.contains("no such image")
            || text.contains("не скачал")
            || text.contains("not downloaded")
            || text.contains("no such container image")
    }

    /// Какое ожидание начинается, когда демон ответил «образа нет».
    ///
    /// `nil` — образ уже в Docker: ждать нечего, это не состояние ожидания.
    /// Образ в хранилище — «образ подготавливается» (импорт/подключение), образа
    /// нет нигде — «ждёт образ» (скачивание или предложение скачать). Прогресс
    /// активной загрузки или импорта карточка показывает отдельно, из тех же
    /// записей, что и вкладка «Образы».
    public static func begin(
        reference: String,
        engine: Set<String>,
        stored: Set<String>,
        at now: Date = Date()
    ) -> ImageWait? {
        switch ImageImport.plan(reference: reference, engine: engine, stored: stored) {
        case .present:
            return nil
        case .importFromStore:
            return ImageWait(reference: reference, stage: .preparing, since: now)
        case .download:
            return ImageWait(reference: reference, stage: .downloading, since: now)
        }
    }

    /// Чем ожидание кончается, когда состояние Docker перечитано.
    public enum Next: Equatable, Sendable {
        /// Образа ещё нет — ждём дальше с тем же ожиданием.
        case stillWaiting(ImageWait)
        /// Образ появился в Docker — запускать без пересоздания контейнера.
        case startNow
    }

    /// Правило перехода: появился образ в Docker — запуск; нет — ждём.
    ///
    /// Сравнение — по канонической ссылке (`foo` ≡ `foo:latest`), как и везде
    /// при сверке образов.
    public static func next(_ wait: ImageWait, engine: Set<String>) -> Next {
        let wanted = ImageName.key(wait.reference)
        if engine.contains(where: { ImageName.key($0) == wanted }) {
            return .startNow
        }
        return .stillWaiting(wait)
    }

    /// Ждать ли ещё: та же проверка, что ``next(_:engine:)``, но одним флагом.
    public static func isReady(_ wait: ImageWait, engine: Set<String>) -> Bool {
        next(wait, engine: engine) == .startNow
    }
}
