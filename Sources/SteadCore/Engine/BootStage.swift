// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Этап загрузки гостя — по нему сторож отличает «грузИтся» от «встал».
///
/// Запуск #118 (14.12) показал, чем плох один общий счётчик: после
/// `* containerd ... [ ok ]` гость молчал, сторож честно насчитал 177 с без
/// признаков прогресса и объявил «Docker упал» — хотя движок не падал, он ещё
/// поднимал containerd под интерпретатором TCI. По журналу было не видно, на
/// каком шаге загрузка стоит, и причину пришлось вычитывать из скриншотов.
///
/// Поэтому этап — значение, а не число: экран называет его словами, сторож
/// считает тишину **этапа** (а не всего подъёма), а отказ звучит как «загрузка
/// не завершилась на этапе «демон dockerd»», а не «Docker упал».
///
/// Этапы идут по порядку и только вперёд: ядро → службы OpenRC → containerd →
/// dockerd → готово. Этап `images` остался только у старого гостя, который
/// импортировал образы до старта dockerd; новый гость импортирует их в фоне
/// после ответа dockerd, и строки `stead: образы: …` этап не называют.
/// Окно консоли на устройстве читается хвостом (2 КБ), поэтому прежние строки
/// из него выпадают — вернуться на прошлый этап нельзя, и ``BootWatch`` держит
/// максимум.
public enum BootStage: Int, Comparable, Equatable, Sendable, CaseIterable {
    /// Ядро и initramfs: консоль ещё пуста или печатает загрузку Linux.
    case kernel = 0
    /// `OpenRC is starting up` — службы гостя пошли.
    case openrc = 1
    /// containerd стартовал (или уже инициализируется).
    case containerd = 2
    /// Импорт образов с ro-диска у старого гостя (до dockerd). Новый гость
    /// печатает только фоновые строки `образы: …`, которые этап не называют.
    case images = 3
    /// dockerd запускается и ждёт ответа API.
    case dockerd = 4
    /// Демон ответил: загрузка завершена.
    case ready = 5

    public static func < (lhs: BootStage, rhs: BootStage) -> Bool { lhs.rawValue < rhs.rawValue }

    /// Как этап называется на экране: «ядро гостя», «службы OpenRC», …
    public var title: LocalizedMessage {
        switch self {
        case .kernel: return .text("boot.stage.kernel")
        case .openrc: return .text("boot.stage.openrc")
        case .containerd: return .text("boot.stage.containerd")
        case .images: return .text("boot.stage.images")
        case .dockerd: return .text("boot.stage.dockerd")
        case .ready: return .text("boot.stage.ready")
        }
    }

    /// Явная метка этапа, которую печатает сам гость: `stead: этап=dockerd`.
    ///
    /// Явная метка надёжнее догадки по словам службы: гость знает, что он
    /// делает, и печатает это одной строкой. Догадка остаётся для образа,
    /// собранного до появления меток (`ensure-guest-resources.sh` берёт его из
    /// эталонной копии, и он может быть старше приложения).
    private static let marker = "этап="

    /// Этап по одной строке консоли. `nil` — строка ничего не говорит об этапе.
    public static func stage(in line: String) -> BootStage? {
        if let stage = marked(in: line) { return stage }
        // Фоновый импорт образов идёт после старта dockerd (или одновременно
        // с ним) и может закончиться когда угодно. Его строки не называют
        // этап загрузки: иначе «образы: … containerd …» откатывало бы экран
        // с dockerd/ready назад или объявляло готовность демона раньше срока.
        if line.lowercased().contains("образы:") { return nil }
        let text = line.lowercased()
        // «не запущен» — это отчёт диагностики о том, чего нет, а не признак
        // этапа: `stead-status` печатает такие строки даже при живом dockerd.
        guard !text.contains("не запущен") && !text.contains("not running") else { return nil }
        // Ответ демона — самый поздний и самый важный признак: его проверяем
        // первым, иначе «dockerd инициализируется» в той же строке перевесит.
        if text.contains("docker отвечает") { return .ready }
        // Слова службы нужны вместе с признаком работы: строка диагностики
        // `dockerd=нет` тоже содержит «dockerd», но этапа не называет.
        let starting = ["запуск", "инициализ", "готов", "[ ok ]", "starting"]
        let says = { (name: String) in text.contains(name) }
        let works = starting.contains { text.contains($0) }
        // `dockerd` содержит `docker`, а не наоборот: порядок важен.
        if says("dockerd") && works { return .dockerd }
        if says("containerd") && works { return .containerd }
        if says("openrc") { return .openrc }
        return nil
    }

    /// Явная метка `этап=<имя>`: значение обрезается по пробелу, запятой и
    /// кавычке, чтобы `этап=dockerd, попытка 1` читалось как `dockerd`.
    private static func marked(in line: String) -> BootStage? {
        let text = line.lowercased()
        guard let range = text.range(of: marker) else { return nil }
        let tail = text[range.upperBound...]
        let name = tail.prefix { $0.isLetter || $0 == "-" }
        switch name {
        case "kernel", "ядро": return .kernel
        case "openrc": return .openrc
        case "containerd": return .containerd
        case "images", "образы": return .images
        case "dockerd": return .dockerd
        case "ready", "готово": return .ready
        default: return nil
        }
    }

    /// Самый поздний этап в хвосте консоли. Пустой хвост — это ядро.
    public static func latest(in lines: [String]) -> BootStage {
        var furthest = BootStage.kernel
        for line in lines {
            if let detected = stage(in: line), detected > furthest { furthest = detected }
        }
        return furthest
    }

    /// Сколько раз в хвосте консоли встречается старт OpenRC.
    ///
    /// Больше одного — гость перезапускался, а не продолжался: в запуске #118
    /// второй `OpenRC is starting up` (12:03:02) пришёл сразу после возврата из
    /// паузы, и по журналу это выглядело как обычная строка загрузки. Пауза
    /// посреди загрузки недопустима (``ScenePark``), а если гость всё же
    /// перезапустился — это обязано быть названо в журнале, а не угадано.
    public static func openrcStarts(in lines: [String]) -> Int {
        lines.reduce(0) { count, line in
            let text = line.lowercased()
            guard text.contains("openrc") else { return count }
            // Строка старта, а не любое упоминание службы: openrc сам пишет
            // «OpenRC is starting up» и «OpenRC 0.64.3» на старте.
            guard text.contains("starting") || text.contains("стартует")
                || text.contains("0.64") else { return count }
            return count + 1
        }
    }
}
