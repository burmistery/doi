// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI
import SteadCore

/// Форма сервиса: и создание, и правка — экран один.
///
/// Порты, тома и переменные вводятся списком: одна строка на значение и кнопка
/// «+», которая добавляет ещё одну. Пустые строки не сохраняются. Проверка
/// ввода — в ядре (`ServiceDraft`), чтобы ошибка была видна до обращения к
/// Docker. Правка допустима только для остановленного сервиса: конфигурация
/// контейнера в docker неизменяема.
struct ServiceFormView: View {
    let editing: CatalogService?

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var image: String
    @State private var title: String
    @State private var registry: String
    @State private var containerName: String
    @State private var ports: [String]
    @State private var volumes: [String]
    @State private var environment: [String]
    @State private var memoryMB: Int
    @State private var advanced: Bool
    @State private var error: String?

    init(editing: CatalogService? = nil) {
        self.editing = editing
        let service = editing
        _image = State(initialValue: service?.image ?? "")
        _title = State(initialValue: service?.title ?? "")
        _registry = State(initialValue: service?.registry ?? "")
        _containerName = State(initialValue: service?.containerName ?? "")
        _ports = State(initialValue: Self.initialList(service?.ports))
        _volumes = State(initialValue: Self.initialList(service?.volumes))
        _environment = State(
            initialValue: Self.initialList(
                service?.environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
            )
        )
        _memoryMB = State(initialValue: service?.memoryLimitMB ?? 256)
        _advanced = State(initialValue: false)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Образ") {
                    TextField("nginx:alpine", text: $image)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Название (необязательно)", text: $title)
                    TextField("Имя контейнера: nginx (необязательно)", text: $containerName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section {
                    DisclosureGroup("Настройки", isExpanded: $advanced) {
                        TextField("Реестр, например mirror.gcr.io", text: $registry)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()

                        rows(title: "Порты", placeholder: "8082:80", values: $ports)
                        rows(title: "Тома", placeholder: "имя:/путь", values: $volumes)
                        rows(title: "Переменные среды", placeholder: "KEY=VALUE", values: $environment)

                        Stepper("Память: \(memoryMB) МБ", value: $memoryMB, in: 16...3072, step: 64)
                    }
                } footer: {
                    Text("Порт публикуется в loopback телефона. Том с новым именем создаётся автоматически. Значения с $(), обратными кавычками и ; не принимаются.")
                }

                if let error {
                    Section {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(editing == nil ? "Новый сервис" : "Настройки сервиса")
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

    @ViewBuilder
    private func rows(title: String, placeholder: String, values: Binding<[String]>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(values.wrappedValue.indices, id: \.self) { index in
                HStack(spacing: 8) {
                    TextField(placeholder, text: values[index])
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.callout.monospaced())
                    if values.wrappedValue.count > 1 {
                        Button {
                            values.wrappedValue.remove(at: index)
                        } label: {
                            Image(systemName: "minus.circle")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Убрать значение")
                    }
                }
            }
            Button {
                values.wrappedValue.append("")
            } label: {
                Label("Добавить", systemImage: "plus.circle")
                    .font(.callout)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.tint)
        }
        .padding(.vertical, 2)
    }

    private func save() {
        error = nil
        let draft = ServiceDraft(
            image: image,
            title: title,
            registry: registry,
            ports: cleaned(ports),
            volumes: cleaned(volumes),
            environment: cleaned(environment),
            memoryMB: memoryMB,
            containerName: containerName.trimmingCharacters(in: .whitespaces)
        )
        do {
            if let editing {
                try model.updateCustomService(id: editing.id, draft: draft)
            } else {
                try model.addCustomService(draft)
            }
            dismiss()
        } catch {
            self.error = "\(error)"
        }
    }

    private func cleaned(_ values: [String]) -> [String] {
        values
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// Список всегда начинается с одного поля, даже если значений не было.
    private static func initialList(_ values: [String]?) -> [String] {
        guard let values, !values.isEmpty else { return [""] }
        return values
    }
}