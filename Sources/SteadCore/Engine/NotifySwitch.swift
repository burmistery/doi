// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Правило переключателя «Уведомлять о приостановке»: что запомнить и что
/// сказать пользователю после ответа системы.
///
/// Переключатель обещает уведомление, которое iOS может не разрешить. Обещать
/// молча нельзя: если разрешение не выдано, тумблер обязан вернуться в «выкл»
/// и объяснить причину — иначе экран врёт, что уведомления будут.
///
/// Здесь только решение, без `UserDefaults` и `UNUserNotificationCenter`:
/// так его видно в тестах, а не только на телефоне.
public enum NotifySwitch {
    /// Что система думает о разрешении на уведомления.
    public enum Permission: String, Equatable, Sendable {
        case granted
        /// Ещё не спрашивали: при включении покажется системный диалог.
        case notDetermined
        /// Пользователь отказал или запретил в «Настройках»: диалога больше не
        /// будет, исправить можно только руками.
        case denied
    }

    /// Что показать после нажатия: положение тумблера и пояснение под строкой.
    public struct Outcome: Equatable, Sendable {
        public let isEnabled: Bool
        public let explanation: String?

        public init(isEnabled: Bool, explanation: String?) {
            self.isEnabled = isEnabled
            self.explanation = explanation
        }
    }

    /// Куда идти за разрешением. Путь системный, поэтому и записан как путь.
    public static let deniedExplanation = """
        Уведомления запрещены в настройках iOS. Разреши их: Настройки → Stead → \
        Уведомления → «Разрешить уведомления». Пока запрет стоит, Stead не сможет \
        сообщить о приостановке Docker.
        """

    public static func apply(enabled: Bool, permission: Permission) -> Outcome {
        Outcome(
            isEnabled: enabled && permission == .granted,
            explanation: permission == .denied ? deniedExplanation : nil
        )
    }
}
