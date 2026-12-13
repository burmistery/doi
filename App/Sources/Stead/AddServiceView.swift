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
    /// Образ, с которым форма открывается: «Создать контейнер» на карточке
    /// образа подставляет сюда имя, чтобы его не набирали руками.
    let initialImage: String?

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
    /// Расширенные параметры формы: один объект на все поля. Хранится целиком,
    /// поэтому сворачивание блока ничего не теряет.
    @State private var options: ContainerOptions
    /// Раскрыт блок «Расширенные».
    @State private var advancedOptions: Bool
    /// Запускать контейнер сразу после сохранения.
    @State private var startAfterCreate: Bool
    /// Параметры, у которых раскрыт «?».
    @State private var shownHelp: Set<String> = []
    @FocusState private var focusedPort: Int?
    @State private var error: String?
    /// Сохранение идёт: кнопка ждёт, второе нажатие не создаёт второй сервис.
    @State private var saving = false
    /// Подсказка «как будет опубликован порт» под полем, пока в нём только
    /// номер внутри контейнера. Само поле не переписываем, чтобы не мешать вводу.
    @State private var portHints: [Int: String] = [:]
    @State private var portHintTask: Task<Void, Never>?

    init(editing: CatalogService? = nil, initialImage: String? = nil) {
        self.editing = editing
        self.initialImage = initialImage
        let service = editing
        _image = State(initialValue: service?.image ?? initialImage ?? "")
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
        // Параметры открываем сразу, если они заданы: иначе «сохранённое не
        // видно» и человек не понимает, откуда у контейнера DNS.
        _options = State(initialValue: service?.options ?? ContainerOptions())
        _advanced = State(initialValue: false)
        _advancedOptions = State(initialValue: !(service?.options?.isEmpty ?? true))
        _startAfterCreate = State(initialValue: service?.startsAfterCreate ?? true)
    }

    /// Настройки запущенного контейнера менять нельзя: docker пересоздал бы его.
    private var isLocked: Bool {
        guard let editing else { return false }
        return model.isRunning(serviceID: editing.id)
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
                        Text("Имя уже занято контейнером «\(nameOwner.title)». Выбери другое.")
                            .font(.caption)
                            .foregroundStyle(.red)
                    }
                } header: {
                    Text("Образ")
                } footer: {
                    // Пока образа нет, «Сохранить» недоступна — причина написана
                    // здесь словами, а не угадывается по серой кнопке.
                    if imageIsEmpty {
                        Text("Образ не выбран. Введи имя или выбери из скачанных — кнопкой со списком. Пока образа нет, сохранить нельзя.")
                    }
                }

                Section {
                    DisclosureGroup("Настройки", isExpanded: $advanced) {
                        rows(title: "Порты", placeholder: "80 или 8082:80", values: $ports, portsField: true)
                        volumeRows(values: $volumes)
                        rows(title: "Переменные окружения", placeholder: "KEY=VALUE", values: $environment)

                        Stepper("Память: \(memoryMB) МБ", value: $memoryMB, in: 16...3072, step: 64)

                        Toggle("Интерактивный (есть оболочка)", isOn: $interactive)
                        if interactive {
                            TextField("Оболочка: /bin/sh", text: $shell)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .font(.callout.monospaced())
                        }
                    }

                    Toggle("Запускать сразу", isOn: $startAfterCreate)
                }

                // Расширенные параметры под раскрытием: 24 пункта в плоском
                // списке — каша, поэтому блок свёрнут, а у каждого пункта есть
                // «?» с объяснением и примером.
                Section {
                    DisclosureGroup(isExpanded: $advancedOptions) {
                        ForEach(ContainerParameter.Group.allCases.filter { $0 != .basic }, id: \.self) { group in
                            let parameters = ContainerParameterCatalog.parameters(in: group)
                            if !parameters.isEmpty {
                                optionGroupHeader(group)
                                ForEach(parameters) { parameter in
                                    parameterRow(parameter)
                                }
                            }
                        }
                    } label: {
                        Label("Расширенные — нужны не всем", systemImage: "slider.horizontal.3")
                    }
                } footer: {
                    Text("Параметры, которых нет в Docker, здесь не показываются: вместо молчаливого «применилось» вы увидите отказ с названием параметра.")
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
                if let previous { Task { await normalizePort(at: previous) } }
            }
            .onChange(of: ports) { _, values in
                updatePortHint(for: values)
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
                if portsField, let hint = portHints[index] {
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

    /// «80» значит «любой свободный порт снаружи»: подставляем его сразу, чтобы
    /// пользователь видел, куда на самом деле попадёт сервис.
    /// Тома с выбором из уже созданных: имя тома и путь внутри контейнера.
    @ViewBuilder
    private func volumeRows(values: Binding<[String]>) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Папки с данными")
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
                        .accessibilityLabel("Выбрать папку с данными")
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
            if !missingVolumes.isEmpty {
                Text("Папки с данными «\(missingVolumes.joined(separator: "», «"))» нет — создам её при сохранении.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }

    /// Подставляет свободный порт снаружи, если в поле только номер внутри
    /// контейнера. Асинхронно, потому что занятость портов спрашивается у движка;
    /// `save()` ждёт эту функцию, иначе сохранялся бы голый `80`.
    private func normalizePort(at index: Int) async {
        guard ports.indices.contains(index) else { return }
        let value = ports[index].trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty, value.allSatisfy(\.isNumber), let containerPort = Int(value) else { return }
        // Порты, уже введённые в этой же форме, тоже заняты.
        let taken = Set(ports.enumerated().compactMap { offset, raw -> Int? in
            guard offset != index else { return nil }
            return try? PortMapping.parse(raw).hostPort
        })
        // Сначала тот же номер, что внутри: «80» → «80:80». Если занят —
        // свободный из пула.
        let hostPort = await model.suggestHostPort(
            for: editing?.id,
            preferring: containerPort,
            avoiding: taken
        )
        guard ports.indices.contains(index) else { return }
        ports[index] = "\(hostPort):\(containerPort)"
        portHints[index] = nil
    }

    /// Пока в поле только номер внутри контейнера, показываем, с каким портом
    /// снаружи он будет опубликован. Это ответ на «предлагать порт при
    /// создании», не переписывая поле под курсором.
    private func updatePortHint(for values: [String]) {
        portHintTask?.cancel()
        guard let index = focusedPort, values.indices.contains(index) else {
            portHints = [:]
            return
        }
        let value = values[index].trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty, value.allSatisfy(\.isNumber), let containerPort = Int(value) else {
            portHints = [:]
            return
        }
        portHintTask = Task {
            // Пауза в наборе: на каждой цифре порт у движка не спрашиваем.
            try? await Task.sleep(for: .milliseconds(400))
            guard !Task.isCancelled else { return }
            let taken = Set(ports.enumerated().compactMap { offset, raw -> Int? in
                guard offset != index else { return nil }
                return try? PortMapping.parse(raw).hostPort
            })
            let hostPort = await model.suggestHostPort(
                for: editing?.id,
                preferring: containerPort,
                avoiding: taken
            )
            guard !Task.isCancelled, ports.indices.contains(index) else { return }
            portHints = [index: "снаружи будет \(hostPort):\(containerPort)"]
        }
    }

    // MARK: - Расширенные параметры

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

    @ViewBuilder
    private func optionGroupHeader(_ group: ContainerParameter.Group) -> some View {
        Text(group.title)
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    /// Название пункта и «?»: объяснение раскрывается под полем, а не уводит
    /// на отдельный экран — форма остаётся на месте.
    private func parameterLabel(_ parameter: ContainerParameter) -> some View {
        HStack(spacing: 6) {
            Text(parameter.title)
                .font(.callout)
                // Опасный параметр помечен цветом, но не запрещён: решение
                // остаётся за человеком.
                .foregroundStyle(parameter.risky ? Color.orange : Color.primary)
            Button {
                toggleHelp(parameter.id)
            } label: {
                Image(systemName: "questionmark.circle")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Что значит «\(parameter.title)»")
            Spacer(minLength: 0)
        }
    }

    @ViewBuilder
    private func helpText(_ parameter: ContainerParameter) -> some View {
        if shownHelp.contains(parameter.id) {
            VStack(alignment: .leading, spacing: 2) {
                Text(parameter.help)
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
    private func parameterRow(_ parameter: ContainerParameter) -> some View {
        if let key = parameter.key {
            switch kind(of: key) {
            case .flag:
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(isOn: flagBinding(key)) { parameterLabel(parameter) }
                    helpText(parameter)
                }
            case .list:
                listRow(parameter, key: key)
            case .health:
                healthRow(parameter)
            case .text:
                textRow(parameter, key: key)
            }
        }
    }

    private func textRow(_ parameter: ContainerParameter, key: ContainerOptions.Key) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            parameterLabel(parameter)
            TextField(parameter.example, text: textBinding(key))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.callout.monospaced())
                .keyboardType(keyboardType(for: key))
            helpText(parameter)
        }
        .padding(.vertical, 2)
    }

    private func listRow(_ parameter: ContainerParameter, key: ContainerOptions.Key) -> some View {
        let values = listBinding(key)
        return VStack(alignment: .leading, spacing: 6) {
            parameterLabel(parameter)
            // Пустой список всё равно показывает одно поле: иначе непонятно,
            // куда вводить значение.
            ForEach(0..<max(values.wrappedValue.count, 1), id: \.self) { index in
                HStack(spacing: 8) {
                    TextField(parameter.example, text: elementBinding(values, index: index))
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
            helpText(parameter)
        }
        .padding(.vertical, 2)
    }

    private func healthRow(_ parameter: ContainerParameter) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            parameterLabel(parameter)
            TextField("Команда, например \(parameter.example)", text: healthBinding(\.command))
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
            helpText(parameter)
        }
        .padding(.vertical, 2)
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

    private func save() async {
        guard !saving else { return }
        saving = true
        defer { saving = false }
        error = nil
        for index in ports.indices { await normalizePort(at: index) }

        // Тома, которых в госте нет, создаём до сохранения: иначе контейнер
        // упадёт на `docker create` с «no such volume» уже после потери формы.
        for name in missingVolumes {
            await model.createVolume(name: name)
            if !model.volumes.contains(where: { $0.name == name }) {
                error = "Не удалось создать папку с данными \(name). Проверь Docker и попробуй снова."
                return
            }
        }

        let name = containerName.trimmingCharacters(in: .whitespaces)
        // Пустой объект не храним: «параметров нет» и «пустой набор» — одно и то же.
        let trimmedOptions = options.isEmpty ? nil : options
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
            shell: shell,
            options: trimmedOptions,
            startAfterCreate: startAfterCreate
        )
        do {
            if let editing {
                try model.updateCustomService(id: editing.id, draft: draft)
            } else {
                let created = try model.addCustomService(draft)
                if startAfterCreate {
                    // Запуск не ждём: карточка сразу показывает «создаю
                    // контейнер…», а форма закрывается.
                    Task { await model.startService(created) }
                }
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
    ///
    /// Тома, которые уже были у сервиса, не трогаем: старый docker-том живёт
    /// в `docker-data.img` и ещё не перенесён (этап 5). Создание пустого
    /// каталога с тем же именем молча подменило бы bind'ом его данные.
    private var missingVolumes: [String] {
        let existing = Set(model.volumes.map { $0.name })
        let alreadyMine = Set((editing?.volumes ?? []).compactMap { raw in
            raw.split(separator: ":", maxSplits: 1).first.map(String.init)
        })
        var found: [String] = []
        for raw in cleaned(volumes) {
            let name = raw.split(separator: ":", maxSplits: 1).first.map(String.init) ?? ""
            guard !name.isEmpty, !existing.contains(name), !alreadyMine.contains(name),
                  !found.contains(name) else { continue }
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