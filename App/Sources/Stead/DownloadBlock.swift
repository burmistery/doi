// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI
import SteadCore

/// Слова о загрузке образа — в одном месте.
///
/// Строка списка образов, блок прогресса и карточка контейнера говорят одно и
/// то же: состояние берётся из одной записи (`ImageDownload`), а не собирается
/// каждой вьюхой по-своему (`t_f9169416`).
enum DownloadWords {
    /// «скачивается 31 %», «нет данных, ждём», «прервано», «ошибка».
    static func short(_ download: ImageDownload) -> String {
        switch download.state {
        case .running:
            return percent(download).map { "скачивается \($0)" } ?? "скачивается…"
        case .stalled:
            return "нет данных, ждём"
        case .interrupted:
            return percent(download).map { "прервано на \($0)" } ?? "прервано"
        case .failed:
            return "не скачался"
        }
    }

    /// Проценты по записи: только когда есть за что зацепиться и это честно
    /// проценты скачивания (не распаковка и не запись образа).
    static func percent(_ download: ImageDownload) -> String? {
        guard let snapshot = download.snapshot, snapshot.hasBytes, snapshot.phase == .downloading else {
            return nil
        }
        return "\(Int((snapshot.fraction * 100).rounded(.down))) %"
    }
}

/// Один блок загрузки образа: имя, проценты, байты и слои, «Отмена».
///
/// Рисуется во вкладке «Образы» (`DownloadStrip` сверху списка), а не окном
/// поверх других экранов: ничего не перекрывает интерфейс. Источник правды —
/// запись загрузки в модели (`ImageDownload`): блок ничего не помнит сам, уход с
/// вкладки и возврат показывают настоящий прогресс. Прерванная загрузка
/// остаётся здесь же с кнопкой «Продолжить» и сохранённым процентом.
struct DownloadBlock: View {
    let reference: String
    let download: ImageDownload
    let onCancel: () -> Void
    let onRetry: () -> Void
    let onDismiss: () -> Void

    /// Загрузка остановлена: прогресс сохранён, дальше — по кнопке.
    private var isStopped: Bool { !download.isRunning }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            if let failure = download.failure {
                failureDetails(failure)
            } else {
                progressDetails
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.footnote)
                .foregroundStyle(iconTint)
            Text(Self.shortReference(reference))
                .font(.caption.monospaced())
                .lineLimit(1)
            Spacer(minLength: 0)
            if isStopped {
                Button(download.state == .interrupted ? "Продолжить" : "Повторить", action: onRetry)
                    .font(.caption2.weight(.semibold))
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier(
                        "download-\(download.state == .interrupted ? "resume" : "retry")-\(reference)"
                    )
                Button(action: onDismiss) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Закрыть сообщение о загрузке")
                .accessibilityIdentifier("download-close-\(reference)")
                .accessibilityHint(download.message ?? "")
            } else {
                Button(action: onCancel) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Отменить скачивание")
                .accessibilityIdentifier("download-cancel-\(reference)")
            }
        }
    }

    private var icon: String {
        switch download.state {
        case .running, .stalled: return "arrow.down.circle"
        case .interrupted: return "pause.circle"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    private var iconTint: AnyShapeStyle {
        switch download.state {
        case .running: return AnyShapeStyle(.tint)
        case .stalled: return AnyShapeStyle(.secondary)
        case .interrupted: return AnyShapeStyle(Color.orange)
        case .failed: return AnyShapeStyle(Color.orange)
        }
    }

    /// Пока загрузка идёт: полоса, проценты и опора на реальность.
    ///
    /// Проценты показываются **только пока идут байты**. Скачали — идёт
    /// распаковка или запись: вместо застывшего «96 %» говорим словами, что
    /// происходит (замечание владельца, `t_9f343b4c`).
    private var progressDetails: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let fraction = shownFraction {
                ProgressView(value: fraction)
                    .animation(.linear(duration: 0.3), value: fraction)
                Text(verbatim: "\(Int((fraction * 100).rounded(.down))) %")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("download-percent-\(reference)")
            } else if download.isRunning {
                ProgressView()
                Text(verbatim: (download.state == .stalled ? "нет данных" : phaseWords))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("download-phase-\(reference)")
            } else {
                // Остановленная загрузка без честного процента: спиннер здесь
                // врал бы «работаю», вместо него — что делать дальше.
                Text(verbatim: "прервано, можно продолжить")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("download-phase-\(reference)")
            }
            if download.state == .stalled {
                // Байтов нет дольше десяти секунд: говорим об этом прямо, но
                // загрузку не трогаем — связь может вернуться.
                Text(verbatim: "нет данных, ждём")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("download-stall-\(reference)")
            }
            Text(verbatim: factLine)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("download-fact-\(reference)")
            TimelineView(.periodic(from: download.started, by: 1)) { context in
                let seconds = Int(context.date.timeIntervalSince(download.started))
                Text(verbatim: "\(Self.clock(seconds)) · \(download.sourceLabel)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Доля для полосы. `nil` — честного процента нет: байты ещё не пришли
    /// либо скачивание уже кончилось и идёт распаковка/запись. У прерванной
    /// загрузки процент показывается: это место, с которого продолжим.
    private var shownFraction: Double? {
        guard let snapshot = download.snapshot, snapshot.hasBytes else { return nil }
        guard snapshot.phase == .downloading else { return nil }
        return snapshot.fraction
    }

    /// Что происходит словами, когда процентов честных нет.
    private var phaseWords: String {
        if download.state == .interrupted { return "прервано" }
        guard let snapshot = download.snapshot else { return "готовим скачивание" }
        switch snapshot.phase {
        case .starting:
            return "готовим скачивание"
        case .downloading:
            return snapshot.hasBytes ? "скачивание" : "размер уточняется"
        case .extracting:
            // Слоёв станет больше, чем «готово»: распаковка идёт по одному.
            guard snapshot.layersKnown > 0 else { return "распаковка" }
            let current = min(snapshot.layersDone + 1, snapshot.layersKnown)
            return "распаковка слоя \(current) из \(snapshot.layersKnown)"
        case .registering:
            return "сохранение образа"
        }
    }

    private func failureDetails(_ failure: String) -> some View {
        Text(failure)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("download-error-\(reference)")
    }

    /// Опора на реальность: байты и слои, а не только проценты.
    private var factLine: String {
        guard let snapshot = download.snapshot else { return "ждём ответ реестра" }
        var parts: [String] = []
        if snapshot.hasBytes {
            // Байты и знаменатель — одна и та же сумма слоёв: когда качать
            // нечего, числа совпадают (28 из 28), а не «27 из 28 при 96 %».
            parts.append("скачано \(Self.megabytes(snapshot.downloadedBytes)) из \(Self.megabytes(snapshot.totalBytes))")
        }
        if snapshot.layersKnown > 0 {
            parts.append("слоёв \(min(snapshot.layersDone, snapshot.layersKnown)) из \(snapshot.layersKnown)")
        }
        if snapshot.sizeRefined {
            parts.append("размер уточняется")
        }
        if download.attempt > 1 {
            parts.append("попытка \(download.attempt)")
        }
        return parts.isEmpty ? "ждём ответ реестра" : parts.joined(separator: " · ")
    }

    static func shortReference(_ reference: String) -> String {
        // Длинные адреса режем с начала: важно имя образа, а не реестр.
        guard let slash = reference.lastIndex(of: "/"), reference.distance(from: reference.startIndex, to: slash) > 14 else {
            return reference
        }
        return String(reference[reference.index(after: slash)...])
    }

    static func megabytes(_ bytes: Int64) -> String {
        let mb = Double(bytes) / (1024 * 1024)
        if mb >= 10 { return "\(Int(mb.rounded())) МБ" }
        if mb >= 1 { return String(format: "%.1f МБ", mb) }
        return "\(max(0, Int(Double(bytes) / 1024))) КБ"
    }

    static func clock(_ seconds: Int) -> String {
        String(format: "%d:%02d", seconds / 60, seconds % 60)
    }
}

/// Стопка блоков загрузки — верх вкладки «Образы».
///
/// Отдельный блок в списке, а не `safeAreaInset` в корне: прогресс не плавает
/// поверх других экранов и не перекрывает интерфейс (замечание владельца).
/// Записи берутся из модели загрузок, поэтому блок показывает ровно то, что
/// есть, и после перезапуска приложения — «прервано, продолжить».
struct DownloadStrip: View {
    @Environment(AppModel.self) private var model

    /// Идущие и остановленные загрузки: в порядке старта, а не по алфавиту —
    /// так строки не перескакивают местами по ходу дела.
    private var records: [ImageDownload] {
        model.downloads.records.sorted { $0.startedAt < $1.startedAt }
    }

    var body: some View {
        if !records.isEmpty {
            VStack(spacing: 8) {
                ForEach(records) { download in
                    DownloadBlock(
                        reference: download.reference,
                        download: download,
                        onCancel: { model.cancelDownload(download.reference) },
                        onRetry: { model.retryDownload(download.reference) },
                        onDismiss: { model.dismissDownloadFailure(download.reference) }
                    )
                }
            }
            .animation(.easeInOut(duration: 0.2), value: records.count)
        }
    }
}
