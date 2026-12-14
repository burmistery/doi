// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Цвет в sRGB, каналы 0…1.
///
/// Обычный SwiftUI-цвет контраст не проверишь: `.secondary` — это не значение,
/// а ссылка на системную палитру, и её контраст меняется от версии iOS. Здесь
/// числа, поэтому «4.5:1» проверяется арифметикой в тесте, а не глазом.
public struct RGBColor: Equatable, Sendable {
    public var red: Double
    public var green: Double
    public var blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    /// `#RRGGBB` — в этом виде цвета удобно сверять с макетом и с отчётом.
    public init?(hex: String) {
        let digits = hex.hasPrefix("#") ? String(hex.dropFirst()) : hex
        guard digits.count == 6, let value = UInt32(digits, radix: 16) else { return nil }
        self.init(
            red: Double((value >> 16) & 0xFF) / 255,
            green: Double((value >> 8) & 0xFF) / 255,
            blue: Double(value & 0xFF) / 255
        )
    }

    public var hex: String {
        let r = Int((red * 255).rounded())
        let g = Int((green * 255).rounded())
        let b = Int((blue * 255).rounded())
        return String(format: "#%02X%02X%02X", r, g, b)
    }
}

/// WCAG 2.2: относительная яркость и контраст пары цветов.
public enum WCAG {
    /// Обычный текст.
    public static let bodyText: Double = 4.5
    /// Крупный текст (≥ 18 pt или ≥ 14 pt жирного).
    public static let largeText: Double = 3.0
    /// Значки, точки, рамки состояния — то, что не текст, но несёт смысл.
    public static let graphics: Double = 3.0

    public static func luminance(_ color: RGBColor) -> Double {
        func channel(_ value: Double) -> Double {
            value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * channel(color.red) + 0.7152 * channel(color.green) + 0.0722 * channel(color.blue)
    }

    /// Отношение контрастов 1…21. Порядок цветов на результат не влияет.
    public static func ratio(_ first: RGBColor, _ second: RGBColor) -> Double {
        let a = luminance(first)
        let b = luminance(second)
        let lighter = max(a, b)
        let darker = min(a, b)
        return (lighter + 0.05) / (darker + 0.05)
    }

    public static func passes(_ color: RGBColor, on background: RGBColor, minimum: Double) -> Bool {
        ratio(color, background) >= minimum
    }

    /// Полупрозрачный слой над фоном — так выглядит системный `.secondary`:
    /// цвет с альфой, наложенный на поверхность карточки.
    public static func blend(_ color: RGBColor, over background: RGBColor, opacity: Double) -> RGBColor {
        let alpha = min(max(opacity, 0), 1)
        return RGBColor(
            red: color.red * alpha + background.red * (1 - alpha),
            green: color.green * alpha + background.green * (1 - alpha),
            blue: color.blue * alpha + background.blue * (1 - alpha)
        )
    }
}

/// Палитра приложения: значения, которые видит человек, и которые проверяет тест.
///
/// Раньше второстепенный текст был системным `.secondary`: на поверхности
/// карточки это около 3.2:1 — ниже порога 4.5:1, и подписи вроде «задано: DNS»
/// или «остановлен» человек с ослабленным зрением не читал. Здесь тот же
/// смысл, но с проверенным контрастом.
public enum Palette: Sendable {
    public struct Scheme: Sendable {
        public let background: RGBColor
        public let surface: RGBColor
        public let primaryText: RGBColor
        public let secondaryText: RGBColor
        /// Точка и рамка работающего контейнера.
        public let running: RGBColor
        /// Точка и рамка «идёт запуск / что-то ждёт».
        public let attention: RGBColor
        /// Ошибка, разрушительное действие.
        public let failed: RGBColor
        /// Точка остановленного контейнера: не текст, но смысл несёт.
        public let stoppedDot: RGBColor
        /// Тот же смысл, но для текста на тонированной плашке: «Запустить»,
        /// «Остановить». Чистый зелёный в тексте даёт 2:1 — подпись кнопки
        /// человек с ослабленным зрением не прочитает, а это главное действие
        /// карточки.
        public let runningText: RGBColor
        public let attentionText: RGBColor
        public let failedText: RGBColor

        public init(
            background: RGBColor,
            surface: RGBColor,
            primaryText: RGBColor,
            secondaryText: RGBColor,
            running: RGBColor,
            attention: RGBColor,
            failed: RGBColor,
            stoppedDot: RGBColor,
            runningText: RGBColor,
            attentionText: RGBColor,
            failedText: RGBColor
        ) {
            self.background = background
            self.surface = surface
            self.primaryText = primaryText
            self.secondaryText = secondaryText
            self.running = running
            self.attention = attention
            self.failed = failed
            self.stoppedDot = stoppedDot
            self.runningText = runningText
            self.attentionText = attentionText
            self.failedText = failedText
        }
    }

    public static let light = Scheme(
        background: RGBColor(hex: "#FFFFFF")!,
        surface: RGBColor(hex: "#F2F2F7")!,
        primaryText: RGBColor(hex: "#000000")!,
        secondaryText: RGBColor(hex: "#5B5B60")!,
        running: RGBColor(hex: "#248A3D")!,
        attention: RGBColor(hex: "#9A5B00")!,
        failed: RGBColor(hex: "#C4271C")!,
        stoppedDot: RGBColor(hex: "#86868B")!,
        runningText: RGBColor(hex: "#1B6B2D")!,
        attentionText: RGBColor(hex: "#7A4700")!,
        failedText: RGBColor(hex: "#A81C13")!
    )

    public static let dark = Scheme(
        background: RGBColor(hex: "#000000")!,
        surface: RGBColor(hex: "#1C1C1E")!,
        primaryText: RGBColor(hex: "#FFFFFF")!,
        secondaryText: RGBColor(hex: "#B8B8BE")!,
        running: RGBColor(hex: "#5BD97A")!,
        attention: RGBColor(hex: "#FFC061")!,
        failed: RGBColor(hex: "#FF6961")!,
        stoppedDot: RGBColor(hex: "#8A8A8E")!,
        runningText: RGBColor(hex: "#5BD97A")!,
        attentionText: RGBColor(hex: "#FFC061")!,
        failedText: RGBColor(hex: "#FF6961")!
    )

    /// Текст на поверхности карточки и на фоне экрана — оба случая проверяются:
    /// карточка лежит на фоне, но её собственная поверхность другая.
    ///
    /// Имя пары — ключ каталога, а не слово: подпись видна в отчёте проверки
    /// контраста, а он должен читаться на языке приложения.
    public static func pairs(_ scheme: Scheme) -> [(name: LocalizedMessage, color: RGBColor, background: RGBColor, minimum: Double)] {
        [
            (.text("a11y.pair.primary.on.card"), scheme.primaryText, scheme.surface, WCAG.bodyText),
            (.text("a11y.pair.primary.on.background"), scheme.primaryText, scheme.background, WCAG.bodyText),
            (.text("a11y.pair.secondary.on.card"), scheme.secondaryText, scheme.surface, WCAG.bodyText),
            (.text("a11y.pair.secondary.on.background"), scheme.secondaryText, scheme.background, WCAG.bodyText),
            (.text("a11y.pair.dot.running"), scheme.running, scheme.surface, WCAG.graphics),
            (.text("a11y.pair.dot.attention"), scheme.attention, scheme.surface, WCAG.graphics),
            (.text("a11y.pair.dot.failed"), scheme.failed, scheme.surface, WCAG.graphics),
            (.text("a11y.pair.dot.stopped"), scheme.stoppedDot, scheme.surface, WCAG.graphics),
            // Подпись кнопки действия лежит на плашке того же тона, поэтому
            // фон пары — не поверхность карточки, а смесь тона с поверхностью:
            // на ней контраст ниже, чем на чистом фоне.
            (.text("a11y.pair.label.start"), scheme.runningText, WCAG.blend(scheme.runningText, over: scheme.surface, opacity: 0.14), WCAG.bodyText),
            (.text("a11y.pair.label.stop"), scheme.failedText, WCAG.blend(scheme.failedText, over: scheme.surface, opacity: 0.14), WCAG.bodyText),
            (.text("a11y.pair.label.attention"), scheme.attentionText, WCAG.blend(scheme.attentionText, over: scheme.surface, opacity: 0.14), WCAG.bodyText),
        ]
    }
}
