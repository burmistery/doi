// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI
import SteadCore

/// Форма сервиса: и создание, и правка — экран один.
///
/// Базовый экран минимальный: имя, образ, порт и папка. Всё остальное —
/// переменные среды, ограничение памяти, интерактивный режим и 24 параметра
/// `docker run` — через «+ Добавить параметр»: параметр сначала выбирают из
/// списка с поиском (`ParameterPickerView`), а в форме видно только выбранное.
///
/// Порты, тома и переменные вводятся списком: одна строка на значение и кнопка
/// «+», которая добавляет ещё одну. Пустые строки не сохраняются. Проверка
/// ввода — в ядре (`ServiceDraft`), чтобы ошибка была видна до обращения к
/// Docker. Контейнер создаётся остановленным: запуск — отдельное действие.
///
/// Правка остановленного контейнера разрешена: значения сохраняются, а при
/// запуске контейнер пересоздаётся с ними. У запущенного — запрещена, и запрет
/// называет причину.
struct ServiceFormView: View {
    let editing: CatalogService?
    /// Образ, с которым форма открывается: «Создать контейнер» на карточке
    /// образа подставляет сюда имя, чтобы его не набирали руками.
    let initialImage: String?

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var image: String
    @State private var registry: String
    @State private var containerName: String
    @State private var hardStop: Bool
    @State private var ports: [String]
    @State private var volumes: [String]
    /// Добавленные пункты формы: параметры `docker run`, переменные среды,
    /// память и интерактивный режим. Не добавленное не показывается и в сервис
    /// не попадает — это решает ядро (`ServiceFormParameters`).
    @State private var form: ServiceFormParameters
    /// Расширенные параметры формы: один объект на все поля. Хранится целиком,
    /// поэтому сворачивание блока ничего не теряет.
    @State private var options: ContainerOptions
    /// Открыт список «Добавить параметр».
    @State private var showingParameters = false
    /// Параметры, у которых раскрыт «?».
    @State private var shownHelp: Set<String> = []
    @FocusState private var focusedPort: Int?
    @State private var error: String?
    /// Сохранение идёт: кнопка ждёт, второе нажатие не создаёт второй сервис.
    @State private var saving = false

    init(editing: CatalogService? = nil, initialImage: String? = nil) {
        self.editing = editing
        self.initialImage = initialImage
        let service = editing
        _image = State(initialValue: service?.image ?? initialImage ?? "")
        _registry = State(initialValue: service?.registry ?? "")
        _containerName = State(initialValue: service?.containerName ?? "")
        _hardStop = State(initialValue: service?.hardStop ?? false)
        _ports = State(initialValue: Self.initialList(service?.ports))
        _volumes = State(initialValue: Self.initialList(service?.volumes))
        // Заданные параметры видны сразу: иначе «сохранённое не видно» и человек
        // не понимает, откуда у контейнера DNS, переменные или память.
        _form = State(initialValue: service.map(ServiceFormParameters.init(service:)) ?? ServiceFormParameters())
        let storedOptions = service?.options ?? ContainerOptions()
        _options = State(initialValue: storedOptions)
    }

    /// Честное состояние контейнера: из снимка гостя, а не из кэша запусков.
    private var state: ContainerRuntimeState {
        guard let editing else { return .stopped }
        return model.runtimeState(serviceID: editing.id)
    }

    /// Настройки запущенного контейнера менять нельзя: docker пересоздал бы его.
    private var isLocked: Bool {
        editing != nil && !state.allowsSettingsEdit
    }

    /// Причина запрета — словами: серая кнопка без объяснения выглядит поломкой.
    private var stateNote: String {
        switch state {
        case .running:
            return "Контейнер запущен — настройки менять нельзя: docker не меняет конфигурацию живого контейнера. Останови контейнер, чтобы править."
        case .stopped:
            return "Контейнер остановлен — настройки сохранятся и применятся при запуске."
        case .unknown:
            return "Состояние контейнера неизвестно: среда не отвечает. Настройки сохранятся и применятся при запуске."
        }
    }

    /// Сервис, который уже носит введённое имя контейнера. Пока он есть,
    /// сохранение заблокировано: два сервиса с одним именем сносили контейнер
    /// друг друга при запуске.
    private var nameOwner: CatalogService? {
        ContainerName.conflictingService(
            for: containerName,
            among: model.allServices,
            ignoringID: editing?.id
        )
    }

    /// Образ не введён: без него сохранять нечего — и «Сохранить» недоступна.
    private var imageIsEmpty: Bool {
        image.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(spacing: 8) {
                        TextField("например, nginx:alpine", text: $image)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        if !availableImages.isEmpty {
                            Menu {
                                ForEach(availableImages, id: \.self) { reference in
                                    Button(reference) { image = reference }
                                }
                            } label: {
                                Image(systemName: "list.bullet")
                                    .foregroundStyle(.tint)
                            }
                            .accessibilityLabel("Выбрать скачанный образ")
                        }
                    }
                    TextField("Имя контейнера (необязательно)", text: $containerName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    // Занятое имя — ошибка под полем, а не молчаливое
                    // переименование: пользователь ввёл именно это имя.
                    if let nameOwner {
                        Text("Имя уже занято сервисом «\(nameOwner.title)». Выбери другое.")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                } header: {
                    Text("Образ и имя")
                } footer: {
                    // Пока образа нет, «Сохранить» недоступна — причина написана
                    // здесь словами, а не угадывается по серой кнопке.
                    if imageIsEmpty {
                        Text("Образ не выбран. Введи имя или выбери из скачанных — кнопкой со списком. Пока образа нет, сохранить нельзя.")
                    }
                }

                Section {
                    rows(title: "Порты", placeholder: "80 или 8082:80", values: $ports, portsField: true)
                } header: {
                    Text("Порты")
                } footer: {
                    Text("«80» — тот же номер снаружи, если свободен; занят — приложение сразу предложит ближайший свободный (81 или 79).")
                }

                Section {
                    volumeRows(values: $volumes)
                } header: {
                    Text("Папка")
                } footer: {
                    if !missingVolumes.isEmpty {
                        Text("Тома «\(missingVolumes.joined(separator: "», «"))» нет — создам его при сохранении.")
                    }
                }

                Section {
                    // Только добавленные пункты: переменные среды, память,
                    // интерактивный режим и параметры docker run. Добавлять —
                    // через список с поиском, а не листать двадцать четыре поля.
                    ForEach(form.selected, id: \.self) { id in
                        if let key = ContainerOptions.Key(rawValue: id) {
                            parameterRow(for: key)
                        } else if let field = ContainerParameter.Field(rawValue: id) {
                            fieldRow(field)
                        }
                    }

                    Button {
                        showingParameters = true
                    } label: {
                        Label("Добавить параметр", systemImage: "plus.circle")
                            .font(.callout)
                    }
                } header: {
                    Text("Параметры")
                } footer: {
                    Text("Базовый экран — имя, образ, порт и папка. Переменные среды, память, интерактивный режим и остальные параметры docker run добавляй здесь: обычно они не нужны.")
                }

                if editing != nil {
                    Section {
                        LabeledContent("Состояние", value: state.title)
                        Text(stateNote)
                            .font(.footnote)
                            .foregroundStyle(isLocked ? Color.red : Color.secondary)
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
            .sheet(isPresented: $showingParameters) {
                ParameterPickerView(assigned: Set(form.selected)) { parameter in
                    add(parameter)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Сохранить") {
                        Task { await save() }
                    }
                    .disabled(imageIsEmpty || isLocked || saving || nameOwner != nil)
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
                if portsField, let hint = portHint(for: values.wrappedValue, index: index) {
                    Text(hint)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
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

    /// Тома с выбором из уже созданных: имя тома и путь внутри контейнера.
    @ViewBuilder
    private func volumeRows(values: Binding<[String]>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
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

    // MARK: - Порты

    /// Подсказка под полем: с каким портом снаружи будет опубликован сервис.
    ///
    /// Считается по кэшу занятых портов, без запроса к движку, поэтому
    /// появляется мгновенно — на любое нажатие. Поле не переписываем, пока в нём
    /// курсор: иначе ввод «80» превращался бы в «81:80» посреди набора.
    private func portHint(for values: [String], index: Int) -> String? {
        guard values.indices.contains(index) else { return nil }
        let value = values[index].trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty, value.allSatisfy(\.isNumber), let containerPort = Int(value) else {
            return nil
        }
        let hostPort = model.hostPort(
            preferring: containerPort,
            avoiding: otherHostPorts(in: values, except: index),
            serviceID: editing?.id
        )
        if hostPort == containerPort {
            return "снаружи будет \(hostPort):\(containerPort)"
        }
        return "порт \(containerPort) занят — снаружи будет \(hostPort):\(containerPort)"
    }

    /// Порты из других строк формы: они тоже заняты.
    private func otherHostPorts(in values: [String], except index: Int) -> Set<Int> {
        Set(values.enumerated().compactMap { offset, raw -> Int? in
            guard offset != index else { return nil }
            return try? PortMapping.parse(raw).hostPort
        })
    }

    /// «80» на выходе из поля превращается в «81:80»: так человек видит адрес,
    /// который действительно будет у сервиса. Синхронно — ответ из кэша.
    private func normalizePort(at index: Int) {
        guard ports.indices.contains(index) else { return }
        let value = ports[index].trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty, value.allSatisfy(\.isNumber), let containerPort = Int(value) else { return }
        let hostPort = model.hostPort(
            preferring: containerPort,
            avoiding: otherHostPorts(in: ports, except: index),
            serviceID: editing?.id
        )
        ports[index] = "\(hostPort):\(containerPort)"
    }

    // MARK: - Параметры формы

    private func add(_ parameter: ContainerParameter) {
        form.add(parameter)
    }

    /// Убирает пункт вместе со значением: параметр docker — из `options`,
    /// «своё» поле (среда, память, интерактив) — из формы.
    private func remove(id: String) {
        if let key = ContainerOptions.Key(rawValue: id) {
            options.clear(key)
        }
        form.remove(id: id)
    }

    /// Как выглядит поле параметра: переключатель, список, обычный текст.
    private enum OptionKind {
        case flag
        case list
        case health
        case text
    }

    private func kind(of key: ContainerOptions.Key) -> OptionKind {
        switch key {
        case .privileged, .readOnlyRootfs, .initProcess: return .flag
        case .health: return .health
        case .capAdd, .capDrop, .securityOpt, .dns, .dnsSearch, .dnsOptions,
             .extraHosts, .tmpfs, .ulimits, .sysctls: return .list
        default: return .text
        }
    }

    /// Название пункта, «?» и «убрать»: один заголовок на все виды полей —
    /// и на параметры docker, и на «свои» поля формы.
    private func parameterHeader(_ id: String) -> some View {
        let parameter = ContainerParameterCatalog.parameter(id: id)
        return HStack(spacing: 6) {
            Text(parameter?.title ?? id)
                .font(.callout)
                // Опасный параметр помечен цветом, но не запрещён: решение
                // остаётся за человеком.
                .foregroundStyle(parameter?.risky == true ? Color.orange : Color.primary)
            if let parameter {
                Button {
                    toggleHelp(parameter.id)
                } label: {
                    Image(systemName: "questionmark.circle")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Что значит «\(parameter.title)»")
            }
            Spacer(minLength: 0)
            Button {
                remove(id: id)
            } label: {
                Image(systemName: "minus.circle")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Убрать параметр")
        }
    }

    /// Текст «?»: первая строка — «Обычно не нужно», дальше объяснение.
    @ViewBuilder
    private func helpText(_ id: String) -> some View {
        if let parameter = ContainerParameterCatalog.parameter(id: id),
           shownHelp.contains(parameter.id) {
            VStack(alignment: .leading, spacing: 2) {
                Text(parameter.helpWithHint)
                if !parameter.example.isEmpty {
                    Text("Например: \(parameter.example)")
                        .font(.caption2.monospaced())
                }
                if parameter.risky {
                    Text("Это ослабляет защиту контейнера — включай осознанно.")
                        .foregroundStyle(Color.orange)
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
    }

    private func toggleHelp(_ id: String) {
        if shownHelp.contains(id) {
            shownHelp.remove(id)
        } else {
            shownHelp.insert(id)
        }
    }

    @ViewBuilder
    private func parameterRow(for key: ContainerOptions.Key) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            parameterHeader(key.rawValue)
            switch kind(of: key) {
            case .flag:
                Toggle("Включено", isOn: flagBinding(key))
                    .font(.callout)
            case .list:
                listRow(key)
            case .health:
                healthRow(key)
            case .text:
                textRow(key)
            }
            helpText(key.rawValue)
        }
        .padding(.vertical, 2)
    }

    /// «Своё» поле формы: переменные среды, память, интерактивный режим.
    ///
    /// Живёт в том же списке, что и параметры docker, но значения лежат в
    /// записи сервиса, а не в `ContainerOptions`.
    @ViewBuilder
    private func fieldRow(_ field: ContainerParameter.Field) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            parameterHeader(field.rawValue)
            switch field {
            case .environment:
                listRows($form.environment, placeholder: "KEY=VALUE")
            case .memory:
                Stepper("Память: \(form.memoryMB) МБ", value: $form.memoryMB, in: 16...3072, step: 64)
                    .font(.callout)
            case .interactive:
                Toggle("Включено", isOn: $form.interactive)
                    .font(.callout)
                if form.interactive {
                    TextField("Оболочка: /bin/sh", text: $form.shell)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.callout.monospaced())
                }
            }
            helpText(field.rawValue)
        }
        .padding(.vertical, 2)
    }

    private func textRow(_ key: ContainerOptions.Key) -> some View {
        let parameter = ContainerParameterCatalog.parameter(id: key.rawValue)
        return TextField(parameter?.example ?? "", text: textBinding(key))
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .font(.callout.monospaced())
            .keyboardType(keyboardType(for: key))
    }

    private func listRow(_ key: ContainerOptions.Key) -> some View {
        let example = ContainerParameterCatalog.parameter(id: key.rawValue)?.example ?? ""
        return listRows(listBinding(key), placeholder: example)
    }

    /// Список значений с «+»: одна строка на значение.
    private func listRows(_ values: Binding<[String]>, placeholder: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            // Пустой список всё равно показывает одно поле: иначе непонятно,
            // куда вводить значение.
            ForEach(0..<max(values.wrappedValue.count, 1), id: \.self) { index in
                HStack(spacing: 8) {
                    TextField(placeholder, text: elementBinding(values, index: index))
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
    }

    private func healthRow(_ key: ContainerOptions.Key) -> some View {
        let example = ContainerParameterCatalog.parameter(id: key.rawValue)?.example ?? ""
        return VStack(alignment: .leading, spacing: 6) {
            TextField("Команда, например \(example)", text: healthBinding(\.command))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.callout.monospaced())
            HStack(spacing: 8) {
                TextField("Интервал: 30s", text: healthBinding(\.interval))
                TextField("Таймаут: 5s", text: healthBinding(\.timeout))
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .font(.callout.monospaced())
            TextField("Попыток: 3", text: retriesBinding)
                .keyboardType(.numberPad)
                .font(.callout.monospaced())
        }
    }

    private func keyboardType(for key: ContainerOptions.Key) -> UIKeyboardType {
        switch key {
        case .pidsLimit, .cpus: return .numbersAndPunctuation
        default: return .default
        }
    }

    private func elementBinding(_ values: Binding<[String]>, index: Int) -> Binding<String> {
        Binding(
            get: {
                values.wrappedValue.indices.contains(index) ? values.wrappedValue[index] : ""
            },
            set: { newValue in
                var list = values.wrappedValue
                while list.count <= index { list.append("") }
                list[index] = newValue
                values.wrappedValue = list
            }
        )
    }

    private func flagBinding(_ key: ContainerOptions.Key) -> Binding<Bool> {
        Binding(
            get: {
                switch key {
                case .privileged: return options.privileged ?? false
                case .readOnlyRootfs: return options.readOnlyRootfs ?? false
                case .initProcess: return options.initProcess ?? false
                default: return false
                }
            },
            set: { newValue in
                switch key {
                case .privileged: options.privileged = newValue
                case .readOnlyRootfs: options.readOnlyRootfs = newValue
                case .initProcess: options.initProcess = newValue
                default: break
                }
            }
        )
    }

    private func listBinding(_ key: ContainerOptions.Key) -> Binding<[String]> {
        switch key {
        case .capAdd: return $options.capAdd
        case .capDrop: return $options.capDrop
        case .securityOpt: return $options.securityOpt
        case .dns: return $options.dns
        case .dnsSearch: return $options.dnsSearch
        case .dnsOptions: return $options.dnsOptions
        case .extraHosts: return $options.extraHosts
        case .tmpfs: return $options.tmpfs
        case .ulimits: return $options.ulimits
        case .sysctls: return $options.sysctls
        default: return .constant([])
        }
    }

    private func textBinding(_ key: ContainerOptions.Key) -> Binding<String> {
        Binding(
            get: {
                switch key {
                case .hostname: return options.hostname ?? ""
                case .user: return options.user ?? ""
                case .workdir: return options.workdir ?? ""
                case .entrypoint: return options.entrypoint ?? ""
                case .cmd: return options.cmd ?? ""
                case .stopSignal: return options.stopSignal ?? ""
                case .cpus: return options.cpus ?? ""
                case .pidsLimit: return options.pidsLimit.map(String.init) ?? ""
                case .shmSize: return options.shmSize ?? ""
                case .restart: return options.restart ?? ""
                default: return ""
                }
            },
            set: { newValue in
                let value = newValue.isEmpty ? nil : newValue
                switch key {
                case .hostname: options.hostname = value
                case .user: options.user = value
                case .workdir: options.workdir = value
                case .entrypoint: options.entrypoint = value
                case .cmd: options.cmd = value
                case .stopSignal: options.stopSignal = value
                case .cpus: options.cpus = value
                case .pidsLimit: options.pidsLimit = newValue.trimmingCharacters(in: .whitespaces).isEmpty
                    ? nil
                    : Int(newValue.trimmingCharacters(in: .whitespaces))
                case .shmSize: options.shmSize = value
                case .restart: options.restart = value
                default: break
                }
            }
        )
    }

    private func healthBinding(_ path: WritableKeyPath<ContainerOptions.Healthcheck, String?>) -> Binding<String> {
        Binding(
            get: { options.health?[keyPath: path] ?? "" },
            set: { newValue in
                var health = options.health ?? ContainerOptions.Healthcheck()
                health[keyPath: path] = newValue.isEmpty ? nil : newValue
                options.health = health.isEmpty ? nil : health
            }
        )
    }

    private var retriesBinding: Binding<String> {
        Binding(
            get: { options.health?.retries.map(String.init) ?? "" },
            set: { newValue in
                var health = options.health ?? ContainerOptions.Healthcheck()
                let text = newValue.trimmingCharacters(in: .whitespaces)
                health.retries = text.isEmpty ? nil : Int(text)
                options.health = health.isEmpty ? nil : health
            }
        )
    }

    // MARK: - Сохранение

    private func save() async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        error = nil
        // Голый номер порта превращаем в пару «снаружи:внутри» до проверки.
        for index in ports.indices { normalizePort(at: index) }

        // Тома, которых в госте нет, создаём до сохранения: иначе контейнер
        // упадёт на `docker create` с «no such volume» уже после потери формы.
        for name in missingVolumes {
            await model.createVolume(name: name)
            if !model.volumes.contains(where: { $0.name == name }) {
                error = "Не удалось создать том \(name). Проверь движок и попробуй снова."
                return
            }
        }

        let name = containerName.trimmingCharacters(in: .whitespaces)
        // Пустой объект не храним: «параметров нет» и «пустой набор» — одно и то же.
        let trimmedOptions = options.isEmpty ? nil : options
        var draft = ServiceDraft(
            image: image,
            registry: registry,
            ports: cleaned(ports),
            volumes: cleaned(volumes),
            // Имя и есть название: держать два поля, где одно — «как звать в
            // списке», а другое — «как звать в docker», бессмысленно.
            containerName: name,
            hardStop: hardStop,
            options: trimmedOptions
        )
        // Переменные среды, память и интерактив попадают в сервис только
        // добавленными через «+ Добавить параметр»: поле, которого нет в форме,
        // не должно уходить в docker невидимым.
        form.apply(to: &draft)
        do {
            if let editing {
                try model.updateCustomService(id: editing.id, draft: draft)
            } else {
                // Контейнер создаётся остановленным: запуск — отдельным действием,
                // «запускать сразу» из формы убрано.
                try model.addCustomService(draft)
            }
            dismiss()
        } catch {
            self.error = "\(error)"
        }
    }

    /// Имена образов, которые уже лежат в госте: подсказка у поля образа.
    /// Служебные записи («скачивается…», «жду ответа») в список не попадают.
    private var availableImages: [String] {
        var seen = Set<String>()
        var result: [String] = []
        for image in model.images {
            guard !image.id.hasPrefix("pending-"), !image.id.hasPrefix("downloading-") else { continue }
            for tag in image.repoTags {
                let short = Self.shortReference(tag)
                guard !short.isEmpty, !short.hasPrefix("<none>"), !seen.contains(short) else { continue }
                seen.insert(short)
                result.append(short)
            }
        }
        return result.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    /// Тома из формы, которых в госте нет: их создаём перед сохранением.
    private var missingVolumes: [String] {
        let existing = Set(model.volumes.map { $0.name })
        var found: [String] = []
        for raw in cleaned(volumes) {
            let name = raw.split(separator: ":", maxSplits: 1).first.map(String.init) ?? ""
            guard !name.isEmpty, !existing.contains(name), !found.contains(name) else { continue }
            found.append(name)
        }
        return found
    }

    private static func shortReference(_ tag: String) -> String {
        tag
            .replacingOccurrences(of: "docker.io/library/", with: "")
            .replacingOccurrences(of: "docker.io/", with: "")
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
