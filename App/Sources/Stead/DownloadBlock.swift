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

    /// «Уменьшение движения»: блок и так растёт скачками (появился — исчез),
    /// а при включённой настройке движение должно быть тихим, а не резким.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
        .background(SteadTheme.surface, in: RoundedRectangle(cornerRadius: 12))
        .padding(.horizontal, 12)
        .contentShape(Rectangle())
        .onTapGesture(perform: onOpenImages)
        .accessibilityElement(children: .combine)
        // Блок открывает вкладку «Образы», но для VoiceOver он был просто
        // текстом: касание работало только для зрячего.
        .accessibilityAddTraits(.isButton)
        .accessibilityHint("Двойное касание — открыть вкладку «Образы».")
        .accessibilityAction { onOpenImages() }
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: download.failure == nil ? "arrow.down.circle" : "exclamationmark.triangle.fill")
                .font(.footnote)
                .foregroundStyle(download.failure == nil ? AnyShapeStyle(.tint) : AnyShapeStyle(Color.orange))
            Text(Self.shortReference(reference))
                .font(.caption.monospaced())
                .adaptiveLineLimit()
            Spacer(minLength: 0)
            if let failure = download.failure {
                Button("Повторить", action: onRetry)
                    .font(.caption2.weight(.semibold))
                    .buttonStyle(.borderless)
                    .tapTarget()
                Button(action: onDismiss) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(SteadTheme.secondaryText)
                }
                .buttonStyle(.borderless)
                .tapTarget()
                .accessibilityLabel("Закрыть сообщение об ошибке")
                .accessibilityIdentifier("download-close-\(reference)")
                .accessibilityHint(failure)
            } else {
                Button(action: onCancel) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(SteadTheme.secondaryText)
                }
                .buttonStyle(.borderless)
                .tapTarget()
                .accessibilityLabel("Отменить скачивание")
                .accessibilityIdentifier("download-cancel-\(reference)")
            }
        }
    }

    /// Пока загрузка идёт: полоса, проценты и опора на реальность.
    private var progressDetails: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let fraction = download.progress {
                ProgressView(value: fraction)
                Text(verbatim: "\(Int((fraction * 100).rounded(.down))) %")
                    .font(.caption2.monospaced())
                    .foregroundStyle(SteadTheme.secondaryText)
                    .accessibilityIdentifier("download-percent-\(reference)")
            } else {
                ProgressView()
                Text(download.snapshot?.phase == .extracting ? "распаковка" : "размер уточняется")
                    .font(.caption2)
                    .foregroundStyle(SteadTheme.secondaryText)
            }
            Text(verbatim: factLine)
                .font(.caption2)
                .foregroundStyle(SteadTheme.secondaryText)
            TimelineView(.periodic(from: download.started, by: 1)) { context in
                let seconds = Int(context.date.timeIntervalSince(download.started))
                Text(verbatim: "\(Self.clock(seconds)) · \(download.sourceLabel)")
                    .font(.caption2)
                    .foregroundStyle(SteadTheme.secondaryText)
            }
        }
    }

    private func failureDetails(_ failure: String) -> some View {
        Text(failure)
            .font(.caption2)
            .foregroundStyle(SteadTheme.secondaryText)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityIdentifier("download-error-\(reference)")
    }

    /// Опора на реальность: байты и слои, а не только проценты.
    private var factLine: String {
        guard let snapshot = download.snapshot else { return "готовим скачивание" }
        var parts: [String] = []
        if snapshot.hasBytes {
            parts.append("скачано \(Self.megabytes(snapshot.downloadedBytes)) из \(Self.megabytes(snapshot.totalBytes))")
        } else if snapshot.phase == .extracting {
            parts.append("нет данных о байтах")
        }
        if snapshot.layersKnown > 0 {
            parts.append("слоёв \(min(snapshot.layersDone, snapshot.layersKnown)) из \(snapshot.layersKnown)")
        }
        if snapshot.phase == .extracting {
            parts.append("распаковка")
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
            .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: model.downloading.count)
        }
    }
}
