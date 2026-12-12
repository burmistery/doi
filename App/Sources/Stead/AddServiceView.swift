// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI
import SteadCore

/// Форма сервиса: и создание, и правка — экран один.
///
/// Порты, тома и переменные вводятся списком: одна строка на значение и кнопка
/// «+», которая добавляет ещё одну. Пустые строки не сохраняются. Проверка
/// ввода — в ядре (`ServiceDraft`), чтобы ошибка была видна до обращения к
/// Docker. Значения передаются буквально, как в одинарных кавычках: docker не
/// подставляет ничего сам, поэтому `$` в переменной — это просто `$`.
/// Правка допустима только для остановленного контейнера: его конфигурация в
/// docker неизменяема.
struct ServiceFormView: View {
    let editing: CatalogService?

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var image: String
    @State private var registry: String
    @State private var containerName: String
    @State private var interactive: Bool
    @State private var hardStop: Bool
    @State private var shell: String
    @State private var ports: [String]
    @State private var volumes: [String]
    @State private var environment: [String]
    @State private var memoryMB: Int
    @State private var advanced: Bool
    @FocusState private var focusedPort: Int?
    @State private var error: String?

    init(editing: CatalogService? = nil) {
        self.editing = editing
        let service = editing
        _image = State(initialValue: service?.image ?? "")
        _registry = State(initialValue: service?.registry ?? "")
        _containerName = State(initialValue: service?.containerName ?? "")
        _interactive = State(initialValue: service?.interactive ?? false)
        _hardStop = State(initialValue: service?.hardStop ?? false)
        _shell = State(initialValue: service?.shell ?? "")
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

    /// Настройки запущенного контейнера менять нельзя: docker пересоздал бы его.
    private var isLocked: Bool {
        guard let editing else { return false }
        return model.isRunning(serviceID: editing.id)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("Образ") {
                    TextField("nginx:alpine", text: $image)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Имя контейнера (необязательно)", text: $containerName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section {
                    DisclosureGroup("Настройки", isExpanded: $advanced) {
                        rows(title: "Порты", placeholder: "80 или 8082:80", values: $ports, portsField: true)
                        volumeRows(values: $volumes)
                        rows(title: "Переменные среды", placeholder: "KEY=VALUE", values: $environment)

                        Stepper("Память: \(memoryMB) МБ", value: $memoryMB, in: 16...3072, step: 64)

                        Toggle("Интерактивный (есть оболочка)", isOn: $interactive)
                        if interactive {
                            TextField("Оболочка: /bin/sh", text: $shell)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.callout.monospaced())
                        }
                    }
                }

                if isLocked {
                    Section {
                        Text("Контейнер запущен — останови его, чтобы менять настройки.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }

                if let error {
                    Section {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(editing == nil ? "Новый контейнер" : "Настройки контейнера")
            .onChange(of: focusedPort) { previous, _ in
                if let previous { normalizePort(at: previous) }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") { save() }
                        .disabled(image.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isLocked)
                }
            }
        }
    }

    @ViewBuilder
    private func rows(
        title: String,
        placeholder: String,
        values: Binding<[String]>,
        portsField: Bool = false
    ) -> some View {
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
                        .keyboardType(portsField ? .numbersAndPunctuation : .default)
                        .focused($focusedPort, equals: portsField ? index : -1)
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

    /// «80» значит «любой свободный порт снаружи»: подставляем его сразу, чтобы
    /// пользователь видел, куда на самом деле попадёт сервис.
    /// Тома с выбором из уже созданных: имя тома и путь внутри контейнера.
    @ViewBuilder
    private func volumeRows(values: Binding<[String]>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Тома")
                .font(.caption)
                .foregroundStyle(.secondary)
            ForEach(values.wrappedValue.indices, id: \.self) { index in
                HStack(spacing: 8) {
                    TextField("имя:/путь", text: values[index])
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.callout.monospaced())
                    if !model.volumes.isEmpty {
                        Menu {
                            ForEach(model.volumes) { volume in
                                Button(volume.name) {
                                    let path = values.wrappedValue[index]
                                        .split(separator: ":", maxSplits: 1)
                                        .dropFirst().first.map(String.init) ?? "/"
                                    values.wrappedValue[index] = "\(volume.name):\(path)"
                                }
                                Button(role: .destructive) {
                                    Task { await model.resetVolume(name: volume.name) }
                                } label: {
                                    Label("Сбросить данные «\(volume.name)»", systemImage: "arrow.counterclockwise")
                                }
                            }
                        } label: {
                            Image(systemName: "list.bullet")
                                .foregroundStyle(.tint)
                        }
                        .accessibilityLabel("Выбрать том")
                    }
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

    private func normalizePort(at index: Int) {
        guard ports.indices.contains(index) else { return }
        let value = ports[index].trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty, value.allSatisfy(\.isNumber), let containerPort = Int(value) else { return }
        // Порты, уже введённые в этой же форме, тоже заняты.
        let taken = Set(ports.enumerated().compactMap { offset, raw -> Int? in
            guard offset != index else { return nil }
            return try? PortMapping.parse(raw).hostPort
        })
        Task {
            // Сначала тот же номер, что внутри: «80» → «80:80». Если занят —
            // свободный из пула.
            let hostPort = await model.suggestHostPort(
                for: editing?.id,
                preferring: containerPort,
                avoiding: taken
            )
            guard ports.indices.contains(index) else { return }
            ports[index] = "\(hostPort):\(containerPort)"
        }
    }

    private func save() {
        error = nil
        for index in ports.indices { normalizePort(at: index) }
        let name = containerName.trimmingCharacters(in: .whitespaces)
        let draft = ServiceDraft(
            image: image,
            registry: registry,
            ports: cleaned(ports),
            volumes: cleaned(volumes),
            environment: cleaned(environment),
            memoryMB: memoryMB,
            // Имя и есть название: держать два поля, где одно — «как звать в
            // списке», а другое — «как звать в docker», бессмысленно.
            containerName: name,
            interactive: interactive,
            hardStop: hardStop,
            shell: shell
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