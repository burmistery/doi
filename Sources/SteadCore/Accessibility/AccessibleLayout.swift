// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Метрики, которые не должны зависеть от размера шрифта и от того, кто смотрит.
public enum AccessibleLayout {
    /// Минимальная площадка касания по Human Interface Guidelines. Иконочная
    /// кнопка в карточке — 22 pt картинки; без площадки в 44 pt по ней
    /// промахивается и палец, и рука в перчатке.
    public static let tapTarget: Double = 44

    /// Сколько строк оставить при текущем размере текста.
    ///
    /// На обычном размере «nginx» в одну строку — это аккуратно. На
    /// accessibility-размерах та же одна строка превращает имя в «n…», и два
    /// разных контейнера становятся неотличимы. Поэтому на крупном тексте
    /// карточка разрешает тексту перенос и растёт вниз, а не обрезает.
    public static func lineLimit(base: Int, accessibilityText: Bool) -> Int {
        accessibilityText ? max(base, 3) : base
    }

    public static func meetsTapTarget(width: Double, height: Double) -> Bool {
        width >= tapTarget && height >= tapTarget
    }
}
