// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Фоновый импорт образов с ro-диска в живом containerd.
///
/// Гость запускает `stead-images-import import` в фоне одновременно с
/// dockerd: готовность движка больше не ждёт импорта, поэтому приложению
/// нужно отдельно знать, что образы ещё подключаются. Признак — строки
/// консоли `stead: образы: …`: импорт начинается с «подключаю … идёт N с» и
/// заканчивается «готово» (или ошибкой/пропуском). Строки этап загрузки не
/// называют (``BootStage``), а запуск контейнера по ним ждёт образ.
public enum BackgroundImageImport {
    /// Идёт ли фоновый импорт образов по хвосту консоли гостя.
    ///
    /// Скан идёт по порядку: последняя значимая строка решает, идёт ли
    /// импорт сейчас. Хвост консоли читается окном, поэтому отсутствие строк
    /// импорта — это «не идёт», а не ошибка.
    public static func isRunning(in lines: [String]) -> Bool {
        var running = false
        for line in lines {
            let text = line.lowercased()
            guard text.contains("образы:") else { continue }
            if text.contains("подключаю") {
                running = true
            } else if text.contains("готово")
                || text.contains("ошибка")
                || text.contains("пропуск")
                || text.contains("не удалось")
                || text.contains("нет места")
                || text.contains("нет ctr") {
                running = false
            }
        }
        return running
    }
}
