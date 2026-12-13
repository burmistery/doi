// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI

/// Подпись, которая тикает раз в секунду сама по себе.
///
/// `TimelineView` перерисовывает только эту строку: список контейнеров и
/// остальные карточки вместе с секундомером не обновляются. Значение считается
/// от опорной метки на момент кадра, поэтому редкий опрос состояния (раз в 3 с)
/// счёт не задерживает, а пропущенный тик цифру не сдвигает.
///
/// Дефект, ради которого он появился (13.12): «среда загружается · N с»
/// обновлялась только вместе с опросом — владелец видел рывки раз в 3 секунды.
struct TickingText: View {
    /// Опорная метка секундомера: от неё идут тики, поэтому фаза не съезжает.
    let anchor: Date
    /// Что показать на момент кадра.
    let make: (Date) -> String
    /// Что прочитает VoiceOver; `nil` — то же, что видно на экране.
    let spoken: ((Date) -> String)?

    init(anchor: Date, spoken: ((Date) -> String)? = nil, _ make: @escaping (Date) -> String) {
        self.anchor = anchor
        self.spoken = spoken
        self.make = make
    }

    var body: some View {
        TimelineView(.periodic(from: anchor, by: 1)) { context in
            let text = make(context.date)
            // Моноширинные цифры: ширина подписи не скачет от смены значения.
            Text(verbatim: text)
                .monospacedDigit()
                .lineLimit(1)
                .accessibilityLabel(spoken?(context.date) ?? text)
        }
    }
}
