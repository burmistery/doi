// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI
import SteadCore

/// Один блок загрузки образа: имя, проценты, байты и слои, «Отмена».
///
/// Рисуется во вкладке «Образы» (`DownloadStrip` сверху списка), а не окном
/// поверх других экранов: ничего не перекрывает интерфейс. Источник правды —
/// запись загрузки в модели (`ImageDownload`): блок ничего не помнит сам, уход с
/// вкладки и возврат показывают настоящий прогресс. Прерванная загрузка
/// остаётся здесь же с кнопкой «Продолжить» и сохранённым процентом.
/// Подписи состояний — `DownloadStatus` в ядре: те же слова, что в строке списка
/// и на карточке контейнера.
struct DownloadBlock: View {
    let reference: String
    let download: ImageDownload
    let onCancel: () -> Void
    let onRetry: () -> Void
    let onDismiss: () -> Void
    /// Надпись на кнопке входа в реестр. `nil` — отказ не про учётные данные
    /// (нет места, чужой arm64), и кнопка не нужна.
    var signInTitle: LocalizedMessage? = nil
    var onSignIn: () -> Void = {}

    /// «Уменьшение движения»: блок появляется и исчезает, и переход не должен
    /// быть движением, если человек попросил систему его убрать.
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
        .background(SteadTheme.surface, in: RoundedRectangle(cornerRadius: 12))
        .accessibilityElement(children: .combine)
        // Блок ведёт во вкладку «Образы», но для VoiceOver был просто текстом:
        // касание работало только для зрячего.
        .accessibilityAddTraits(.isButton)
        .accessibilityHint(L("download.a11y.openImagesHint"))
    }

    private var header: some View {
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.footnote)
                .foregroundStyle(iconTint)
            Text(Self.shortReference(reference))
                .font(.caption.monospaced())
                .adaptiveLineLimit()
            Spacer(minLength: 0)
            if download.state == .done {
                // Скачано: предлагать нечего, кнопка одна — убрать сообщение.
                Button(action: onDismiss) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(SteadTheme.secondaryText)
                }
                .buttonStyle(.borderless)
                .tapTarget()
                .accessibilityLabel(L("download.close.a11y"))
                .accessibilityIdentifier("download-close-\(reference)")
            } else if isStopped {
                Button(download.state == .interrupted ? L("download.resume") : L("common.retry"), action: onRetry)
                    .font(.caption2.weight(.semibold))
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier(
                        "download-\(download.state == .interrupted ? "resume" : "retry")-\(reference)"
                    )
                Button(action: onDismiss) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(SteadTheme.secondaryText)
                }
                .buttonStyle(.borderless)
                .tapTarget()
                .accessibilityLabel(L("download.close.a11y"))
                .accessibilityIdentifier("download-close-\(reference)")
                .accessibilityHint(download.message.map(coreText) ?? "")
            } else {
                // Отмена доступна всё время загрузки, включая «нет данных, ждём»:
                // реестр может не ответить вовсе, и ждать этого бесконечно нельзя.
                Button(action: onCancel) {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(SteadTheme.secondaryText)
                }
                .buttonStyle(.borderless)
                .tapTarget()
                .accessibilityLabel(L("download.cancel.a11y"))
                .accessibilityIdentifier("download-cancel-\(reference)")
            }
        }
    }

    private var icon: String {
        switch download.state {
        case .running, .stalled: return "arrow.down.circle"
        case .interrupted: return "pause.circle"
        case .done: return "checkmark.circle.fill"
        case .failed: return "exclamationmark.triangle.fill"
        }
    }

    private var iconTint: AnyShapeStyle {
        switch download.state {
        case .running: return AnyShapeStyle(.tint)
        case .done: return AnyShapeStyle(.green)
        case .stalled: return AnyShapeStyle(.secondary)
        case .interrupted: return AnyShapeStyle(SteadTheme.attention)
        case .failed: return AnyShapeStyle(SteadTheme.attention)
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
                    .foregroundStyle(SteadTheme.secondaryText)
                    .accessibilityIdentifier("download-percent-\(reference)")
            } else if download.isRunning {
                ProgressView()
                Text(verbatim: coreText(DownloadStatus.detail(download)))
                    .font(.caption2)
                    .foregroundStyle(SteadTheme.secondaryText)
                    .accessibilityIdentifier("download-phase-\(reference)")
            } else {
                // Остановленная загрузка без честного процента: спиннер здесь
                // врал бы «работаю», вместо него — что делать дальше.
                Text(verbatim: coreText(DownloadStatus.detail(download)))
                    .font(.caption2)
                    .foregroundStyle(SteadTheme.secondaryText)
                    .accessibilityIdentifier("download-phase-\(reference)")
            }
            if download.state == .stalled {
                // Байтов или манифеста нет дольше десяти секунд: говорим об этом
                // прямо, но загрузку не трогаем — связь может вернуться.
                Text(verbatim: coreText(DownloadStatus.short(download)))
                    .font(.caption2)
                    .foregroundStyle(SteadTheme.secondaryText)
                    .accessibilityIdentifier("download-stall-\(reference)")
            }
            Text(verbatim: DownloadStatus.facts(download).map(coreText).joined(separator: " · "))
                .font(.caption2)
                .foregroundStyle(SteadTheme.secondaryText)
                .accessibilityIdentifier("download-fact-\(reference)")
            // Медленная сеть называется словами через 30 с: «висит 15 минут» —
            // это наша неисправность или честная мобильная сеть, и человек
            // должен видеть, что именно (`t_ba54b60d`).
            TimelineView(.periodic(from: download.started, by: 1)) { context in
                if let hint = DownloadStatus.hint(download, at: context.date) {
                    Text(verbatim: coreText(hint))
                        .font(.caption2)
                        .foregroundStyle(SteadTheme.attention)
                        .accessibilityIdentifier("download-slow-\(reference)")
                }
                if let summary = DownloadStatus.summary(download) {
                    Text(verbatim: coreText(summary))
                        .font(.caption2.monospaced())
                        .foregroundStyle(SteadTheme.secondaryText)
                        .accessibilityIdentifier("download-summary-\(reference)")
                }
            }
            // Объём известен, а байты ещё не пошли: говорим, сколько ждать —
            // для двухгигабайтного образа это важнее процентов. Дальше скорость
            // и остаток приходят из `facts` по факту.
            if let estimate = DownloadStatus.estimate(download) {
                Text(verbatim: coreText(estimate))
                    .font(.caption2)
                    .foregroundStyle(SteadTheme.secondaryText)
                    .accessibilityIdentifier("download-estimate-\(reference)")
            }
            TimelineView(.periodic(from: download.started, by: 1)) { context in
                let seconds = Int(context.date.timeIntervalSince(download.started))
                Text(verbatim: "\(Self.clock(seconds)) · \(coreText(download.sourceLabel))")
                    .font(.caption2)
                    .foregroundStyle(SteadTheme.secondaryText)
            }
        }
    }

    /// Доля для полосы. `nil` — честного процента нет: байты ещё не пришли.
    /// Когда байты получены, полоса стоит на 100 %, а этап проверки назван
    /// словами (`detail`): застывших 99 % не бывает. У прерванной загрузки
    /// процент показывается: это место, с которого продолжим.
    private var shownFraction: Double? {
        guard let snapshot = download.snapshot, snapshot.hasBytes else { return nil }
        switch snapshot.phase {
        case .downloading, .verifying, .registering:
            return min(1, snapshot.fraction)
        case .starting, .extracting:
            return nil
        }
    }

    private func failureDetails(_ failure: LocalizedMessage) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            // Слово «ошибка» и причина — одной строкой: отказ, случившийся мгновенно,
            // иначе выглядел бы просто куском текста без статуса (`t_7d63356c`).
            Text(verbatim: "\(coreText(DownloadStatus.short(download))): \(coreText(failure))")
                .font(.caption2)
                .foregroundStyle(SteadTheme.secondaryText)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("download-error-\(reference)")
            // Лимит Docker Hub и закрытый образ лечатся входом: предлагаем его
            // здесь же, у самой причины, а не в дальнем разделе настроек.
            if let signInTitle {
                Button(coreText(signInTitle), action: onSignIn)
                    .font(.caption2.weight(.semibold))
                    .buttonStyle(.bordered)
                    .accessibilityIdentifier("download-signin-\(reference)")
            }
        }
    }

    static func shortReference(_ reference: String) -> String {
        // Длинные адреса режем с начала: важно имя образа, а не реестр.
        guard let slash = reference.lastIndex(of: "/"), reference.distance(from: reference.startIndex, to: slash) > 14 else {
            return reference
        }
        return String(reference[reference.index(after: slash)...])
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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
                        // Подпись — короткое написание; ключом записи остаётся
                        // каноническая ссылка (`t_322a4e89`).
                        reference: download.display,
                        download: download,
                        onCancel: { model.cancelDownload(download.reference) },
                        onRetry: { model.retryDownload(download.reference) },
                        onDismiss: { model.dismissDownloadFailure(download.reference) },
                        signInTitle: model.downloadSignInTitles[download.reference],
                        onSignIn: { model.requestRegistrySignIn() }
                    )
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: records.count)
        }
    }
}
