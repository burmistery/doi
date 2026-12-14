// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Критическая секция движка: операция, которую нельзя разрывать паузой.
///
/// Пауза (`QMP stop`) посреди `qemu_init`, `docker load` или скачивания
/// оставляет систему в половинчатом состоянии: импорт рвётся с «связь с Docker
/// пропала», а поднятый после паузы гость начинает загрузку заново. Поэтому
/// уход в фон не ставит паузу сразу, а откладывает её до конца секции; если
/// секция — импорт, её на уходе в фон явно отменяют и повторяют при возврате.
public enum CriticalSection: String, CaseIterable, Equatable, Hashable, Sendable {
    /// Подъём движка: распаковка, `qemu_init` и ожидание `dockerd`.
    case engineStart = "engine-start"
    /// `docker load` образа из хранилища телефона в гостя.
    case imageImport = "image-import"
    /// Скачивание образа из реестра.
    case imageDownload = "image-download"
    /// Съёмка состояния машины в файл (`migrate`).
    case snapshotSave = "snapshot-save"

    /// Запрещает ли эта секция паузу гостя.
    public var blocksPause: Bool {
        switch self {
        case .engineStart, .imageImport, .imageDownload, .snapshotSave:
            return true
        }
    }
}

/// Учёт активных критических секций.
///
/// Секции вложены (например, базовая точка снимается во время подъёма), поэтому
/// хранится не флаг, а счётчик на каждую секцию: преждевременный `end` одной
/// секции не снимет запрет другой.
public struct CriticalSections: Equatable, Sendable {
    private var depth: [CriticalSection: Int] = [:]

    public init() {}

    public mutating func begin(_ section: CriticalSection) {
        depth[section, default: 0] += 1
    }

    public mutating func end(_ section: CriticalSection) {
        guard let current = depth[section], current > 0 else { return }
        if current <= 1 {
            depth[section] = nil
        } else {
            depth[section] = current - 1
        }
    }

    /// Принудительно закрыть секцию (отмена, остановка, отказ): счётчик обнуляется.
    public mutating func forceEnd(_ section: CriticalSection) {
        depth[section] = nil
    }

    public func contains(_ section: CriticalSection) -> Bool {
        (depth[section] ?? 0) > 0
    }

    /// Активные секции в устойчивом порядке.
    public var active: [CriticalSection] {
        CriticalSection.allCases.filter { contains($0) }
    }

    public var isActive: Bool {
        !depth.isEmpty
    }

    /// Запрещена ли пауза прямо сейчас.
    public var blocksPause: Bool {
        active.contains { $0.blocksPause }
    }

    /// Имена активных секций для строки журнала.
    public var names: String {
        active.map(\.rawValue).joined(separator: ", ")
    }
}

/// Что делать с идущим импортом, когда приложение уходит в фон.
///
/// Владелец: «если идёт импорт/загрузка — при уходе в фон явно прервать
/// операцию с записью „импорт прерван сворачиванием“ и повторить при возврате
/// (или дождаться, если займёт <2 с)». Оставшийся срок импорта неизвестен,
/// поэтому по умолчанию операция прерывается; ждать имеет смысл только когда
/// вызывающий точно знает, что осталось не больше `backgroundGrace`.
public enum ImageImportPolicy {
    /// Сколько секунд импорт ещё может дожидаться конца в фоне.
    public static let backgroundGrace: TimeInterval = 2

    public enum BackgroundAction: Equatable, Sendable {
        /// Импорта нет — трогать нечего.
        case none
        /// Прервать и повторить при возврате.
        case abort
        /// Операция вот-вот кончится — подождать её в фоне.
        case wait
    }

    /// - Parameters:
    ///   - isImporting: идёт ли сейчас импорт (критическая секция активна).
    ///   - remaining: известное оставшееся время; `nil` — неизвестно, прерываем.
    public static func onBackground(isImporting: Bool, remaining: TimeInterval?) -> BackgroundAction {
        guard isImporting else { return .none }
        if let remaining, remaining <= backgroundGrace {
            return .wait
        }
        return .abort
    }
}

/// Страж цикла перезапусков ВМ.
///
/// Запуск #4 (14.12) показал пять стартов гостя за 45 секунд после неудачного
/// сброса машины. Автоматический перезапуск имеет смысл один раз: второй за
/// короткое окно — это уже цикл, который надо остановить и назвать причиной, а
/// не крутить новый `OpenRC`.
public enum RestartGuard {
    /// Окно, в котором второй автоматический старт считается циклом.
    public static let window: TimeInterval = 60
    /// Сколько автоматических стартов допустимо внутри окна.
    public static let maxWithinWindow = 1

    /// Можно ли автоматически перезапускать гостя.
    /// - Parameters:
    ///   - starts: моменты предыдущих стартов/сбросов гостя в этом запуске приложения.
    ///   - now: текущее время.
    public static func allowsAutomaticRestart(starts: [Date], now: Date) -> Bool {
        let recent = starts.filter { now.timeIntervalSince($0) < window }
        return recent.count < maxWithinWindow
    }
}
