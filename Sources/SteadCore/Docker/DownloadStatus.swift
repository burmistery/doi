// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Слова о загрузке образа — одна модель на всё приложение.
///
/// Строка списка образов, блок прогресса во вкладке «Образы» и карточка
/// контейнера говорят одно и то же: состояние берётся из одной записи
/// (`ImageDownload`), а подписи — отсюда. Третьей реализации статусов быть не
/// должно (`t_f9169416`, `t_7d63356c`): именно из-за неё «начал качать — две
/// минуты тишины» и «скачалось, а конца не видно».
///
/// Состояния по порядку: `получаю манифест…` → `скачивается слой N из M — X из
/// Y МБ` → `распаковка` → `сохранение` → `готов`. Долгая тишина до манифеста
/// называется вслух (`нет ответа от registry, ждём`), отказ — `ошибка` с
/// причиной, а не пустота.
public enum DownloadStatus {
    /// Короткий статус строки списка образов.
    ///
    /// Пишет, где загрузка стоит прямо сейчас, с первого же мига: до ответа
    /// реестра это `получаю манифест…`, а не пустая строка.
    public static func short(_ download: ImageDownload) -> String {
        switch download.state {
        case .done:
            return "готов"
        case .failed:
            return "ошибка"
        case .interrupted:
            return percent(download).map { "прервано на \($0)" } ?? "прервано"
        case .stalled:
            return waitingForManifest(download) ? manifestWait : stallWait
        case .running:
            break
        }
        guard let snapshot = download.snapshot else { return manifest }
        switch snapshot.phase {
        case .starting:
            return manifest
        case .downloading:
            guard snapshot.layersKnown > 0 else { return manifest }
            let layer = "скачивается слой \(currentLayer(snapshot)) из \(snapshot.layersKnown)"
            guard snapshot.hasBytes else { return layer }
            return "\(layer) — \(megabytes(snapshot.downloadedBytes)) из \(megabytes(snapshot.totalBytes))"
        case .extracting:
            return "распаковка"
        case .verifying:
            return "проверка целостности"
        case .registering:
            return "сохранение"
        }
    }

    /// Что происходит словами для блока прогресса: та же правда, но короче —
    /// байты и слои блок показывает отдельной строкой (`facts`).
    public static func detail(_ download: ImageDownload) -> String {
        switch download.state {
        case .done:
            return "готов"
        case .failed:
            return "ошибка"
        case .interrupted:
            return "прервано, можно продолжить"
        case .stalled:
            return waitingForManifest(download) ? manifestWait : stallWait
        case .running:
            break
        }
        guard let snapshot = download.snapshot else { return manifest }
        switch snapshot.phase {
        case .starting:
            return manifest
        case .downloading:
            guard snapshot.layersKnown > 0 else { return manifest }
            return "скачивается слой \(currentLayer(snapshot)) из \(snapshot.layersKnown)"
        case .extracting:
            guard snapshot.layersKnown > 0 else { return "распаковка" }
            return "распаковка слоя \(currentLayer(snapshot)) из \(snapshot.layersKnown)"
        case .verifying:
            // Байты получены — это 100 %, а не 99: дальше названный этап
            // проверки, а не застывшая полоса.
            return "100 % скачано — проверяю целостность (\(min(snapshot.layersDone, snapshot.layersKnown)) из \(max(snapshot.layersKnown, 1)))"
        case .registering:
            return "сохранение образа"
        }
    }

    /// Опора на реальность: байты, слои, скорость и остаток — а не только
    /// проценты. Остаток показывается только пока данные идут: на паузе честнее
    /// «нет данных, ждём», чем вчерашняя скорость (`t_6d0e7bb4`).
    public static func facts(_ download: ImageDownload) -> String {
        guard let snapshot = download.snapshot else { return "ждём ответ реестра" }
        var parts: [String] = []
        if snapshot.hasBytes {
            // Байты и знаменатель — одна и та же сумма слоёв: когда качать
            // нечего, числа совпадают (28 из 28), а не «27 из 28 при 96 %».
            parts.append("скачано \(megabytes(snapshot.downloadedBytes)) из \(megabytes(snapshot.totalBytes))")
        }
        if snapshot.layersKnown > 0 {
            parts.append("слоёв \(min(snapshot.layersDone, snapshot.layersKnown)) из \(snapshot.layersKnown)")
        }
        // Параллельная загрузка видна словами: «качается 3 слоя» — это ответ на
        // «почему сеть занята», а не служебная подробность.
        if snapshot.phase == .downloading, snapshot.activeLayers > 1 {
            parts.append("качается \(snapshot.activeLayers) слоя одновременно")
        }
        if download.state == .running, snapshot.hasEstimate {
            parts.append(speed(snapshot.bytesPerSecond))
            if let seconds = snapshot.secondsRemaining {
                parts.append("осталось \(remaining(seconds))")
            }
        }
        if snapshot.sizeRefined {
            parts.append("размер уточняется")
        }
        if download.attempt > 1 {
            parts.append("попытка \(download.attempt)")
        }
        return parts.isEmpty ? "ждём ответ реестра" : parts.joined(separator: " · ")
    }

    /// Итог загрузки: фактическое время и средняя скорость.
    ///
    /// Нужен, чтобы «15 минут на 372 МБ» было видно сразу, а не выяснялось
    /// опросом владельца: числа остаются в блоке после «готов».
    public static func summary(_ download: ImageDownload) -> String? {
        let seconds = Int(download.elapsed().rounded())
        guard seconds > 0 else { return nil }
        var text = "за \(clock(seconds))"
        let average = download.averageBytesPerSecond()
        if average > 0 {
            text += " · в среднем \(speed(average))"
        }
        return text
    }

    /// Подсказка про медленную сеть: скорость ниже 1 МБ/с дольше 30 с.
    ///
    /// Говорим один раз и словами, а не держим человека перед «висит 15 минут»:
    /// на мобильной сети это норма, и её надо назвать, а не чинить.
    public static func hint(_ download: ImageDownload, at now: Date = Date()) -> String? {
        guard download.isRunning, let slow = download.slowFor(at: now) else { return nil }
        guard slow >= TransferTuning.slowSpeedAfter else { return nil }
        return "медленное соединение — возможно, мобильная сеть"
    }

    /// «застряло на проверке целостности, прошло 34 с» — с названием этапа.
    ///
    /// Молчание после байтов и есть та самая «99 % навсегда»: этап надо назвать
    /// и посчитать, сколько он уже длится.
    public static func stallText(_ download: ImageDownload, silence: TimeInterval) -> String {
        let stage = stageName(download.snapshot?.phase ?? .starting)
        return "застряло на этапе «\(stage)», прошло \(Int(silence.rounded(.down))) с"
    }

    /// Название этапа в винительном падеже — для «застряло на …».
    public static func stageName(_ phase: PullProgress.Phase) -> String {
        switch phase {
        case .starting: return "получение манифеста"
        case .downloading: return "скачивание"
        case .extracting: return "распаковка"
        case .verifying: return "проверка целостности"
        case .registering: return "сохранение образа"
        }
    }

    /// «1:40» — время словами, как в часах блока загрузки.
    public static func clock(_ seconds: Int) -> String {
        let value = max(0, seconds)
        if value < 3600 { return String(format: "%d:%02d", value / 60, value % 60) }
        return String(format: "%d:%02d:%02d", value / 3600, (value % 3600) / 60, value % 60)
    }

    /// «3.4 МБ/с», «870 КБ/с».
    public static func speed(_ bytesPerSecond: Double) -> String {
        "\(megabytes(Int64(max(0, bytesPerSecond))))/с"
    }

    /// «~12 с», «~2 мин», «~1 ч 5 мин».
    public static func remaining(_ seconds: Int) -> String {
        let value = max(0, seconds)
        if value < 60 { return "~\(value) с" }
        if value < 3600 { return "~\(value / 60) мин" }
        let minutes = (value % 3600) / 60
        return minutes > 0 ? "~\(value / 3600) ч \(minutes) мин" : "~\(value / 3600) ч"
    }

    /// Проценты по записи: только когда есть за что зацепиться и это честно
    /// проценты скачивания (не распаковка). После байтов — 100 %, а не 99:
    /// дальше этап проверки называется словами (`detail`).
    public static func percent(_ download: ImageDownload) -> String? {
        guard let snapshot = download.snapshot, snapshot.hasBytes else { return nil }
        guard snapshot.phase == .downloading || snapshot.phase == .verifying
            || snapshot.phase == .registering else { return nil }
        let value = min(100, Int((snapshot.fraction * 100).rounded(.down)))
        return "\(value) %"
    }

    /// Слой, который качается сейчас: номер по порядку, не больше общего числа.
    public static func currentLayer(_ snapshot: PullProgress) -> Int {
        min(snapshot.layersDone + 1, max(snapshot.layersKnown, 1))
    }

    /// Манифест ещё не пришёл: ни размеров, ни слоёв. От этого зависит, что
    /// говорить про тишину — «нет ответа от registry» или «нет данных».
    public static func waitingForManifest(_ download: ImageDownload) -> Bool {
        guard let snapshot = download.snapshot else { return true }
        return snapshot.phase == .starting
    }

    public static func megabytes(_ bytes: Int64) -> String {
        let mb = Double(bytes) / (1024 * 1024)
        if mb >= 10 { return "\(Int(mb.rounded())) МБ" }
        if mb >= 1 { return String(format: "%.1f МБ", mb) }
        return "\(max(0, Int(Double(bytes) / 1024))) КБ"
    }

    /// Сколько ждать до первых байтов: объём уже известен из манифеста, а
    /// скорости ещё нет — считаем по осторожным 5 МБ/с. Дальше скорость и
    /// остаток показывает `facts` по факту (`t_0a098f2a`).
    public static func estimate(_ download: ImageDownload, at now: Date = Date()) -> String? {
        guard let snapshot = download.snapshot, snapshot.totalBytes > 0 else { return nil }
        guard snapshot.phase == .starting else { return nil }
        let remaining = snapshot.totalBytes - snapshot.downloadedBytes
        guard remaining > 0 else { return nil }
        let elapsed = max(now.timeIntervalSince(download.started), 1)
        let speed = snapshot.downloadedBytes > 0
            ? Double(snapshot.downloadedBytes) / elapsed
            : 5 * 1024 * 1024
        guard speed > 0 else { return nil }
        let seconds = Int((Double(remaining) / speed).rounded())
        if seconds < 60 { return "≈ \(max(seconds, 5)) с" }
        return "≈ \(Int((Double(seconds) / 60).rounded(.up))) мин"
    }

    static let manifest = "получаю манифест…"
    static let manifestWait = "нет ответа от registry, ждём"
    static let stallWait = "нет данных, ждём"
}
