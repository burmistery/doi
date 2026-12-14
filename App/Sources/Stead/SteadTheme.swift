// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SteadCore
import SwiftUI
import UIKit

/// Цвета и метрики приложения в одном месте.
///
/// Значения лежат в `SteadCore.Palette` — там их проверяет тест на контраст
/// (4.5:1 для текста, 3:1 для точек и рамок). Здесь только SwiftUI-обёртки:
/// светлая и тёмная тема выбираются системой, а не нами.
///
/// Почему не системный `.secondary`: на поверхности карточки он даёт около
/// 3.2:1, и подписи «задано: …», «остановлен» человек с ослабленным зрением не
/// читает. Своё значение того же смысла проходит порог — см.
/// `AccessibilityTests.testSystemSecondaryOverCardSurfaceMissesBodyTextThreshold`.
enum SteadTheme {
    static let secondaryText = adaptive(Palette.light.secondaryText, Palette.dark.secondaryText)
    static let running = adaptive(Palette.light.running, Palette.dark.running)
    static let attention = adaptive(Palette.light.attention, Palette.dark.attention)
    static let failed = adaptive(Palette.light.failed, Palette.dark.failed)
    static let stoppedDot = adaptive(Palette.light.stoppedDot, Palette.dark.stoppedDot)

    /// Тона для текста на тонированной плашке (подписи кнопок действия).
    /// Отдельно от точек и рамок: у текста порог 4.5:1, у значков — 3:1.
    static let runningText = adaptive(Palette.light.runningText, Palette.dark.runningText)
    static let attentionText = adaptive(Palette.light.attentionText, Palette.dark.attentionText)
    static let failedText = adaptive(Palette.light.failedText, Palette.dark.failedText)
    static let surface = Color(uiColor: .secondarySystemBackground)

    /// Цвет состояния для иконки и точки.
    ///
    /// При «Увеличить контраст» цвет заменяется основным: зелёная иконка на
    /// светлом фоне — 2:1, и цвет перестаёт что-либо различать. Смысл при этом
    /// не теряется: форма иконки и слово состояния остаются.
    static func statusTint(_ tone: StatusTone, increasedContrast: Bool) -> Color {
        if increasedContrast { return .primary }
        switch tone {
        case .running: return running
        case .waiting: return attention
        case .failed: return failed
        case .stopped: return stoppedDot
        }
    }

    /// Рамка состояния. При «Увеличить контраст» она толще: две точки разного
    /// цвета различить труднее, чем толстую рамку.
    static func frameWidth(increasedContrast: Bool) -> CGFloat {
        increasedContrast ? 3 : 2
    }

    private static func adaptive(_ light: RGBColor, _ dark: RGBColor) -> Color {
        Color(uiColor: UIColor { traits in
            UIColor(rgb: traits.userInterfaceStyle == .dark ? dark : light)
        })
    }

    enum StatusTone {
        case running
        case waiting
        case failed
        case stopped
    }
}

extension UIColor {
    convenience init(rgb: RGBColor) {
        self.init(red: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1)
    }
}

extension View {
    /// Строки по размеру текста, а не по вёрстке.
    ///
    /// На accessibility-размерах `lineLimit(1)` превращает имя контейнера в
    /// «n…», и два соседних контейнера становятся неотличимы. Здесь предел
    /// растёт вместе со шрифтом; на обычном размере — ровно прежнее поведение.
    func adaptiveLineLimit(_ base: Int = 1) -> some View {
        modifier(AdaptiveLineLimit(base: base))
    }
}

private struct AdaptiveLineLimit: ViewModifier {
    let base: Int
    @Environment(\.dynamicTypeSize) private var typeSize

    func body(content: Content) -> some View {
        content.lineLimit(
            AccessibleLayout.lineLimit(base: base, accessibilityText: typeSize.isAccessibilitySize)
        )
    }
}

extension View {
    /// Площадка касания не меньше 44×44 pt.
    ///
    /// Иконочная кнопка в карточке — это 22 pt картинки: попасть в неё пальцем
    /// тяжело, а незрячему пользователю ещё и не видно, куда он бьёт. Площадка
    /// растягивает зону нажатия, не увеличивая саму иконку.
    func tapTarget() -> some View {
        frame(minWidth: AccessibleLayout.tapTarget, minHeight: AccessibleLayout.tapTarget)
            .contentShape(Rectangle())
    }

    /// Действие в меню действий только тогда, когда оно вообще доступно.
    ///
    /// Пункт, который молча ничего не делает, для незрячего хуже отсутствия:
    /// он не видит ни серой кнопки, ни объяснения.
    @ViewBuilder
    func accessibilityActionIf(
        _ condition: Bool,
        named name: String,
        _ action: @escaping () -> Void
    ) -> some View {
        if condition {
            accessibilityAction(named: Text(name)) { action() }
        } else {
            self
        }
    }
}
