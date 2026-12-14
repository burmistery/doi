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
    public static func short(_ download: ImageDownload) -> LocalizedMessage {
        switch download.state {
        case .done:
            return .text("download.state.done")
        case .failed:
            return .text("download.state.failed")
        case .interrupted:
            return percent(download).map {
                LocalizedMessage("download.state.interrupted.percent", .text($0))
            } ?? .text("download.state.interrupted")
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
            let layer = LocalizedMessage(
                "download.short.layer",
                .number(currentLayer(snapshot)),
                .number(snapshot.layersKnown)
            )
            guard snapshot.hasBytes else { return layer }
            return LocalizedMessage(
                "download.short.layer.bytes",
                .message(layer),
                .message(megabytes(snapshot.downloadedBytes)),
                .message(megabytes(snapshot.totalBytes))
            )
        case .extracting:
            return .text("download.state.extracting")
        case .verifying:
            return .text("download.state.verifying")
        case .registering:
            return .text("download.state.registering")
        }
    }

    /// Что происходит словами для блока прогресса: та же правда, но короче —
    /// байты и слои блок показывает отдельной строкой (`facts`).
    public static func detail(_ download: ImageDownload) -> LocalizedMessage {
        switch download.state {
        case .done:
            return .text("download.state.done")
        case .failed:
            return .text("download.state.failed")
        case .interrupted:
            return .text("download.state.interrupted.resumable")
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
            return LocalizedMessage(
                "download.short.layer",
                .number(currentLayer(snapshot)),
                .number(snapshot.layersKnown)
            )
        case .extracting:
            guard snapshot.layersKnown > 0 else { return .text("download.state.extracting") }
            return LocalizedMessage(
                "download.detail.extracting.layer",
                .number(currentLayer(snapshot)),
                .number(snapshot.layersKnown)
            )
        case .verifying:
            // Байты получены — это 100 %, а не 99: дальше названный этап
            // проверки, а не застывшая полоса.
            return LocalizedMessage(
                "download.detail.verifying",
                .number(min(snapshot.layersDone, snapshot.layersKnown)),
                .number(max(snapshot.layersKnown, 1))
            )
        case .registering:
            return .text("download.state.registering.image")
        }
    }

    /// Опора на реальность: байты, слои, скорость и остаток — а не только
    /// проценты. Остаток показывается только пока данные идут: на паузе честнее
    /// «нет данных, ждём», чем вчерашняя скорость (`t_6d0e7bb4`).
    /// Части строки идут списком: разделитель — знак препинания, а не слова,
    /// поэтому склейка остаётся у приложения.
    public static func facts(_ download: ImageDownload) -> [LocalizedMessage] {
        guard let snapshot = download.snapshot else { return [manifestWait] }
        var parts: [LocalizedMessage] = []
        if snapshot.hasBytes {
            // Байты и знаменатель — одна и та же сумма слоёв: когда качать
            // нечего, числа совпадают (28 из 28), а не «27 из 28 при 96 %».
            parts.append(LocalizedMessage(
                "download.fact.downloaded",
                .message(megabytes(snapshot.downloadedBytes)),
                .message(megabytes(snapshot.totalBytes))
            ))
        }
        if snapshot.layersKnown > 0 {
            parts.append(LocalizedMessage(
                "download.fact.layers",
                .number(min(snapshot.layersDone, snapshot.layersKnown)),
                .number(snapshot.layersKnown)
            ))
        }
        // Параллельная загрузка видна словами: «качается 3 слоя» — это ответ на
        // «почему сеть занята», а не служебная подробность.
        if snapshot.phase == .downloading, snapshot.activeLayers > 1 {
            parts.append(LocalizedMessage(
                key: "download.fact.parallel",
                values: [],
                plural: snapshot.activeLayers
            ))
        }
        if download.state == .running, snapshot.hasEstimate {
            parts.append(speed(snapshot.bytesPerSecond))
            if let seconds = snapshot.secondsRemaining {
                parts.append(LocalizedMessage("download.fact.remaining", .message(remaining(seconds))))
            }
        }
        if snapshot.sizeRefined {
            parts.append(.text("download.fact.size.refined"))
        }
        if download.attempt > 1 {
            parts.append(LocalizedMessage("download.fact.attempt", .number(download.attempt)))
        }
        return parts.isEmpty ? [manifestWait] : parts
    }

    /// Итог загрузки: фактическое время и средняя скорость.
    ///
    /// Нужен, чтобы «15 минут на 372 МБ» было видно сразу, а не выяснялось
    /// опросом владельца: числа остаются в блоке после «готов».
    public static func summary(_ download: ImageDownload) -> LocalizedMessage? {
        let seconds = Int(download.elapsed().rounded())
        guard seconds > 0 else { return nil }
        var text = LocalizedMessage("download.summary.elapsed", .text(clock(seconds)))
        let average = download.averageBytesPerSecond()
        if average > 0 {
            text = LocalizedMessage("download.summary.average", .message(text), .message(speed(average)))
        }
        return text
    }

    /// Подсказка про медленную сеть: скорость ниже 1 МБ/с дольше 30 с.
    ///
    /// Говорим один раз и словами, а не держим человека перед «висит 15 минут»:
    /// на мобильной сети это норма, и её надо назвать, а не чинить.
    public static func hint(_ download: ImageDownload, at now: Date = Date()) -> LocalizedMessage? {
        guard download.isRunning, let slow = download.slowFor(at: now) else { return nil }
        guard slow >= TransferTuning.slowSpeedAfter else { return nil }
        return .text("download.hint.slow")
    }

    /// «застряло на проверке целостности, прошло 34 с» — с названием этапа.
    ///
    /// Молчание после байтов и есть та самая «99 % навсегда»: этап надо назвать
    /// и посчитать, сколько он уже длится.
    public static func stallText(_ download: ImageDownload, silence: TimeInterval) -> LocalizedMessage {
        LocalizedMessage(
            "download.stall",
            .message(stageName(download.snapshot?.phase ?? .starting)),
            .number(Int(silence.rounded(.down)))
        )
    }

    /// Название этапа в винительном падеже — для «застряло на …».
    public static func stageName(_ phase: PullProgress.Phase) -> LocalizedMessage {
        switch phase {
        case .starting: return .text("download.stage.manifest")
        case .downloading: return .text("download.stage.downloading")
        case .extracting: return .text("download.stage.extracting")
        case .verifying: return .text("download.stage.verifying")
        case .registering: return .text("download.stage.registering")
        }
    }

    /// «1:40» — время словами, как в часах блока загрузки.
    public static func clock(_ seconds: Int) -> String {
        let value = max(0, seconds)
        if value < 3600 { return String(format: "%d:%02d", value / 60, value % 60) }
        return String(format: "%d:%02d:%02d", value / 3600, (value % 3600) / 60, value % 60)
    }

    /// «3.4 МБ/с», «870 КБ/с».
    public static func speed(_ bytesPerSecond: Double) -> LocalizedMessage {
        LocalizedMessage(
            "rate.mb.per.second",
            .message(megabytes(Int64(max(0, bytesPerSecond))))
        )
    }

    /// «~12 с», «~2 мин», «~1 ч 5 мин».
    public static func remaining(_ seconds: Int) -> LocalizedMessage {
        let value = max(0, seconds)
        if value < 60 { return LocalizedMessage("download.remaining.seconds", .number(value)) }
        if value < 3600 { return LocalizedMessage("download.remaining.minutes", .number(value / 60)) }
        let minutes = (value % 3600) / 60
        return minutes > 0
            ? LocalizedMessage("download.remaining.hours.minutes", .number(value / 3600), .number(minutes))
            : LocalizedMessage("download.remaining.hours", .number(value / 3600))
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

    /// «3 МБ», «3.4 МБ», «870 КБ».
    ///
    /// Дробное число форматируется до подстановки: каталог не умеет `%f` с
    /// точностью, а шаблон `%@` принимает уже готовую строку.
    public static func megabytes(_ bytes: Int64) -> LocalizedMessage {
        let mb = Double(bytes) / (1024 * 1024)
        if mb >= 10 { return LocalizedMessage("bytes.mb", .number(Int(mb.rounded()))) }
        if mb >= 1 {
            return LocalizedMessage("bytes.mb.decimal", .text(String(format: "%.1f", mb)))
        }
        return LocalizedMessage(
            "bytes.kb",
            .number(max(0, Int(Double(bytes) / 1024)))
        )
    }

    /// Сколько ждать до первых байтов: объём уже известен из манифеста, а
    /// скорости ещё нет — считаем по осторожным 5 МБ/с. Дальше скорость и
    /// остаток показывает `facts` по факту (`t_0a098f2a`).
    public static func estimate(_ download: ImageDownload, at now: Date = Date()) -> LocalizedMessage? {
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
        if seconds < 60 { return LocalizedMessage("download.estimate.seconds", .number(max(seconds, 5))) }
        return LocalizedMessage(
            "download.estimate.minutes",
            .number(Int((Double(seconds) / 60).rounded(.up)))
        )
    }

    static let manifest = LocalizedMessage.text("download.state.manifest")
    static let manifestWait = LocalizedMessage.text("download.state.waiting.registry")
    static let stallWait = LocalizedMessage.text("download.state.waiting.data")
}
