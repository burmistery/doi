// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// «Менялось ли состояние машины с момента последнего снимка».
///
/// Флаг нужен потому, что запись состояния — это 350 МБ на флеш и 4–5 с
/// остановленных VCPU. Владелец поймал обратное на живом прогоне: сразу после
/// `snapshot.restore` приложение снова снимало состояние, хотя снимок только
/// что был и ничего не произошло. Перезапись того же самого не даёт ничего,
/// кроме износа флеша и задержки на каждом старте.
///
/// «Состояние изменилось» — это **действие**, а не время: запуск и остановка
/// контейнера, скачивание и удаление образа, создание и удаление тома, команда
/// в контейнере, правка настроек сервиса. Таймер сюда не годится: гость пишет
/// логи и без пользователя, и «прошло N секунд» означало бы запись на каждом
/// уходе в фон.
///
/// Флаг живёт только в памяти: после убийства процесса правды о том, менялось
/// ли состояние, нет ни у кого. Поэтому новый процесс начинает с `isDirty ==
/// true` — лишняя запись дешевле, чем пропущенная.
public struct SnapshotFreshness: Equatable, Sendable {
    /// Чем именно изменили состояние — для журнала и разбора.
    public enum Change: String, Equatable, Sendable {
        /// Запуск, остановка, удаление или пересоздание контейнера.
        case containers
        /// Скачивание или удаление образа.
        case images
        /// Создание, сброс или удаление тома.
        case volumes
        /// Правка настроек сервиса — следующий контейнер будет другим.
        case settings
        /// Команда внутри контейнера: гость выполнил работу и записал её.
        case command

        /// Слова для журнала: `snapshot.save: начинаю — …` их не повторяет, но
        /// в разборе видно, чем именно состояние изменили.
        public var message: LocalizedMessage {
            switch self {
            case .containers: return .text("journal.snapshot.change.containers")
            case .images: return .text("journal.snapshot.change.images")
            case .volumes: return .text("journal.snapshot.change.volumes")
            case .settings: return .text("journal.snapshot.change.settings")
            case .command: return .text("journal.snapshot.change.command")
            }
        }
    }

    /// Состояние изменено после последнего удачного снимка.
    public private(set) var isDirty: Bool
    /// Последнее изменение: `nil` — либо снимка ещё не было, либо после него
    /// ничего не делали.
    public private(set) var lastChange: Change?

    public init(isDirty: Bool = true, lastChange: Change? = nil) {
        self.isDirty = isDirty
        self.lastChange = isDirty ? lastChange : nil
    }

    /// Состояние изменили: следующий уход в фон обязан перезаписать снимок.
    public mutating func changed(_ change: Change) {
        isDirty = true
        lastChange = change
    }

    /// Снимок снят и лёг на диск: до следующего действия писать нечего.
    public mutating func saved() {
        isDirty = false
        lastChange = nil
    }
}

/// Правило «снимать состояние машины или нет».
///
/// Чистая функция: на вход — повод и факты (менялось ли состояние, лежит ли
/// снимок на диске), на выход — решение и строка журнала. Поэтому «почему
/// записи не было» проверяется тестом, а не прогоном на телефоне.
///
/// Поводы ровно те, что назвал владелец: холодный старт (базовой точки ещё
/// нет), возврат после восстановления (снимок только что был — писать нечего)
/// и уход в фон при закрытии.
public enum SnapshotSavePolicy {
    public enum Origin: Equatable, Sendable {
        /// Движок впервые ответил после **холодного** старта: снимка нет вовсе.
        case coldBoot
        /// Движок ответил после `snapshot.restore`: состояние уже на диске.
        case restored
        /// Приложение уходит в фон или закрывается.
        case leavingScreen
    }

    public struct Decision: Equatable, Sendable {
        /// Снимать ли состояние.
        public var saves: Bool
        /// Строка журнала о пропуске. `nil` — пропускать нечего или причина уже
        /// названа вызывающим (`snapshot.save: начинаю — …`).
        public var journalLine: LocalizedMessage?

        public init(saves: Bool, journalLine: LocalizedMessage? = nil) {
            self.saves = saves
            self.journalLine = journalLine
        }
    }

    /// - Parameters:
    ///   - origin: почему вообще встал вопрос о съёмке.
    ///   - freshness: менялось ли состояние после последнего снимка.
    ///   - snapshotOnDisk: лежит ли готовый снимок (`vmstate.bin` + манифест).
    ///     После восстановления его нет намеренно: файл состояния одноразовый и
    ///     удаляется сразу после загрузки, поэтому уход в фон обязан записать
    ///     новый — иначе следующий старт будет холодным.
    public static func decide(
        origin: Origin,
        freshness: SnapshotFreshness,
        snapshotOnDisk: Bool
    ) -> Decision {
        switch origin {
        case .coldBoot:
            // Базовой точки нет по определению: холодный старт — это и есть
            // первый запуск или сброс состояния.
            return Decision(saves: true)
        case .restored:
            // Снимок только что восстановили — перезаписывать его сразу значит
            // писать те же 350 МБ на каждом старте. Запись будет при уходе в
            // фон (и только если состояние к тому времени изменилось).
            return Decision(saves: false, journalLine: SnapshotJournal.saveSkippedRestored())
        case .leavingScreen:
            if freshness.isDirty || !snapshotOnDisk {
                return Decision(saves: true)
            }
            return Decision(saves: false, journalLine: SnapshotJournal.saveSkippedUnchanged())
        }
    }
}
