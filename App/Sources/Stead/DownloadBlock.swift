// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI
import SteadCore

/// Один блок загрузки образа: имя, проценты, байты и слои, «Отмена».
///
/// Рисуется во вкладке «Образы» (`DownloadStrip` сверху списка), а не окном
/// поверх других экранов: ничего не перекрывает интерфейс. Источник правды —
/// `AppModel.downloading`: блок ничего не помнит сам, уход с вкладки и возврат
/// показывают настоящий прогресс.
struct DownloadBlock: View {
    let reference: String
    let download: AppModel.Download
    let onCancel: () -> Void
    let onRetry: () -> Void
    let onDismiss: () -> Void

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
            Image(systemName: download.failure == nil ? "arrow.down.circle" : "exclamationmark.triangle.fill")
                .font(.footnote)
                .foregroundStyle(download.failure == nil ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.orange))
            Text(Self.shortReference(reference))
                .font(.caption.monospaced())
                .lineLimit(1)
            Spacer(minLength: 0)
            if let failure = download.failure {
                Button("Повторить", action: onRetry)
                    .font(.caption2.weight(.semibold))
                    .buttonStyle(.borderless)
                Button(action: onDismiss) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel("Закрыть сообщение об ошибке")
                .accessibilityIdentifier("download-close-\(reference)")
                .accessibilityHint(failure)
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
            } else {
                ProgressView()
                Text(verbatim: phaseWords)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("download-phase-\(reference)")
            }
            Text(verbatim: factLine)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("download-fact-\(reference)")
            TimelineView(.periodic(from: download.started, by: 1)) { context in
                let seconds = Int(context.date.timeIntervalSince(download.started))
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: "\(Self.clock(seconds)) · \(download.sourceLabel)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    // Застывший процент — это тишина сервера, а не «приложение
                    // повисло»: говорим, что ждём, и сколько уже ждём.
                    if let stall = Self.stallMessage(download, at: context.date) {
                        Text(verbatim: stall)
                            .font(.caption2)
                            .foregroundStyle(.orange)
                            .accessibilityIdentifier("download-stall-\(reference)")
                    }
                }
            }
        }
    }

    /// «Нет данных от сервера, ждём N с» — только когда байты перестали идти.
    static func stallMessage(_ download: AppModel.Download, at now: Date) -> String? {
        guard download.failure == nil else { return nil }
        let anchor = download.lastChange ?? download.started
        return PullStall(lastChange: anchor).message(at: now)
    }

    /// Доля для полосы. `nil` — честного процента нет: байты ещё не пришли
    /// либо скачивание уже кончилось и идёт распаковка/запись.
    private var shownFraction: Double? {
        guard let snapshot = download.snapshot, snapshot.showsPercent else { return nil }
        guard snapshot.phase == .downloading else { return nil }
        return snapshot.fraction
    }

    /// Что происходит словами, когда процентов честных нет.
    private var phaseWords: String {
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
        if snapshot.attempt > 1 {
            parts.append("попытка \(snapshot.attempt)")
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
struct DownloadStrip: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        if !model.downloading.isEmpty {
            VStack(spacing: 8) {
                ForEach(model.downloading.keys.sorted(), id: \.self) { reference in
                    if let download = model.downloading[reference] {
                        DownloadBlock(
                            reference: reference,
                            download: download,
                            onCancel: { model.cancelDownload(reference) },
                            onRetry: { model.retryDownload(reference) },
                            onDismiss: { model.dismissDownloadFailure(reference) }
                        )
                    }
                }
            }
            .animation(.easeInOut(duration: 0.2), value: model.downloading.count)
        }
    }
}
