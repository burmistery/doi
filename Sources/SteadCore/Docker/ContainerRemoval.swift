// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Чем закончилось удаление контейнера.
///
/// Удаление обязано быть идемпотентным: повторный вызов на уже удалённом
/// контейнере — успех, а не ошибка. Иначе карточка «не удалилась», человек
/// жмёт второй раз, и только тогда всё исчезает (`t_f41db789`, дефект 2).
public enum ContainerRemoval: Equatable, Sendable {
    /// Контейнер был и его больше нет.
    case removed
    /// Контейнера уже нет: демон ответил 404. Это успех.
    case alreadyGone
    /// Удалить не удалось: причина, которую можно показать человеку.
    case failed(LocalizedMessage)

    public var isSuccess: Bool {
        switch self {
        case .removed, .alreadyGone: return true
        case .failed: return false
        }
    }
}

/// Правила удаления, не зависящие от интерфейса: их можно проверить тестом.
public enum ContainerRemovalRules {
    /// Разбирает ответ демона.
    ///
    /// 404 — «нет такого контейнера»: контейнер уже удалён (например, второе
    /// нажатие или удаление после того, как его убрал соседний запрос). 409 и
    /// 500 с «removal … in progress» — демон ещё удаляет: это тоже не повод
    /// считать удаление провалившимся, но и не успех — пусть повторит.
    public static func outcome(for error: Error) -> ContainerRemoval {
        if let client = error as? DockerClientError {
            switch client {
            case .unexpectedStatus(let code, let message):
                if code == 404 || isGoneText(message) { return .alreadyGone }
                if code == 409 || isInProgressText(message) {
                    return .failed(.text("container.removal.in.progress"))
                }
                return .failed(reason(for: error))
            case .decoding, .emptyResponse, .imageNotLoaded:
                return .failed(reason(for: error))
            }
        }
        if isGoneText("\(error)") { return .alreadyGone }
        return .failed(reason(for: error))
    }

    /// Причина словами: что случилось и что делать. Сырой текст (`NSError`,
    /// адрес демона) остаётся для экрана «Подробности», человеку он не нужен.
    public static func reason(for error: Error) -> LocalizedMessage {
        if let client = error as? DockerClientError {
            // Ответ демона — техническая подробность: остаётся текстом, а
            // оболочка фразы переводится.
            return LocalizedMessage("container.removal.refused", .text(client.description))
        }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorTimedOut:
                return .text("container.removal.no.answer")
            case NSURLErrorNetworkConnectionLost, NSURLErrorCannotConnectToHost, NSURLErrorCannotFindHost,
                 NSURLErrorNotConnectedToInternet:
                return .text("container.removal.lost")
            default:
                break
            }
        }
        if isInProgressText("\(error)") { return .text("container.removal.in.progress") }
        return .text("container.removal.failed")
    }

    /// Отменять ли загрузку образа, которая шла ради удаляемого сервиса.
    ///
    /// Загрузка нужна контейнеру, которого больше нет, — но образ может быть
    /// нужен и остальным сервисам, а скачивание кнопкой («вручную») вообще не
    /// наше дело. Отменяем только тогда, когда образ не нужен больше никому.
    public static func shouldCancelDownload(
        reference: String,
        remaining: [String],
        wasManual: Bool
    ) -> Bool {
        guard !wasManual else { return false }
        // «Остался ли образ нужен другим» — по канонической ссылке: `nginx` и
        // `nginx:latest` у двух сервисов это один образ, и отменять общую
        // загрузку нельзя (`t_322a4e89`).
        return !remaining.contains(where: { ImageName.same($0, reference) })
    }

    /// Демон говорит «такого контейнера нет».
    ///
    /// Строго: только формы, которые docker пишет именно про контейнер.
    /// Широкое «not found» превращало бы любую ошибку движка в «уже удалён», а
    /// карточка при этом исчезала бы при живом контейнере — зеркальный «зомби».
    static func isGoneText(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return lowered.contains("no such container")
            || lowered.contains("no such id")
            || (lowered.contains("контейнер") && lowered.contains("не найден"))
    }

    /// Демон говорит «удаление уже идёт».
    static func isInProgressText(_ text: String) -> Bool {
        let lowered = text.lowercased()
        return lowered.contains("already in progress")
            || lowered.contains("removal of container")
            || lowered.contains("уже удаляется")
    }
}
