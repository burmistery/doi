// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import SteadCore

/// Текст сообщения ядра на текущем языке приложения.
///
/// Ядро отдаёт не строку, а значение — ключ и аргументы (`LocalizedMessage`):
/// язык знает только приложение (`LocalizationStore`), поэтому слова выбираются
/// здесь, в момент показа. Один вызов на все сообщения ядра — причины отказа
/// запуска, отказы контейнера, ошибки формы.
func coreText(_ message: LocalizedMessage) -> String {
    let store = LocalizationStore.shared
    return message.text(using: store.strings, language: store.currentLanguage)
}

/// Текст ошибки ядра на текущем языке; чужая ошибка — как есть.
///
/// Ошибки ядра рассказывают человеку, что не так (`LocalizedMessageError`), но
/// место показа — у поля формы или в диалоге — выбирает приложение.
func coreText(_ error: Error) -> String {
    if let localized = error as? any LocalizedMessageError { return coreText(localized.message) }
    return "\(error)"
}
