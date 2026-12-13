// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI
import SteadCore

/// Один блок загрузки образа: имя, проценты, байты и слои, «Отмена».
///
/// Рисуется **один раз** — в корне над `TabView` (`RootView`), поэтому виден на
/// любой вкладке и не расходится с полосой прогресса. Источник правды —
/// `AppModel.downloading`: блок ничего не помнит сам, уход с вкладки и возврат
/// показывают настоящий прогресс.
struct DownloadBlock: View {
    let reference: String
    let download: AppModel.Download
    let onCancel: () -> Void
    let onRetry: () -> Void
    let onDismiss: () -> Void
    let onOpenImages: () -> Void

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
        .padding(.horizontal, 12)
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpenImages)
        // `.contain`, а не `.combine`: кнопки «Отмена» и «Повторить» обязаны
        // остаться отдельными достижимыми элементами для VoiceOver.
        .accessibilityElement(children: .contain)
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
    /// Перерисовка по часам, а не только по событиям: Docker присылает байты
    /// пачками, и пауза в 2 секунды не должна выглядеть зависшим процентом.
    /// Тикает только этот блок — список образов остаётся на месте.
    private var progressDetails: some View {
        TimelineView(.periodic(from: download.started, by: 0.25)) { context in
            let stalled = download.isStalled(at: context.date)
            let downloading = download.snapshot?.phase == .downloading
            VStack(alignment: .leading, spacing: 4) {
                if let fraction = download.progress, downloading, !stalled {
                    ProgressView(value: fraction)
                        // Плавно догоняем измеренное значение между рывками
                        // событий; вперёд быстрее реальности не уходим.
                        .animation(.linear(duration: 0.25), value: fraction)
                    Text(verbatim: "\(Int((fraction * 100).rounded(.down))) %")
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("download-percent-\(reference)")
                } else {
                    ProgressView()
                    Text(verbatim: stalled ? "нет данных о байтах" : phaseWord)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Text(verbatim: factLine(stalled: stalled))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .accessibilityIdentifier("download-facts-\(reference)")
                Text(verbatim: "\(Self.clock(Int(context.date.timeIntervalSince(download.started)))) · \(download.sourceLabel)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    /// Слово вместо процента, когда чисел честных нет.
    private var phaseWord: String {
        switch download.snapshot?.phase {
        case .extracting: return "распаковка"
        case .registering: return "образ записывается"
        case .downloading: return "ждём байты"
        default: return "размер уточняется"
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
    ///
    /// Пока байты не растут, вместо них честно называется фаза и слой: число
    /// байт застыло бы и выглядело обманом.
    private func factLine(stalled: Bool) -> String {
        guard let snapshot = download.snapshot else { return "готовим скачивание" }
        var parts: [String] = []
        if snapshot.hasBytes, !stalled {
            parts.append("скачано \(Self.megabytes(snapshot.downloadedBytes)) из \(Self.megabytes(snapshot.totalBytes))")
        }
        if snapshot.layersKnown > 0 {
            if stalled || snapshot.phase == .extracting {
                let layer = min(snapshot.layersDone + 1, snapshot.layersKnown)
                parts.append("распаковка слоя \(layer) из \(snapshot.layersKnown)")
            } else {
                parts.append("слоёв \(min(snapshot.layersDone, snapshot.layersKnown)) из \(snapshot.layersKnown)")
            }
        }
        if snapshot.retryingLayers > 0 {
            parts.append(snapshot.retryingLayers == 1 ? "повтор слоя" : "повтор слоёв: \(snapshot.retryingLayers)")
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

/// Стопка блоков загрузки — то, что стоит над вкладками.
struct DownloadStrip: View {
    @Environment(AppModel.self) private var model
    let onOpenImages: () -> Void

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
                            onDismiss: { model.dismissDownloadFailure(reference) },
                            onOpenImages: onOpenImages
                        )
                    }
                }
            }
            .padding(.vertical, 8)
            .background(.bar)
            .transition(.move(edge: .top).combined(with: .opacity))
            .animation(.easeInOut(duration: 0.2), value: model.downloading.count)
        }
    }
}
