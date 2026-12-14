// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI
import UIKit
import SteadCore

/// Что показать в экране ярлыка: ссылка и подпись.
///
/// Отдельный тип, а не пара значений в `@State`: у шторки нужен `Identifiable`,
/// иначе она не откроется из пункта меню.
struct ShortcutTarget: Identifiable {
    let link: SteadDeepLink
    let title: String

    var id: String { link.url.absoluteString }
}

/// Экран «Ярлык»: честный сценарий добавления иконки на экран «Домой».
///
/// Приложение не может положить иконку само — iOS такого не разрешает. Поэтому
/// здесь три шага в «Командах» и ссылка, которую те же «Команды» используют как
/// транспорт. Ничего не обещаем сверх этого.
struct ShortcutHelpView: View {
    /// Ссылка на конкретную запись: её и подставляет команда.
    let link: SteadDeepLink
    /// Что за запись — для заголовка: «Ярлык: Мой веб».
    let title: String

    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var copied = false

    private var linkText: String { link.url.absoluteString }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(L("shortcut.sheet.explain"))
                        .font(.footnote)
                }
                Section(L("shortcut.sheet.actions.title2")) {
                    Text(L("shortcut.sheet.step1"))
                    Text(L("shortcut.sheet.step2"))
                    Text(L("shortcut.sheet.step3"))
                    Button {
                        // `shortcuts://` открывает «Команды»: шаги делает система,
                        // приложение не подменяет системный экран своим.
                        if let url = URL(string: "shortcuts://") { openURL(url) }
                    } label: {
                        Label(L("shortcut.sheet.open.shortcuts"), systemImage: "square.stack.3d.forward.dottedline")
                    }
                }
                Section(L("shortcut.sheet.link")) {
                    Text(linkText)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                    Button {
                        UIPasteboard.general.string = linkText
                        copied = true
                    } label: {
                        Label(
                            copied ? L("common.done") : L("shortcut.button.copy"),
                            systemImage: copied ? "checkmark" : "doc.on.doc"
                        )
                    }
                }
                Section {
                    Text(L("shortcut.sheet.limits"))
                        .font(.footnote)
                        .foregroundStyle(SteadTheme.secondaryText)
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("common.close")) { dismiss() }
                }
            }
        }
    }
}

/// «Поделиться группой»: файл, тумблер секретов и QR для компактных групп.
///
/// Своего экрана «поделиться» нет — файл отдаёт `ShareLink`, а этот экран
/// объясняет, что в файле и чего в нём нет.
struct GroupShareView: View {
    let group: ServiceGroup
    /// Собрать и записать файл: пишет модель, экран не знает про политику секретов.
    let makeFile: (Bool) -> URL?
    /// Данные файла для QR и буфера обмена.
    let makeData: (Bool) -> Data?

    @Environment(\.dismiss) private var dismiss
    @State private var includeSecrets = false
    @State private var fileURL: URL?
    @State private var failed = false
    @State private var qrImage: UIImage?
    @State private var tooBig = false

    /// Сколько байт влезает в QR: версия 40 при уровне M — примерно 2.3 КБ, но
    /// телефон читает крупную сетку хуже, поэтому предел ниже.
    private static let qrLimit = 1200

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(L("group.share.explain"))
                        .font(.footnote)
                    Text(group.name)
                        .font(.headline)
                }
                Section {
                    Toggle(L("config.export.secrets"), isOn: $includeSecrets)
                    Text(L("config.export.secrets.hint"))
                        .font(.footnote)
                        .foregroundStyle(SteadTheme.secondaryText)
                    if includeSecrets {
                        Text(L("config.export.secrets.warning"))
                            .font(.footnote)
                            .foregroundStyle(SteadTheme.failedText)
                    }
                }
                Section {
                    if let fileURL {
                        ShareLink(
                            item: fileURL,
                            preview: SharePreview(fileURL.lastPathComponent)
                        ) {
                            Label(L("card.exportConfig"), systemImage: "square.and.arrow.up")
                        }
                    } else if failed {
                        Text(L("config.export.failed.plain"))
                            .font(.footnote)
                            .foregroundStyle(SteadTheme.failedText)
                    }
                }
                Section(L("group.share.qr.title")) {
                    if let qrImage {
                        Image(uiImage: qrImage)
                            .interpolation(.none)
                            .resizable()
                            .scaledToFit()
                            .frame(maxWidth: 220)
                        Text(L("group.share.qr.note"))
                            .font(.footnote)
                            .foregroundStyle(SteadTheme.secondaryText)
                    } else if tooBig {
                        // Честный отказ: молча спрятать QR значило бы соврать,
                        // что группа «слишком большая» — непонятно почему.
                        Text(L("group.share.qr.too.big"))
                            .font(.footnote)
                            .foregroundStyle(SteadTheme.failedText)
                    }
                }
            }
            .navigationTitle(L("group.share.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("common.close")) { dismiss() }
                }
            }
            // Файл пересобирается при каждом переключении тумблера: то, что
            // уйдёт в лист и в QR, всегда совпадает с тем, что видно на экране.
            .task(id: includeSecrets) {
                fileURL = makeFile(includeSecrets)
                failed = fileURL == nil
                guard let data = makeData(includeSecrets) else {
                    qrImage = nil
                    tooBig = false
                    return
                }
                if data.count <= Self.qrLimit, let text = String(data: data, encoding: .utf8) {
                    qrImage = QRCode.image(for: text)
                    tooBig = qrImage == nil
                } else {
                    qrImage = nil
                    tooBig = true
                }
            }
        }
    }
}

/// Импорт группы: файл или вставка из буфера, «что приедет» и отчёт.
struct ImportGroupView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var showingPicker = false
    @State private var parsed: GroupConfigImporter.Parsed?
    @State private var report: GroupImportReport?
    @State private var errorText: String?
    @State private var conflict: ImportConflict = .rename

    var body: some View {
        NavigationStack {
            Form {
                if let report {
                    reportSection(report)
                } else if let parsed {
                    previewSection
                    conflictSection
                    Section {
                        Button(L("group.import.confirm")) {
                            report = model.importGroupConfig(parsed, conflict: conflict)
                        }
                    }
                } else {
                    Section {
                        Text(L("group.import.explain"))
                            .font(.footnote)
                        Button(L("group.import.choose")) { showingPicker = true }
                        Button(L("group.import.paste")) { pasteFromClipboard() }
                    }
                    if let errorText {
                        Section {
                            Text(errorText)
                                .font(.footnote)
                                .foregroundStyle(SteadTheme.failedText)
                        }
                    }
                }
            }
            .navigationTitle(L("group.import.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("common.close")) { dismiss() }
                }
            }
            .fileImporter(
                isPresented: $showingPicker,
                allowedContentTypes: [.json],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    apply(model.readGroupConfigFile(at: url))
                case .failure:
                    errorText = L("config.import.file.failed")
                }
            }
        }
    }

    private var previewSection: some View {
        Section(L("group.import.preview.title")) {
            if let parsed {
                let file = parsed.file
                Text(L("group.import.preview", file.group.name, file.group.members.count))
                    .font(.headline)
                ForEach(Array(file.group.members.enumerated()), id: \.offset) { _, member in
                    Text(member.displayName)
                        .font(.footnote)
                }
                ForEach(parsed.unknownFields, id: \.self) { field in
                    Text(L("config.import.unknown.field", field))
                        .font(.caption2)
                        .foregroundStyle(SteadTheme.secondaryText)
                }
            }
        }
    }

    private var conflictSection: some View {
        Section(L("config.import.conflict.title")) {
            Picker(L("config.import.conflict.title"), selection: $conflict) {
                Text(L("config.import.conflict.rename", parsed?.file.group.name ?? ""))
                    .tag(ImportConflict.rename)
                Text(L("config.import.conflict.replace", parsed?.file.group.name ?? ""))
                    .tag(ImportConflict.replace)
                Text(L("config.import.conflict.skip", parsed?.file.group.name ?? ""))
                    .tag(ImportConflict.skip)
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }
    }

    private func reportSection(_ report: GroupImportReport) -> some View {
        Section(L("config.import.report.title")) {
            if let group = report.group {
                Text(L("group.import.created", group.name, group.memberIDs.count))
                    .font(.headline)
            }
            if let from = report.renamedFrom {
                Text(L("group.import.renamed", from, report.group?.name ?? from))
            }
            ForEach(report.notes, id: \.self) { note in
                Text(coreText(note))
                    .font(.footnote)
            }
            if !report.missingEnvironment.isEmpty {
                Text(L("config.import.missing.env", report.missingEnvironment.joined(separator: ", ")))
                    .font(.footnote)
                    .foregroundStyle(SteadTheme.attentionText)
            }
            ForEach(report.rejected, id: \.self) { reason in
                Text(coreText(reason))
                    .font(.footnote)
                    .foregroundStyle(SteadTheme.failedText)
            }
        }
    }

    private func pasteFromClipboard() {
        guard let text = UIPasteboard.general.string, let data = text.data(using: .utf8) else {
            errorText = L("group.import.paste.empty")
            return
        }
        apply(GroupConfigImporter.parse(data))
    }

    private func apply(_ result: Result<GroupConfigImporter.Parsed, ServiceConfigError>) {
        switch result {
        case .success(let value):
            parsed = value
            errorText = nil
        case .failure(let error):
            parsed = nil
            errorText = coreText(error.message)
        }
    }
}
