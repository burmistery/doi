// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import CoreImage
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import SteadCore

/// Экспорт настроек сервиса: один тумблер секретов и системный лист.
///
/// Своего экрана «поделиться» нет — файл отдаёт `ShareLink`, а этот экран
/// только объясняет, что в файле и чего в нём нет.
struct ExportServiceConfigView: View {
    let service: CatalogService
    /// Записать файл и вернуть ссылку: пишет модель (`AppModel`), экран не
    /// знает ни про каталог обмена, ни про политику секретов.
    let makeFile: (Bool) -> URL?

    @Environment(\.dismiss) private var dismiss
    @State private var includeSecrets = false
    @State private var fileURL: URL?
    @State private var failed = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(L("config.export.explain"))
                        .font(.footnote)
                    Text(service.resolvedDisplayName)
                        .font(.headline)
                }
                Section {
                    Toggle(L("config.export.secrets"), isOn: $includeSecrets)
                    Text(L("config.export.secrets.hint"))
                        .font(.footnote)
                        .foregroundStyle(SteadTheme.secondaryText)
                    if includeSecrets {
                        // Предупреждение рядом с тумблером: включают осознанно.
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
            }
            .navigationTitle(L("config.export.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("config.export.done")) { dismiss() }
                }
            }
            // Файл пересобирается при каждом переключении тумблера: то, что
            // уйдёт в лист, всегда совпадает с тем, что видно на экране.
            .task(id: includeSecrets) {
                fileURL = makeFile(includeSecrets)
                failed = fileURL == nil
            }
        }
    }
}

/// Импорт настроек: выбор файла, показ «что будет создано», создание сервиса и
/// отчёт.
///
/// Схема повторяет форму «свой сервис»: сначала видно, что приедет, потом
/// подтверждение. Ошибки — строкой на экране, а не алертом на весь экран.
struct ImportServiceConfigView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var showingPicker = false
    @State private var parsed: ConfigImporter.Parsed?
    @State private var report: ImportReport?
    @State private var errorText: String?
    @State private var conflict: ImportConflict = .rename

    var body: some View {
        NavigationStack {
            Form {
                if let report {
                    reportSection(report)
                } else if let parsed {
                    previewSection(parsed.file)
                    conflictSection(parsed.file)
                    Section {
                        Button(L("config.import.confirm")) {
                            self.report = model.importConfig(parsed, conflict: conflict)
                        }
                    }
                } else {
                    Section {
                        Text(L("config.import.explain"))
                            .font(.footnote)
                        Button(L("config.import.choose")) { showingPicker = true }
                    }
                    if let errorText {
                        // Причина отказа — там же, где выбор файла, без шторки
                        // поверх шторки.
                        Section {
                            Text(errorText)
                                .font(.footnote)
                                .foregroundStyle(SteadTheme.failedText)
                        }
                    }
                }
            }
            .navigationTitle(L("config.import.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(report == nil ? L("config.import.cancel") : L("config.export.done")) {
                        dismiss()
                    }
                }
                if report == nil {
                    ToolbarItem(placement: .primaryAction) {
                        Button {
                            showingPicker = true
                        } label: {
                            Image(systemName: "folder")
                        }
                        .accessibilityLabel(L("config.import.choose"))
                    }
                }
            }
            .fileImporter(
                isPresented: $showingPicker,
                allowedContentTypes: [.json]
            ) { result in
                load(result)
            }
        }
    }

    // MARK: - Шаги

    private func load(_ result: Result<URL, Error>) {
        report = nil
        switch result {
        case .success(let url):
            switch model.readConfigFile(at: url) {
            case .success(let value):
                parsed = value
                errorText = nil
                conflict = .rename
            case .failure(let error):
                parsed = nil
                errorText = coreText(error.message)
            }
        case .failure(let error):
            // Отмена выбора — не ошибка: человек передумал.
            if (error as NSError).code != NSUserCancelledError {
                errorText = coreText(error)
            }
        }
    }

    @ViewBuilder
    private func previewSection(_ file: ServiceConfigFile) -> some View {
        let recipe = file.service
        Section {
            Text(L("config.import.explain"))
                .font(.footnote)
            LabeledContent(L("common.name"), value: recipe.displayName)
            LabeledContent(L("service.form.image.name.section"), value: recipe.image)
            if !recipe.ports.isEmpty {
                LabeledContent(L("service.form.ports.section"), value: recipe.ports.joined(separator: ", "))
            }
            if !recipe.volumes.isEmpty {
                LabeledContent(L("service.form.volumes.section"), value: recipe.volumes.joined(separator: ", "))
            }
            if !recipe.environment.isEmpty {
                LabeledContent(
                    L("service.form.env.section"),
                    value: recipe.environment.keys.sorted().joined(separator: ", ")
                )
            }
        } header: {
            Text(L("config.import.preview"))
        } footer: {
            Text(L("config.import.report.hint"))
        }
    }

    @ViewBuilder
    private func conflictSection(_ file: ServiceConfigFile) -> some View {
        if model.configConflict(for: file) != nil {
            Section {
                Picker(L("config.import.conflict.title"), selection: $conflict) {
                    Text(L("config.import.conflict.rename", model.freeDisplayName(for: file)))
                        .tag(ImportConflict.rename)
                    Text(L("config.import.conflict.replace")).tag(ImportConflict.replace)
                    Text(L("config.import.conflict.skip")).tag(ImportConflict.skip)
                }
            } header: {
                Text(L("config.import.conflict", file.service.displayName))
            }
        }
    }

    @ViewBuilder
    private func reportSection(_ report: ImportReport) -> some View {
        Section {
            if let service = report.service, !report.skipped {
                Text(L("config.import.imported", service.resolvedDisplayName))
            } else if report.skipped {
                Text(L("config.import.skipped", parsed?.file.service.displayName ?? ""))
            }
            // Отказы — отдельным блоком: у них есть причина словами.
            if !report.rejected.isEmpty {
                Text(L("config.import.rejected", report.rejected.map(coreText).joined(separator: "; ")))
                    .foregroundStyle(SteadTheme.failedText)
            }
        }
        if !report.missingEnvironment.isEmpty {
            Section {
                Text(L("config.import.missing", report.missingEnvironment.joined(separator: ", ")))
            } header: {
                Text(L("config.import.missing.title"))
            }
        }
        if !report.unknownFields.isEmpty {
            Section {
                Text(L("config.import.unknown", report.unknownFields.joined(separator: ", ")))
            }
        }
        if !report.notes.isEmpty {
            Section {
                ForEach(report.notes, id: \.self) { note in
                    Text(coreText(note))
                        .font(.footnote)
                }
            }
        }
        if report.imported {
            Section {
                Text(L("config.import.report.hint"))
                    .font(.footnote)
            }
        }
    }
}
