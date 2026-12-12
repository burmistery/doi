// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI
import SteadCore

/// Форма «свой сервис»: образ обязателен, остальное — по желанию.
///
/// Полная настройка спрятана под раскрывающийся блок: обычный случай — ввести
/// `nginx:alpine` и нажать «Сохранить». Ввод проверяется здесь же (через
/// `ServiceDraft` в ядре), чтобы ошибка была видна до обращения к Docker.
struct AddServiceView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var image = ""
    @State private var title = ""
    @State private var registry = ""
    @State private var ports = ""
    @State private var volumes = ""
    @State private var environment = ""
    @State private var memoryMB = 256
    @State private var advanced = false
    @State private var error: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Образ") {
                    TextField("nginx:alpine", text: $image)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Название (необязательно)", text: $title)
                }

                Section {
                    DisclosureGroup("Настройки", isExpanded: $advanced) {
                        TextField("Реестр, например mirror.gcr.io", text: $registry)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Порты").font(.caption).foregroundStyle(.secondary)
                            TextField("8082:80", text: $ports, axis: .vertical)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Тома").font(.caption).foregroundStyle(.secondary)
                            TextField("имя:/путь", text: $volumes, axis: .vertical)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Переменные среды").font(.caption).foregroundStyle(.secondary)
                            TextField("KEY=VALUE", text: $environment, axis: .vertical)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                        }
                        Stepper("Память: \(memoryMB) МБ", value: $memoryMB, in: 16...3072, step: 64)
                    }
                } footer: {
                    Text("Каждое значение — с новой строки. Порт публикуется в loopback телефона; том с новым именем создаётся автоматически.")
                }

                if let error {
                    Section {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Новый сервис")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") { save() }
                        .disabled(image.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func save() {
        error = nil
        let draft = ServiceDraft(
            image: image,
            title: title,
            registry: registry,
            ports: lines(ports),
            volumes: lines(volumes),
            environment: lines(environment),
            memoryMB: memoryMB
        )
        do {
            try model.addCustomService(draft)
            dismiss()
        } catch {
            self.error = "\(error)"
        }
    }

    private func lines(_ text: String) -> [String] {
        text
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}
