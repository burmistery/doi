// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Раскладка полосы состояния Docker: подпись слева, действие («Запустить»)
/// справа, обе — в одной строке, и высота, которая не зависит от того, какое
/// сейчас состояние.
///
/// С `t_ed141b94` индикатор живёт не полосой под панелью навигации, а штатным
/// элементом самой панели (`App/Sources/Stead/EngineStatusBar.swift`), поэтому
/// правило ниже осталось запасной раскладкой для полосы и образцом арифметики:
/// подпись сжимается, кнопка действия сохраняет площадку касания.
///
/// Зачем правило в ядре, а не только во вьюхе
/// (`App/Sources/Stead/EngineStatusBar.swift`). Два требования владельца — про
/// арифметику, которую на устройстве видно только глазами:
///
/// - «полоска состояния перекрывает кнопки создания контейнера и настроек»:
///   наезжать нельзя ни при каком шрифте, а кнопка действия обязана оставаться
///   нажимаемой (44 pt, ``AccessibleLayout/tapTarget``) — сжимается подпись, а
///   не кнопка;
/// - «полоса не дёргается при смене статуса»: подпись `Ошибка: Docker не
///   отвечает` втрое длиннее `Работает`, а высота полосы обязана остаться той
///   же, иначе содержимое экрана подпрыгивает при каждой смене состояния.
///
/// Правило считает те же числа, что и `HStack` во вьюхе: подпись получает
/// остаток ширины, действие — свою натуральную ширину, отступы общие с баннером
/// под полосой. Тест (`EngineStatusStripLayoutTests`) проверяет пересечение
/// фреймов на ширинах от iPhone SE до iPad и на масштабах текста до AX5.
/// Устройство после этого только подтверждает.
public enum EngineStatusStripLayout {
    /// Прямоугольник элемента внутри полосы. Координаты — от левого верхнего
    /// угла полосы: пересечение видно без знания о координатах экрана.
    public struct Frame: Equatable, Sendable {
        public var minX: Double
        public var minY: Double
        public var width: Double
        public var height: Double

        public init(minX: Double, minY: Double, width: Double, height: Double) {
            self.minX = minX
            self.minY = minY
            self.width = width
            self.height = height
        }

        public var maxX: Double { minX + width }
        public var maxY: Double { minY + height }

        /// Наезжают ли элементы друг на друга. Касание краями — не наезд:
        /// именно так подпись и кнопка стоят рядом.
        public func intersects(_ other: Frame) -> Bool {
            minX < other.maxX && other.minX < maxX && minY < other.maxY && other.minY < maxY
        }
    }

    /// Итог раскладки: высота полосы, разрешённое число строк подписи и фреймы.
    public struct Layout: Equatable, Sendable {
        public var height: Double
        public var lines: Int
        public var label: Frame
        /// `nil` — действия нет (Docker не нужно поднимать).
        public var action: Frame?
    }

    /// Горизонтальный отступ полосы: тот же, что у баннера настройки под ней, —
    /// они читаются одним блоком.
    public static let horizontalPadding: Double = 12

    /// Просвет между подписью и действием.
    public static let gap: Double = 8

    /// Меньше этого подпись не сжимается: «М» вместо состояния — не подпись.
    /// Дальше уступает кнопка (она всё равно остаётся не уже площадки касания).
    public static let minLabelWidth: Double = 72

    /// Полоса не тоньше компактной строки: по ней жмут, чтобы открыть
    /// «Состояние» (`engineStatusBar` в проверках доступности).
    public static let minHeight: Double = 32

    /// Отступ сверху и снизу внутри полосы.
    public static let verticalPadding: Double = 6

    /// Сколько строк разрешено подписи.
    ///
    /// Одна строка на обычных размерах — полоса тонкая и не отнимает у списка
    /// место. На accessibility-размерах та же одна строка превращает
    /// `Ошибка: Docker не отвечает` в `Ошибка: Docker н…`, а по этой подписи
    /// человек решает, что делать, — поэтому там две (то же правило, что у
    /// карточек: ``AccessibleLayout/lineLimit(base:accessibilityText:)``).
    public static func labelLines(accessibilityText: Bool) -> Int {
        accessibilityText ? 2 : 1
    }

    /// Высота полосы: только от размера текста и числа строк, не от состояния.
    ///
    /// Отсюда и «не дёргается»: `Работает`, `Запускается · 12 с` и `Ошибка: …`
    /// дают одно и то же число при одном размере шрифта.
    public static func height(lineHeight: Double, lines: Int) -> Double {
        max(minHeight, lineHeight * Double(max(1, lines)) + verticalPadding * 2)
    }

    /// Раскладка на заданной ширине.
    ///
    /// - Parameters:
    ///   - width: ширина полосы (ширина экрана или колонки на iPad).
    ///   - lineHeight: высота строки подписи при текущем размере текста.
    ///   - lines: сколько строк разрешено подписи (``labelLines(accessibilityText:)``).
    ///   - actionWidth: натуральная ширина кнопки действия; `nil` — кнопки нет.
    public static func layout(
        width: Double,
        lineHeight: Double,
        lines: Int,
        actionWidth: Double?
    ) -> Layout {
        let lines = max(1, lines)
        let height = height(lineHeight: lineHeight, lines: lines)
        let contentWidth = max(0, width - horizontalPadding * 2)
        let contentHeight = max(0, height - verticalPadding * 2)

        // Кнопка не сжимается ниже площадки касания и не отбирает у подписи
        // последний кусок — но и не выходит за полосу.
        let actionSpace = actionWidth.map { natural in
            let floor = min(max(natural, AccessibleLayout.tapTarget), contentWidth)
            return min(floor, max(0, contentWidth - gap - minLabelWidth))
        }

        let action = actionSpace.map { space in
            Frame(
                minX: horizontalPadding + contentWidth - space,
                minY: verticalPadding,
                width: space,
                height: contentHeight
            )
        }
        let labelWidth = max(0, contentWidth - (actionSpace.map { $0 + gap } ?? 0))
        let label = Frame(
            minX: horizontalPadding,
            minY: verticalPadding,
            width: labelWidth,
            height: contentHeight
        )

        return Layout(height: height, lines: lines, label: label, action: action)
    }
}
