// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Склонение существительного по числу для текстов интерфейса.
///
/// «Удалить 1 контейнер / 2 контейнера / 5 контейнеров» — без этого в диалоге
/// появляется «Удалить 3 контейнер?» и человек перестаёт верить тексту.
public enum RussianPlural {
    /// Форма для `count`: `one` при 1, `few` при 2–4, `many` при 0 и 5–20.
    public static func form(_ count: Int, one: String, few: String, many: String) -> String {
        let tens = abs(count) % 100
        if (11...14).contains(tens) { return many }
        switch tens % 10 {
        case 1: return one
        case 2...4: return few
        default: return many
        }
    }
}
