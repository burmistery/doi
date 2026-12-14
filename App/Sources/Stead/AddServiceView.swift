// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI
import SteadCore

/// Форма сервиса: и создание, и правка — экран один.
///
/// Базовый экран минимальный: имя, образ, порт и папка. Переменные среды,
/// память и параметры `docker run` — в «Расширенных»: 24 пункта в плоском списке
/// превращались в кашу, поэтому параметр сначала выбирают из списка с поиском
/// (`ParameterPickerView`), а в форме видно только выбранное.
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
    @State private var displayName: String
    @State private var interactive: Bool
    @State private var hardStop: Bool
    @State private var shell: String
    @State private var ports: [String]
    @State private var volumes: [String]
    @State private var environment: [String]
    @State private var memoryMB: Int
    /// Расширенные параметры формы: один объект на все поля. Хранится целиком,
    /// поэтому сворачивание блока ничего не теряет.
    @State private var options: ContainerOptions
    /// Выбранные параметры — в том порядке, в каком их добавили. Отдельный
    /// список, а не `options.assignedKeys`: поле с пустым значением не должно
    /// исчезать из формы, пока в него набирают.
    @State private var selectedKeys: [ContainerOptions.Key]
    /// Открыт список «Добавить параметр».
    @State private var showingParameters = false
    /// Параметры, у которых раскрыт «?».
    @State private var shownHelp: Set<String> = []
    @FocusState private var focusedPort: Int?
    /// Ошибка одного места формы. Показывается под этим полем, а не общим
    /// текстом внизу: иначе непонятно, что именно править.
    @State private var problem: FieldProblem?
    /// Часть имени пришлось отбросить: длиннее предела поле не принимает.
    @State private var nameWasCut = false
    /// Сохранение идёт: кнопка ждёт, второе нажатие не создаёт второй сервис.
    @State private var saving = false
    /// Открыт браузер образов: выбранный тег подставляется в поле образа.
    @State private var showingBrowser = false

    init(editing: CatalogService? = nil, initialImage: String? = nil) {
        self.editing = editing
        self.initialImage = initialImage
        let service = editing
        _image = State(initialValue: service?.image ?? initialImage ?? "")
        _registry = State(initialValue: service?.registry ?? "")
        _displayName = State(initialValue: service?.displayName ?? "")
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
        let storedOptions = service?.options ?? ContainerOptions()
        _options = State(initialValue: storedOptions)
        // Заданные параметры видны сразу: иначе «сохранённое не видно» и человек
        // не понимает, откуда у контейнера DNS.
        _selectedKeys = State(initialValue: storedOptions.assignedKeys)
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
            return L("service.form.state.running")
        case .stopped:
            return L("service.form.state.stopped")
        case .unknown:
            return L("service.form.state.unknown")
        }
    }

    /// Предупреждение о совпадении имени: не ошибка и не запрет.
    ///
    /// Раньше совпадение блокировало сохранение — из-за этого нельзя было
    /// держать два контейнера «nginx». Теперь имена в docker уникальны всегда
    /// (`<имя>-<4 знака id>`), а совпадение на экране только называют словами.
    private var nameWarning: String? {
        model.displayNameWarning(displayName, ignoringID: editing?.id)
    }

    /// Место ошибки в форме: сообщение становится рядом с предметом ошибки.
    private enum FormField: Hashable {
        case image
        case name
        case ports
        case volumes
        case environment
        case options
        /// Ошибка не про поле: сохранить не удалось (диск, состояние).
        case general
    }

    private struct FieldProblem: Equatable {
        var field: FormField
        var message: String
    }

    /// Текст ошибки для конкретного места формы, если ошибка именно там.
    private func problemMessage(for field: FormField) -> String? {
        guard let problem, problem.field == field else { return nil }
        return problem.message
    }

    /// Предел имени на экране: он же у счётчика у поля.
    private var nameLimit: Int { DisplayNameRule.maxLength }

    /// Что не так с именем прямо сейчас. Пустое имя ошибкой не считается: тогда
    /// на экране показывается docker-имя контейнера.
    private var nameProblem: String? {
        let text = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        return DisplayNameRule.problem(text).map(coreText)
    }

    /// Что покажется вместо пустого имени: `memos-e6de` — то самое имя, которое
    /// человек увидит в списке и карточке.
    private var emptyNameHint: String {
        DisplayNameRule.emptyHint(
            displayName: displayName,
            image: image,
            dockerName: editing?.resolvedName
        )
    }

    /// Образ не введён: без него сохранять нечего — и «Сохранить» недоступна.
    private var imageIsEmpty: Bool {
        image.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    /// С какого реестра начинать браузер: из уже набранного образа, иначе Hub.
    private var browserRegistry: String? {
        guard let name = RegistryReference.parse(image) else { return nil }
        return RegistryCredentials.isDockerHub(name.registry) ? ImageName.dockerRegistry : name.registry
    }

    var body: some View {
        NavigationStack {
            Form {
                // Ошибка не про поле (диск, состояние контейнера) — сверху, а не
                // под полями: её не к чему привязать.
                if let general = problemMessage(for: .general) {
                    Section {
                        Text(general)
                            .font(.footnote)
                            .foregroundStyle(SteadTheme.failed)
                    }
                }

                Section {
                    HStack(spacing: 8) {
                        TextField(L("service.form.image.placeholder"), text: $image)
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
                            .accessibilityLabel(L("service.form.image.pick.a11y"))
                        }
                        // Браузер рядом с полем: имя всё так же можно набрать
                        // руками, кнопка лишь помогает выбрать тег из реестра
                        // (`t_c24baa31`).
                        Button {
                            showingBrowser = true
                        } label: {
                            Image(systemName: "square.grid.2x2")
                                .foregroundStyle(.tint)
                        }
                        .accessibilityLabel(L("registry.browser.open"))
                        .accessibilityIdentifier("service-form-browse")
                    }
                    // Причина, по которой «Сохранить» недоступна, — под полем, а
                    // не общим текстом в низу формы.
                    if imageIsEmpty {
                        Text(L("service.form.image.hint"))
                            .font(.caption)
                            .foregroundStyle(SteadTheme.failed)
                    } else if let imageProblem = problemMessage(for: .image) {
                        Text(imageProblem)
                            .font(.caption)
                            .foregroundStyle(SteadTheme.failed)
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            TextField(L("service.form.name.placeholder"), text: $displayName)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            // Счётчик у поля: видно, сколько знаков уже занято.
                            Text("\(displayName.count)/\(nameLimit)")
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(
                                    displayName.count >= nameLimit ? SteadTheme.attention : Color.secondary
                                )
                                .accessibilityLabel(
                                    L("service.form.name.counter", displayName.count, nameLimit)
                                )
                        }
                        if let nameProblem {
                            Text(nameProblem)
                                .font(.caption)
                                .foregroundStyle(SteadTheme.failed)
                        } else if let fieldProblem = problemMessage(for: .name) {
                            Text(fieldProblem)
                                .font(.caption)
                                .foregroundStyle(SteadTheme.failed)
                        } else if let nameWarning {
                            // Совпадение — предупреждение: сохранять оно не мешает.
                            Text(L("service.form.name.duplicate", nameWarning))
                                .font(.caption)
                                .foregroundStyle(SteadTheme.attention)
                        }
                        if nameWasCut {
                            Text(L("service.form.name.limit", nameLimit))
                                .font(.caption)
                                .foregroundStyle(SteadTheme.attention)
                        }
                        if displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            Text(emptyNameHint)
                                .font(.caption)
                                .foregroundStyle(SteadTheme.secondaryText)
                        }
                    }
                } header: {
                    Text(L("service.form.image.name.section"))
                } footer: {
                    Text(L("service.form.name.hint"))
                }

                if editing != nil {
                    // Причина запрета стоит сразу после кнопки «Сохранить» на
                    // глаза: серая кнопка без объяснения выглядит поломкой.
                    Section {
                        LabeledContent(L("common.state"), value: state.title)
                        Text(stateNote)
                            .font(.footnote)
                            .foregroundStyle(isLocked ? SteadTheme.failed : SteadTheme.secondaryText)
                    }
                }

                Section {
                    rows(title: L("service.form.ports.section"), placeholder: L("service.form.ports.placeholder"), values: $ports, portsField: true)
                } header: {
                    Text(L("service.form.ports.section"))
                } footer: {
                    if let portsProblem = problemMessage(for: .ports) {
                        Text(portsProblem)
                            .foregroundStyle(SteadTheme.failed)
                    } else {
                        Text(L("service.form.ports.hint"))
                    }
                }

                Section {
                    volumeRows(values: $volumes)
                } header: {
                    Text(L("service.form.volumes.section"))
                } footer: {
                    if let volumesProblem = problemMessage(for: .volumes) {
                        Text(volumesProblem)
                            .foregroundStyle(SteadTheme.failed)
                    } else if !missingVolumes.isEmpty {
                        Text(L("service.form.volumes.missing", missingVolumes.joined(separator: ", ")))
                    }
                }

                Section {
                    rows(title: L("service.form.env.section"), placeholder: "KEY=VALUE", values: $environment)

                    Stepper(L("service.form.memory", memoryMB), value: $memoryMB, in: 16...3072, step: 64)

                    Toggle(L("service.form.interactive"), isOn: $interactive)
                    if interactive {
                        TextField(L("service.form.shell"), text: $shell)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.callout.monospaced())
                    }

                    // Только выбранные параметры: добавлять их — через список с
                    // поиском, а не листать двадцать четыре поля.
                    ForEach(selectedKeys, id: \.rawValue) { key in
                        parameterRow(for: key)
                    }

                    Button {
                        showingParameters = true
                    } label: {
                        Label(L("service.form.parameter.add"), systemImage: "plus.circle")
                            .font(.callout)
                    }
                } header: {
                    Text(L("service.form.advanced.section"))
                } footer: {
                    // Ошибки параметров и переменных — здесь же: это их поля.
                    if let environmentProblem = problemMessage(for: .environment) {
                        Text(environmentProblem)
                            .foregroundStyle(SteadTheme.failed)
                    } else if let optionsProblem = problemMessage(for: .options) {
                        Text(optionsProblem)
                            .foregroundStyle(SteadTheme.failed)
                    } else {
                        Text(L("service.form.advanced.hint"))
                    }
                }
            }
            .navigationTitle(editing == nil ? L("service.form.title.new") : L("service.form.title.edit"))
            .onChange(of: focusedPort) { previous, _ in
                if let previous { normalizePort(at: previous) }
            }
            .onChange(of: displayName) { _, value in
                // Лишнее не принимается: поле обрезает ввод и говорит об этом
                // подсказкой, а не отказом после нажатия «Сохранить».
                let limited = DisplayNameRule.limited(value)
                if limited.truncated {
                    nameWasCut = true
                    displayName = limited.value
                } else if value.count < DisplayNameRule.maxLength {
                    nameWasCut = false
                }
                if problem?.field == .name { problem = nil }
            }
            .onChange(of: image) { _, _ in
                if problem?.field == .image { problem = nil }
            }
            .sheet(isPresented: $showingParameters) {
                ParameterPickerView(assigned: Set(selectedKeys)) { parameter in
                    add(parameter)
                }
            }
            .sheet(isPresented: $showingBrowser) {
                RegistryBrowserView(initialRegistry: browserRegistry) { reference in
                    image = reference
                    // Адрес реестра внутри ссылки: префикс формы он бы удвоил.
                    registry = ""
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("common.cancel")) { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    // Неактивна только при блокирующем: нет образа, контейнер
                    // запущен (нечего править) или имя не проходит проверку.
                    // Предупреждения — совпадение имени — сохранять не мешают.
                    Button(saving ? L("service.form.saving") : L("service.form.save")) {
                        Task { await save() }
                    }
                    .disabled(imageIsEmpty || isLocked || saving || nameProblem != nil)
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
                .foregroundStyle(SteadTheme.secondaryText)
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
                                .foregroundStyle(SteadTheme.secondaryText)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L("common.remove.value"))
                    }
                }
                if portsField, let hint = portHint(for: values.wrappedValue, index: index) {
                    Text(hint)
                        .font(.caption2)
                        .foregroundStyle(SteadTheme.secondaryText)
                }
            }
            Button {
                values.wrappedValue.append("")
            } label: {
                Label(L("common.add"), systemImage: "plus.circle")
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
            // Папки, которые контейнер получил сам: Docker создал их по
            // `VOLUME` образа. Показываем их здесь, чтобы человек видел, что
            // монтируется, мог переименовать запись и не искал их в «Данных»
            // (`t_68dbd0bf`).
            if let service = editing {
                ForEach(model.adoptedVolumes(for: service.id), id: \.destination) { volume in
                    AdoptedVolumeRow(serviceID: service.id, volume: volume, owner: service.resolvedName)
                }
            }
            ForEach(values.wrappedValue.indices, id: \.self) { index in
                HStack(spacing: 8) {
                    TextField(L("service.form.volume.placeholder"), text: values[index])
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.callout.monospaced())
                    if !model.selectableVolumes.isEmpty {
                        Menu {
                            ForEach(model.selectableVolumes) { volume in
                                Button(volume.name) {
                                    let path = values.wrappedValue[index]
                                        .split(separator: ":", maxSplits: 1)
                                        .dropFirst().first.map(String.init) ?? "/"
                                    values.wrappedValue[index] = "\(volume.name):\(path)"
                                }
                                Button(role: .destructive) {
                                    Task { await model.resetVolume(name: volume.name) }
                                } label: {
                                    Label(L("service.form.volume.reset.a11y", volume.name), systemImage: "arrow.counterclockwise")
                                }
                            }
                        } label: {
                            Image(systemName: "list.bullet")
                                .foregroundStyle(.tint)
                        }
                        .accessibilityLabel(L("service.form.volume.pick.a11y"))
                    }
                    if values.wrappedValue.count > 1 {
                        Button {
                            values.wrappedValue.remove(at: index)
                        } label: {
                            Image(systemName: "minus.circle")
                                .foregroundStyle(SteadTheme.secondaryText)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L("common.remove.value"))
                    }
                }
            }
            Button {
                values.wrappedValue.append("")
            } label: {
                Label(L("common.add"), systemImage: "plus.circle")
                    .font(.callout)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.tint)
        }
        .padding(.vertical, 2)
    }

    // MARK: - Порты

    /// Что человек написал в строке порта: порт внутри контейнера, желаемый
    /// номер на телефоне и протокол.
    private struct PortEntry {
        var container: Int
        var host: Int
        var proto: String
        /// Строка была парой «снаружи:внутри», а не голым номером.
        var explicit: Bool
    }

    /// `nil` — строку не разобрать (пустая или мусор).
    private func portEntry(_ raw: String) -> PortEntry? {
        let value = raw.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty, let mapping = try? PortMapping.parse(value) else { return nil }
        return PortEntry(
            container: mapping.containerPort,
            host: mapping.hostPort,
            proto: mapping.proto == .tcp ? "" : "/udp",
            explicit: value.contains(":")
        )
    }

    /// Подсказка под полем: реальная пара «внутри → на телефоне» и причина, если
    /// номер пришлось поднять.
    ///
    /// Считается по кэшу занятых портов, без запроса к движку, поэтому
    /// появляется мгновенно — на любое нажатие. Поле не переписываем, пока в нём
    /// курсор: иначе ввод «80» превращался бы в «1024:80» посреди набора.
    private func portHint(for values: [String], index: Int) -> String? {
        guard values.indices.contains(index), let entry = portEntry(values[index]) else { return nil }
        let hostPort = model.hostPort(
            preferring: entry.explicit ? entry.host : entry.container,
            avoiding: otherHostPorts(in: values, except: index),
            serviceID: editing?.id
        )
        let pair = "\(entry.container) → \(hostPort)"
        if hostPort == entry.host { return pair }
        // Ниже 1024 телефон порт не отдаёт: там порты системы.
        if entry.host < PortPicker.deviceFloor {
            return L("service.form.port.system", pair, entry.container, hostPort)
        }
        // Кто держит номер — словами: «занят контейнером «web»», «занят службой
        // «Docker API приложения»» (`t_b2002cb4`).
        if let holder = model.portHolder(
            entry.host,
            serviceID: editing?.id,
            avoiding: otherHostPorts(in: values, except: index)
        ) {
            return L("service.form.port.taken.by", pair, entry.host, coreText(holder.culprit), hostPort)
        }
        return L("service.form.port.taken", pair, entry.host, hostPort)
    }

    /// Порты из других строк формы: они тоже заняты.
    private func otherHostPorts(in values: [String], except index: Int) -> Set<Int> {
        Set(values.enumerated().compactMap { offset, raw -> Int? in
            guard offset != index else { return nil }
            return try? PortMapping.parse(raw).hostPort
        })
    }

    /// «80» на выходе из поля превращается в «1024:80», а явный «80:80» — тоже:
    /// так человек видит адрес, который действительно будет у сервиса. Явный
    /// номер не ниже 1024 не подменяем — это его выбор. Синхронно, из кэша.
    private func normalizePort(at index: Int) {
        guard ports.indices.contains(index), let entry = portEntry(ports[index]) else { return }
        if entry.explicit, entry.host >= PortPicker.deviceFloor { return }
        let hostPort = model.hostPort(
            preferring: entry.container,
            avoiding: otherHostPorts(in: ports, except: index),
            serviceID: editing?.id
        )
        ports[index] = "\(hostPort):\(entry.container)\(entry.proto)"
    }

    // MARK: - Расширенные параметры

    private func add(_ parameter: ContainerParameter) {
        guard let key = parameter.key, !selectedKeys.contains(key) else { return }
        selectedKeys.append(key)
    }

    private func remove(_ key: ContainerOptions.Key) {
        selectedKeys.removeAll { $0 == key }
        // Значение убираем вместе с пунктом: иначе оно ушло бы в тело запроса
        // невидимым.
        options.clear(key)
    }

    /// Как выглядит поле параметра: переключатель, список, обычный текст.
    private enum OptionKind {
        case flag
        case list
        case health
        case text
        /// Выбор из готовых значений: сеть, режим.
        case choice
    }

    private func kind(of key: ContainerOptions.Key) -> OptionKind {
        switch key {
        case .privileged, .readOnlyRootfs, .initProcess: return .flag
        case .health: return .health
        case .network: return .choice
        case .capAdd, .capDrop, .securityOpt, .dns, .dnsSearch, .dnsOptions,
             .extraHosts, .tmpfs, .ulimits, .sysctls: return .list
        default: return .text
        }
    }

    /// Название пункта, «?» и «убрать»: один заголовок на все виды полей.
    private func parameterHeader(_ key: ContainerOptions.Key) -> some View {
        let parameter = ContainerParameterCatalog.parameter(id: key.rawValue)
        return HStack(spacing: 6) {
            Text(parameter.map { coreText($0.title) } ?? key.rawValue)
                .font(.callout)
                // Опасный параметр помечен цветом, но не запрещён: решение
                // остаётся за человеком.
                .foregroundStyle(parameter?.risky == true ? SteadTheme.attention : Color.primary)
            if let parameter {
                Button {
                    toggleHelp(parameter.id)
                } label: {
                    Image(systemName: "questionmark.circle")
                        .foregroundStyle(SteadTheme.secondaryText)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L("service.form.parameter.help.a11y", coreText(parameter.title)))
            }
            Spacer(minLength: 0)
            Button {
                remove(key)
            } label: {
                Image(systemName: "minus.circle")
                    .foregroundStyle(SteadTheme.secondaryText)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L("service.form.parameter.remove"))
        }
    }

    /// Текст «?»: первая строка — «Обычно не нужно», дальше объяснение.
    @ViewBuilder
    private func helpText(_ key: ContainerOptions.Key) -> some View {
        if let parameter = ContainerParameterCatalog.parameter(id: key.rawValue),
           shownHelp.contains(parameter.id) {
            VStack(alignment: .leading, spacing: 2) {
                Text(coreText(parameter.helpWithHint))
                if !parameter.example.isEmpty {
                    Text(L("service.form.parameter.example", parameter.example))
                        .font(.caption2.monospaced())
                }
                if parameter.risky {
                    Text(L("service.form.parameter.relaxing"))
                        .foregroundStyle(SteadTheme.attention)
                }
            }
            .font(.caption2)
            .foregroundStyle(SteadTheme.secondaryText)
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
            parameterHeader(key)
            switch kind(of: key) {
            case .flag:
                Toggle(L("service.form.parameter.enabled"), isOn: flagBinding(key))
                    .font(.callout)
            case .list:
                listRow(key)
            case .health:
                healthRow(key)
            case .text:
                textRow(key)
            case .choice:
                choiceRow(key)
            }
            helpText(key)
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

    /// Выбор из готовых значений: строка, которую надо помнить наизусть, —
    /// плохая форма. Значение уходит в `HostConfig.NetworkMode` как есть,
    /// пусто — обычная сеть docker.
    private func choiceRow(_ key: ContainerOptions.Key) -> some View {
        let binding = textBinding(key)
        return VStack(alignment: .leading, spacing: 4) {
            Picker(coreText(ContainerParameterCatalog.title(for: key)), selection: binding) {
                ForEach(Self.choices(for: key), id: \.value) { choice in
                    Text(choice.title).tag(choice.value)
                }
            }
            .pickerStyle(.segmented)
            if let warning = Self.warning(for: key, value: binding.wrappedValue) {
                Text(warning)
                    .font(.caption2)
                    .foregroundStyle(SteadTheme.attention)
            }
        }
    }

    /// Готовые значения параметра. Пока такие есть только у сети: `host` и
    /// `bridge` — это то, что docker понимает как `--network`.
    private static func choices(for key: ContainerOptions.Key) -> [(value: String, title: String)] {
        guard key == .network else { return [] }
        return [
            ("", L("service.form.network.normal")),
            ("bridge", "Bridge"),
            ("host", L("service.form.network.docker"))
        ]
    }

    /// Предупреждение рядом с выбором: в сети среды порт на телефон не
    /// пробрасывается, и обещать открытие в браузере нельзя.
    private static func warning(for key: ContainerOptions.Key, value: String) -> String? {
        guard key == .network, value == "host" else { return nil }
        return L("service.form.network.hint")
    }

    private func listRow(_ key: ContainerOptions.Key) -> some View {
        let parameter = ContainerParameterCatalog.parameter(id: key.rawValue)
        let values = listBinding(key)
        return VStack(alignment: .leading, spacing: 6) {
            // Пустой список всё равно показывает одно поле: иначе непонятно,
            // куда вводить значение.
            ForEach(0..<max(values.wrappedValue.count, 1), id: \.self) { index in
                HStack(spacing: 8) {
                    TextField(parameter?.example ?? "", text: elementBinding(values, index: index))
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.callout.monospaced())
                    if values.wrappedValue.count > 1 {
                        Button {
                            values.wrappedValue.remove(at: index)
                        } label: {
                            Image(systemName: "minus.circle")
                                .foregroundStyle(SteadTheme.secondaryText)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(L("common.remove.value"))
                    }
                }
            }
            Button {
                values.wrappedValue.append("")
            } label: {
                Label(L("common.add"), systemImage: "plus.circle")
                    .font(.callout)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.tint)
        }
    }

    private func healthRow(_ key: ContainerOptions.Key) -> some View {
        let example = ContainerParameterCatalog.parameter(id: key.rawValue)?.example ?? ""
        return VStack(alignment: .leading, spacing: 6) {
            TextField(L("service.form.health.command", example), text: healthBinding(\.command))
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .font(.callout.monospaced())
            HStack(spacing: 8) {
                TextField(L("service.form.health.interval"), text: healthBinding(\.interval))
                TextField(L("service.form.health.timeout"), text: healthBinding(\.timeout))
            }
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .font(.callout.monospaced())
            TextField(L("service.form.health.retries"), text: retriesBinding)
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
                case .network: return options.network ?? ""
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
                case .network: options.network = value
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
        problem = nil
        // Голый номер порта превращаем в пару «снаружи:внутри» до проверки.
        for index in ports.indices { normalizePort(at: index) }

        // Тома, которых в госте нет, создаём до сохранения: иначе контейнер
        // упадёт на `docker create` с «no such volume» уже после потери формы.
        for name in missingVolumes {
            await model.createVolume(name: name)
            if !model.volumes.contains(where: { $0.name == name }) {
                problem = FieldProblem(
                    field: .volumes,
                    message: L("service.form.volume.create.failed", name)
                )
                return
            }
        }

        let name = displayName.trimmingCharacters(in: .whitespaces)
        // Пустой объект не храним: «параметров нет» и «пустой набор» — одно и то же.
        let trimmedOptions = options.isEmpty ? nil : options
        let draft = ServiceDraft(
            image: image,
            registry: registry,
            ports: cleaned(ports),
            volumes: cleaned(volumes),
            environment: cleaned(environment),
            memoryMB: memoryMB,
            // Здесь — имя для человека; пустое допустимо: тогда в списках видно
            // docker-имя. Само docker-имя выдаёт ядро один раз (`<имя>-<4 знака id>`).
            displayName: name,
            interactive: interactive,
            hardStop: hardStop,
            shell: shell,
            options: trimmedOptions
        )
        do {
            let saved: CatalogService
            if let editing {
                saved = try model.updateCustomService(id: editing.id, draft: draft)
            } else {
                // Контейнер создаётся остановленным: запуск — отдельным действием,
                // «запускать сразу» из формы убрано.
                saved = try model.addCustomService(draft)
            }
            // Подтверждение без модалок: тост приложения, он виден и после
            // закрытия формы — «применено», а не «нажал и надеюсь».
            model.flash(L("service.form.saved", saved.resolvedDisplayName))
            dismiss()
        } catch {
            problem = fieldProblem(for: error)
        }
    }

    /// К какому полю относится ошибка сохранения и что сказать человеку.
    ///
    /// Текст ядра уже человеческий (что не так и что сделать); здесь только
    /// выбирается место — под тем полем, которое надо править.
    private func fieldProblem(for error: Error) -> FieldProblem {
        guard let draftError = error as? ServiceDraftError else {
            return FieldProblem(
                field: .general,
                message: L("service.form.save.failed", error)
            )
        }
        switch draftError {
        case .emptyImage, .unsupportedArchitecture:
            return FieldProblem(field: .image, message: coreText(draftError))
        case .badPort:
            return FieldProblem(field: .ports, message: coreText(draftError))
        case .badVolume:
            return FieldProblem(field: .volumes, message: coreText(draftError))
        case .badEnvironment:
            return FieldProblem(field: .environment, message: coreText(draftError))
        case .badOption:
            // Отказ параметра ядро отдаёт сообщением: рендерим на языке приложения.
            return FieldProblem(field: .options, message: coreText(draftError))
        case .displayNameTooLong, .displayNameNotPrintable:
            return FieldProblem(field: .name, message: coreText(draftError))
        case .couldNotSave:
            return FieldProblem(
                field: .general,
                message: L("service.form.save.failed", coreText(draftError))
            )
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

/// Папка, которую контейнер получил сам: имя читаемое, путь настоящий.
///
/// Docker переименовать том не умеет, поэтому здесь меняется только подпись, а
/// монтируется всегда настоящий том (его помнит приложение).
struct AdoptedVolumeRow: View {
    let serviceID: String
    let volume: AdoptedVolume
    let owner: String

    @Environment(AppModel.self) private var model
    @State private var name: String
    @FocusState private var editing: Bool

    init(serviceID: String, volume: AdoptedVolume, owner: String) {
        self.serviceID = serviceID
        self.volume = volume
        self.owner = owner
        _name = State(initialValue: volume.displayName)
    }

    var body: some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                TextField(L("service.form.rename.placeholder"), text: $name)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .font(.callout.monospaced())
                    .focused($editing)
                    .onSubmit { rename() }
                Text(L("service.form.volume.created", volume.destination, owner, model.volumeSizeText(volume.dockerName)))
                    .font(.caption)
                    .foregroundStyle(SteadTheme.secondaryText)
            }
            if editing {
                Button(L("service.form.save")) { rename() }
                    .font(.caption)
                    .buttonStyle(.borderless)
            }
        }
        .onChange(of: volume.displayName) { _, value in
            if !editing { name = value }
        }
    }

    private func rename() {
        editing = false
        model.renameAdoptedVolume(serviceID: serviceID, destination: volume.destination, to: name)
    }
}
