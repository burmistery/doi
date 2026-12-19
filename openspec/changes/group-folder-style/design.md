# Решения

- `FolderBlockShape` — единый путь: прямоугольник фона выше тела на 10 pt, язычок занимает верхние 10 pt, ширина 54% ширины блока, скос справа 10 pt, радиус верхнего левого угла язычка 6 pt, тело — радиусы 20 pt справа и снизу, верхний левый прямой. Контент блока обрезается по `UnevenRoundedRectangle` тела; фон рисуется в `.background(alignment: .top)` с высотой `s + 10` и сдвигом на `-10`, поэтому «шляпка» выходит в зазор сетки и не сдвигает подпись.
- Цвет: `GroupAppearance.tint(for:)` — FNV-1a по UTF-8 имени группы, палитра `[pink, purple, orange, teal, blue, green, indigo]`, как `GROUP_COLORS`/`palette` макета. Цвет стабилен между запусками и одинаков для блока, окна и шапки.
- Фон блока повторяет `AppBlockView`: `.ultraThinMaterial` → белый 5% → `LinearGradient(tintColor 0.28 → 0.06)`.
- Обводка: `stroke(tintColor.opacity(0.95), lineWidth: 2)` по силуэту папки + `.shadow(color: tintColor.opacity(0.55), radius: 8, y: 2)`; при `isDropTarget` — синий 2.5 pt и синее свечение.
- Окно группы: нейтральный `Color(hex: 0x121216).opacity(0.46)` поверх стекла (как `.folder` макета), рамка `groupTint.blockColor.opacity(0.75)` 1.5 pt, цветная тень 18 pt и чёрная 28 pt.
