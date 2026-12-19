import SwiftUI
import SteadCore
import DockerAPIKit

// Форма «Новое приложение» и «Изменение приложения» (макет 5.10 и 5.18).
// Человеческое имя хранится в метке контейнера, имя в Docker подбирается
// автоматически из имени образа (латиница).

struct ContainerFormScreen: View {
    enum Mode {
        case create(image: String, name: String)
        case edit(localID: String)
    }

    @EnvironmentObject private var controller: EngineController
    @Environment(\.dismiss) private var dismiss
    let mode: Mode
    @Binding var path: [AppRoute]

    @State private var image = ""
    @State private var humanName = ""
    @State private var hostPort = ""
    @State private var containerPort = ""
    @State private var environment = ""
    @State private var command = ""
    @State private var openAfterRun = true
    @State private var lanAccess = true
    @State private var advItems: [AdvItem] = []
    @State private var showAdvanced = false
    @State private var showRunPaste = false
    @State private var runPasteText = ""
    @State private var runPasteError: String?
    @State private var loaded = false
    @State private var localError: String?
    @State private var confirmDelete = false

    private var isEdit: Bool {
        if case .edit = mode { return true }
        return false
    }

    private var editRow: ContainerRow? {
        guard case .edit(let localID) = mode else { return nil }
        return controller.containerRows.first { $0.localID == localID }
    }

    private var editDraft: LocalContainer? {
        guard case .edit(let localID) = mode else { return nil }
        return controller.localContainers.first { $0.id == localID }
    }

    private var imageAvailable: Bool {
        controller.imageRows.contains { ImageNameMatch.same($0.reference, image) }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                if isEdit, let draft = editDraft {
                    editHeader(draft)
                }
                formFields
                if showAdvanced {
                    advancedFields
                }
                if let text = localError ?? controller.operationError, !text.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(loc(text))
                            .font(SteadFont.caption)
                            .foregroundStyle(SteadColors.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if let prompt = controller.registrySignIn {
                            Button(loc(prompt.title)) {
                                path.append(.registries)
                            }
                            .buttonStyle(SoftSmallButtonStyle())
                        }
                    }
                    .padding(.top, 12)
                }
                if controller.operationBusy {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(controller.operationStage.isEmpty ? "Подождите…" : controller.operationStage)
                                .font(SteadFont.caption)
                                .foregroundStyle(SteadColors.label2)
                            Spacer()
                        }
                        if let progress = controller.pullProgress {
                            if progress.totalBytes > 0 {
                                let fraction = min(1, max(0, progress.fraction))
                                ProgressView(value: fraction)
                                    .progressViewStyle(.linear)
                                    .tint(SteadColors.blue)
                                HStack(spacing: 6) {
                                    Text("\(SteadFormat.bytes(progress.downloadedBytes)) из \(SteadFormat.bytes(progress.totalBytes))")
                                    Spacer(minLength: 0)
                                    Text("\(Int((fraction * 100).rounded()))%")
                                }
                                .font(SteadFont.small)
                                .foregroundStyle(SteadColors.label2)
                            }
                            if !progress.statusText.isEmpty {
                                Text(progress.statusText)
                                    .font(SteadFont.small)
                                    .foregroundStyle(SteadColors.label2)
                                    .lineLimit(2)
                            }
                        }
                    }
                    .padding(.top, 12)
                }
                submitButton
                if isEdit {
                    Button(role: .destructive) {
                        confirmDelete = true
                    } label: {
                        Text("Удалить приложение")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(SteadColors.red)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                    }
                    .disabled(!controller.canLocalOperate)
                    .padding(.top, 12)
                }
            }
            .padding(.horizontal, SteadMetrics.screenPadding)
            .padding(.bottom, 128)
        }
        .scrollIndicators(.hidden)
        .navigationTitle(isEdit ? loc("Изменить приложение") : loc("Новое приложение"))
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: loadInitial)
        .sheet(isPresented: $showRunPaste) {
            pasteRunSheet
        }
        .confirmationDialog("Удалить приложение?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Удалить", role: .destructive) {
                if let row = editRow {
                    controller.deleteContainerRow(row)
                }
                path.removeAll()
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Приложение будет остановлено и удалено. Образ и данные в томах останутся.")
        }
    }

    private func editHeader(_ draft: LocalContainer) -> some View {
        HStack(spacing: 12) {
            GlyphTile(glyph: AppCatalog.glyph(for: draft.imageReference), tint: AppCatalog.tint(for: draft.imageReference), image: draft.imageReference)
            VStack(alignment: .leading, spacing: 3) {
                Text(AppCatalog.displayName(name: draft.name, image: draft.imageReference, labels: draft.labels))
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(SteadColors.label)
                Text(isRunning(draft) ? loc("Работает · изменения применятся после перезапуска") : loc("Остановлено"))
                    .font(SteadFont.caption)
                    .foregroundStyle(SteadColors.label2)
            }
            Spacer(minLength: 0)
        }
        .padding(14)
        .steadCard()
        .padding(.top, 10)
    }

    private func isRunning(_ draft: LocalContainer) -> Bool {
        draft.state == .running
    }

    private var formFields: some View {
        VStack(alignment: .leading, spacing: 0) {
            PlainSectionLabel(text: "Приложение")
            VStack(spacing: 0) {
                fieldRow(key: "Образ", help: "image") {
                    TextField("nextcloud:29", text: $image)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .steadField()
                        .disabled(isEdit)
                }
                ListDivider()
                fieldRow(key: "Имя", help: "name") {
                    TextField("Название приложения", text: $humanName)
                        .steadField()
                }
                ListDivider()
                fieldRow(key: "Порт", help: "port") {
                    HStack(spacing: 8) {
                        TextField("8080", text: $hostPort)
                            .keyboardType(.numberPad)
                            .steadField()
                        Image(systemName: "arrow.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(SteadColors.label3)
                        TextField("80", text: $containerPort)
                            .keyboardType(.numberPad)
                            .steadField()
                    }
                }
                ListDivider()
                Toggle(isOn: $openAfterRun) {
                    Text("Открыть после запуска")
                        .font(SteadFont.body)
                        .foregroundStyle(SteadColors.label)
                }
                .tint(SteadColors.green)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(minHeight: 46)
                ListDivider()
                HStack(spacing: 8) {
                    HStack(spacing: 6) {
                        Text("Доступ с других устройств")
                            .font(SteadFont.body)
                            .foregroundStyle(SteadColors.label)
                        HelpBadge(help: "lan")
                    }
                    Spacer(minLength: 6)
                    Menu {
                        Button {
                            lanAccess = true
                        } label: {
                            if lanAccess {
                                Label("В локальной сети", systemImage: Glyph.check.systemName)
                            } else {
                                Text("В локальной сети")
                            }
                        }
                        Button {
                            lanAccess = false
                        } label: {
                            if !lanAccess {
                                Label("Только с этого iPhone", systemImage: Glyph.check.systemName)
                            } else {
                                Text("Только с этого iPhone")
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Text(lanAccess ? loc("В локальной сети") : loc("Только с этого iPhone"))
                                .font(.system(size: 13.5, weight: .medium))
                                .foregroundStyle(SteadColors.blue)
                            Image(systemName: Glyph.chev.systemName)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(SteadColors.label3)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(minHeight: 46)
            }
            .steadCard()

            PlainSectionLabel(text: "Переменные и команда")
            VStack(spacing: 0) {
                fieldRow(key: "Переменные", help: "env") {
                    TextField("KEY=value, по одной в строке", text: $environment, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .lineLimit(2...5)
                        .steadField()
                }
                ListDivider()
                fieldRow(key: "Команда", help: "command") {
                    TextField("по умолчанию из образа", text: $command)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .steadField()
                }
            }
            .steadCard()

            Button {
                withAnimation(.easeInOut(duration: 0.18)) { showAdvanced.toggle() }
            } label: {
                HStack {
                    Text("Расширенные настройки")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(SteadColors.label)
                    Spacer()
                    Image(systemName: "chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(SteadColors.label2)
                        .rotationEffect(.degrees(showAdvanced ? 180 : 0))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 13)
                .steadCard()
            }
            .buttonStyle(.plain)
            .padding(.top, 14)
        }
    }

    private var availableOptions: [RunOption] {
        RunOption.allCases.filter { option in
            option.isRepeatable || !advItems.contains(where: { $0.option == option })
        }
    }

    private var advancedFields: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !advItems.isEmpty {
                VStack(spacing: 0) {
                    ForEach(Array($advItems.enumerated()), id: \.element.id) { index, item in
                        if index > 0 { ListDivider() }
                        SwipeDeleteRow {
                            advItems.removeAll { $0.id == item.wrappedValue.id }
                        } content: {
                            advRow(item)
                        }
                    }
                }
                .steadCard()
                .padding(.top, 10)
            }

            VStack(spacing: 0) {
                HStack(spacing: 8) {
                    Text("Параметр Docker")
                        .font(.system(size: 14.5, weight: .medium))
                        .foregroundStyle(SteadColors.label)
                    Spacer(minLength: 8)
                    Menu {
                        if availableOptions.isEmpty {
                            Text("Все параметры добавлены")
                        } else {
                            ForEach(availableOptions) { option in
                                Button(loc(option.title)) {
                                    addOption(option)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 6) {
                            Text(availableOptions.isEmpty ? loc("Все добавлены") : loc("Добавить параметр"))
                                .font(.system(size: 14, weight: .medium))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .foregroundStyle(availableOptions.isEmpty ? SteadColors.label3 : SteadColors.blue)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(SteadColors.bg3, in: Capsule())
                    }
                    .disabled(availableOptions.isEmpty)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
            .steadCard()
            .padding(.top, 10)

            Button {
                runPasteText = ""
                runPasteError = nil
                showRunPaste = true
            } label: {
                Text("Вставить из docker run")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(SecondaryButtonStyle())
            .padding(.top, 10)
        }
    }

    @ViewBuilder
    private func advRow(_ item: Binding<AdvItem>) -> some View {
        let option = item.wrappedValue.option
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(loc(option.title))
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(SteadColors.label2)
                HelpBadge(help: option.help)
                Spacer()
            }
            switch option {
            case .restart:
                Picker("Перезапуск", selection: item.value) {
                    ForEach(ContainerRestartMode.allCases, id: \.rawValue) { mode in
                        Text(loc(mode.title)).tag(mode.rawValue)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .tint(SteadColors.blue)
            case .privileged:
                Toggle("Привилегированный", isOn: item.flag)
                    .labelsHidden()
                    .tint(SteadColors.green)
            case .logDriver:
                Picker("Драйвер журнала", selection: item.value) {
                    Text("json-file").tag("json-file")
                    Text("local").tag("local")
                    Text("none").tag("none")
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .tint(SteadColors.blue)
            case .logRotation:
                HStack(spacing: 8) {
                    TextField("размер, например 10m", text: item.value)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .steadField()
                    TextField("файлов", text: item.secondary)
                        .keyboardType(.numberPad)
                        .steadField()
                        .frame(width: 96)
                }
            case .memory:
                TextField("без ограничения", text: item.value)
                    .keyboardType(.numberPad)
                    .steadField()
            case .cpus:
                TextField("без ограничения, например 0.5", text: item.value)
                    .keyboardType(.decimalPad)
                    .steadField()
            case .user:
                TextField("из образа, например 1000:1000", text: item.value)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .steadField()
            case .shm:
                TextField("64", text: item.value)
                    .keyboardType(.numberPad)
                    .steadField()
            case .labels:
                TextField("KEY=value", text: item.value)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .steadField()
            case .volumes:
                TextField("том:/путь в контейнере[:ro]", text: item.value)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .steadField()
            case .ports:
                TextField("8081:80 или 5353:53/udp", text: item.value)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .steadField()
            case .readonlyRootfs:
                Toggle("Только чтение", isOn: item.flag)
                    .labelsHidden()
                    .tint(SteadColors.green)
            case .memorySwap:
                TextField("как у памяти или -1 (без ограничения)", text: item.value)
                    .keyboardType(.numbersAndPunctuation)
                    .steadField()
            case .cpuShares:
                TextField("от 2 до 262144", text: item.value)
                    .keyboardType(.numberPad)
                    .steadField()
            case .entrypoint:
                TextField("например /bin/sh -c", text: item.value)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .steadField()
            case .hostname:
                TextField("по имени контейнера", text: item.value)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .steadField()
            case .workingDir:
                TextField("/путь в контейнере", text: item.value)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .steadField()
            case .extraHosts:
                TextField("имя:адрес, например api.local:192.168.1.10", text: item.value)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .steadField()
            case .dns:
                TextField("IP-адрес DNS-сервера", text: item.value)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .steadField()
            case .dnsSearch:
                TextField("домен поиска, например local", text: item.value)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .steadField()
            case .dnsOptions:
                TextField("например ndots:1", text: item.value)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .steadField()
            case .capAdd:
                TextField("например NET_ADMIN", text: item.value)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .steadField()
            case .capDrop:
                TextField("например NET_RAW", text: item.value)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .steadField()
            case .devices:
                TextField("/dev/путь[:цель[:права]]", text: item.value)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .steadField()
            case .pidsLimit:
                TextField("например 256", text: item.value)
                    .keyboardType(.numberPad)
                    .steadField()
            case .ulimits:
                TextField("nofile=1024:2048", text: item.value)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .steadField()
            case .stopSignal:
                TextField("SIGTERM", text: item.value)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .steadField()
            case .stopTimeout:
                TextField("от 0 до 300 секунд", text: item.value)
                    .keyboardType(.numberPad)
                    .steadField()
            case .healthcheck:
                VStack(alignment: .leading, spacing: 8) {
                    TextField("CMD-SHELL curl -f http://localhost/ || exit 1", text: item.value)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .steadField()
                    HStack(spacing: 8) {
                        TextField("интервал, с", text: item.secondary)
                            .keyboardType(.numberPad)
                            .steadField()
                        TextField("таймаут, с", text: item.tertiary)
                            .keyboardType(.numberPad)
                            .steadField()
                    }
                    HStack(spacing: 8) {
                        TextField("попыток", text: item.quaternary)
                            .keyboardType(.numberPad)
                            .steadField()
                        TextField("старт, с", text: item.quinary)
                            .keyboardType(.numberPad)
                            .steadField()
                    }
                }
            case .initProcess:
                Toggle("Процесс-инициализатор", isOn: item.flag)
                    .labelsHidden()
                    .tint(SteadColors.green)
            case .expose:
                TextField("80 или 53/udp", text: item.value)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .steadField()
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func addOption(_ option: RunOption, initial: String? = nil) {
        if option.isRepeatable {
            advItems.append(AdvItem(
                option: option,
                value: initial ?? option.defaultValue,
                secondary: option.defaultSecondary
            ))
            return
        }
        if let index = advItems.firstIndex(where: { $0.option == option }) {
            if let initial { advItems[index].value = initial }
            return
        }
        advItems.append(AdvItem(
            option: option,
            value: initial ?? option.defaultValue,
            secondary: option.defaultSecondary,
            flag: option.isFlag,
            tertiary: option.defaultTertiary,
            quaternary: option.defaultQuaternary,
            quinary: option.defaultQuinary
        ))
    }

    private func addParsedOption(_ parsed: AdvItem) {
        if parsed.option.isRepeatable {
            advItems.append(parsed)
        } else if let index = advItems.firstIndex(where: { $0.option == parsed.option }) {
            advItems[index] = parsed
        } else {
            advItems.append(parsed)
        }
    }

    private var pasteRunSheet: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("Вставьте команду запуска — поля формы заполнятся из неё.")
                    .font(SteadFont.sub)
                    .foregroundStyle(SteadColors.label2)
                TextField("docker run -d -p 8080:80 --name web nginx:alpine", text: $runPasteText, axis: .vertical)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .lineLimit(5...12)
                    .steadField()
                if let runPasteError, !runPasteError.isEmpty {
                    Text(loc(runPasteError))
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.red)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, SteadMetrics.screenPadding)
            .padding(.top, 12)
            .navigationTitle("Вставить из docker run")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("Закрыть") { showRunPaste = false }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Заполнить") { applyRunPaste() }
                        .disabled(runPasteText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func applyRunPaste() {
        guard let run = DockerRunParser.parse(runPasteText) else {
            runPasteError = "Не удалось разобрать команду docker run"
            return
        }
        applyParsedRun(run)
        showRunPaste = false
    }

    private func applyParsedRun(_ run: ParsedRun) {
        if !run.image.isEmpty {
            image = run.image
        }
        if !run.name.isEmpty {
            humanName = run.name
        }
        if !run.environment.isEmpty {
            var lines = environment
                .split(whereSeparator: { $0 == "\n" || $0 == ";" })
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            for entry in run.environment where !lines.contains(entry) {
                lines.append(entry)
            }
            environment = lines.joined(separator: "\n")
        }
        if !run.command.isEmpty {
            command = run.command
        }
        for option in run.options {
            addParsedOption(option)
        }
        for (index, port) in run.ports.enumerated() {
            if index == 0, hostPort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
               containerPort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                hostPort = port.host
                containerPort = port.container
                continue
            }
            let suffix = port.proto == "tcp" || port.proto.isEmpty ? "" : "/\(port.proto)"
            let value = port.host.isEmpty
                ? "\(port.container)\(suffix)"
                : "\(port.host):\(port.container)\(suffix)"
            addOption(.ports, initial: value)
        }
        showAdvanced = true
    }

    @ViewBuilder
    private func fieldRow<Content: View>(key: String, help: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(key)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(SteadColors.label2)
                if let help {
                    HelpBadge(help: help)
                }
                Spacer()
            }
            content()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private var submitButton: some View {
        Button {
            submit()
        } label: {
            Text(isEdit ? loc("Сохранить") : loc("Запустить"))
        }
        .buttonStyle(PrimaryButtonStyle(tint: submitEnabled ? SteadColors.blue : SteadColors.bg4))
        .disabled(!submitEnabled)
        .padding(.top, 18)
    }

    private var submitEnabled: Bool {
        !image.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && controller.canLocalOperate
            && !controller.operationBusy
    }

    private func loadInitial() {
        guard !loaded else { return }
        loaded = true
        switch mode {
        case .create(let image, let name):
            self.image = image
            if !name.isEmpty {
                self.humanName = name
            }
            // Название и порты не подставляем из каталога: настройки образа
            // могут меняться, пользователь сам читает описание и задаёт их.
        case .edit(let localID):
            guard let draft = controller.localContainers.first(where: { $0.id == localID }) else { return }
            self.image = draft.imageReference
            self.humanName = AppCatalog.displayName(name: draft.name, image: draft.imageReference, labels: draft.labels)
            self.environment = draft.environment.joined(separator: "\n")
            self.command = Self.joinTokens(draft.command + draft.arguments)
            self.lanAccess = draft.lanAccess
            var items: [AdvItem] = []
            if draft.restartPolicy.mode != .no {
                items.append(AdvItem(option: .restart, value: draft.restartPolicy.mode.rawValue))
            }
            if let memory = draft.memoryLimitMB {
                items.append(AdvItem(option: .memory, value: String(memory)))
            }
            if let nano = draft.nanoCpus {
                items.append(AdvItem(option: .cpus, value: Self.formatCores(nano)))
            }
            if !draft.user.isEmpty {
                items.append(AdvItem(option: .user, value: draft.user))
            }
            if draft.privileged {
                items.append(AdvItem(option: .privileged, value: "", flag: true))
            }
            for (key, value) in draft.labels.sorted(by: { $0.key < $1.key })
            where key != AppCatalog.humanNameLabel {
                items.append(AdvItem(option: .labels, value: "\(key)=\(value)"))
            }
            if let shm = draft.shmSizeBytes {
                items.append(AdvItem(option: .shm, value: String(shm / 1_048_576)))
            }
            let driver = draft.logConfig.driver.isEmpty ? "json-file" : draft.logConfig.driver
            if driver != "json-file" {
                items.append(AdvItem(option: .logDriver, value: driver))
            }
            if draft.logConfig.maxSize != nil || draft.logConfig.maxFile != nil {
                items.append(AdvItem(
                    option: .logRotation,
                    value: draft.logConfig.maxSize ?? "10m",
                    secondary: draft.logConfig.maxFile.map(String.init) ?? "3"
                ))
            }
            for mount in draft.mounts {
                items.append(AdvItem(
                    option: .volumes,
                    value: "\(mount.volumeName):\(mount.containerPath)\(mount.readOnly ? ":ro" : "")"
                ))
            }
            if let mapping = draft.ports.first(where: { $0.hostPort != nil }) ?? draft.ports.first {
                self.containerPort = "\(mapping.containerPort)"
                self.hostPort = mapping.hostPort.map(String.init) ?? ""
                let primaryIndex = draft.ports.firstIndex(of: mapping) ?? 0
                for (index, port) in draft.ports.enumerated() where index != primaryIndex {
                    items.append(AdvItem(option: .ports, value: Self.formatPort(port)))
                }
            }
            if let swap = draft.memorySwapMB {
                items.append(AdvItem(option: .memorySwap, value: String(swap)))
            }
            if let shares = draft.cpuShares {
                items.append(AdvItem(option: .cpuShares, value: String(shares)))
            }
            if draft.readonlyRootfs {
                items.append(AdvItem(option: .readonlyRootfs, value: "", flag: true))
            }
            if let entrypoint = draft.entrypoint, !entrypoint.isEmpty {
                items.append(AdvItem(option: .entrypoint, value: Self.joinTokens(entrypoint)))
            }
            if let hostname = draft.hostname, !hostname.isEmpty {
                items.append(AdvItem(option: .hostname, value: hostname))
            }
            if let workingDir = draft.workingDir, !workingDir.isEmpty {
                items.append(AdvItem(option: .workingDir, value: workingDir))
            }
            for host in draft.extraHosts {
                items.append(AdvItem(option: .extraHosts, value: host))
            }
            for server in draft.dns {
                items.append(AdvItem(option: .dns, value: server))
            }
            for domain in draft.dnsSearch {
                items.append(AdvItem(option: .dnsSearch, value: domain))
            }
            for option in draft.dnsOptions {
                items.append(AdvItem(option: .dnsOptions, value: option))
            }
            for cap in draft.capAdd {
                items.append(AdvItem(option: .capAdd, value: Self.displayCapability(cap)))
            }
            for cap in draft.capDrop {
                items.append(AdvItem(option: .capDrop, value: Self.displayCapability(cap)))
            }
            for device in draft.devices {
                var text = device.hostPath
                if let target = device.containerPath, !target.isEmpty {
                    text += ":\(target)"
                    if device.permissions != "rwm" && !device.permissions.isEmpty {
                        text += ":\(device.permissions)"
                    }
                }
                items.append(AdvItem(option: .devices, value: text))
            }
            if let pids = draft.pidsLimit {
                items.append(AdvItem(option: .pidsLimit, value: String(pids)))
            }
            for limit in draft.ulimits {
                items.append(AdvItem(
                    option: .ulimits,
                    value: limit.soft == limit.hard
                        ? "\(limit.name)=\(limit.soft)"
                        : "\(limit.name)=\(limit.soft):\(limit.hard)"
                ))
            }
            if let signal = draft.stopSignal, !signal.isEmpty {
                items.append(AdvItem(option: .stopSignal, value: signal))
            }
            if let timeout = draft.stopTimeout {
                items.append(AdvItem(option: .stopTimeout, value: String(timeout)))
            }
            if let check = draft.healthcheck, !check.test.isEmpty {
                let value: String
                switch check.test[0].uppercased() {
                case "NONE":
                    value = "NONE"
                case "CMD":
                    value = "CMD " + Self.joinTokens(Array(check.test.dropFirst()))
                case "CMD-SHELL":
                    value = "CMD-SHELL " + (check.test.count > 1 ? check.test[1] : "")
                default:
                    value = Self.joinTokens(check.test)
                }
                items.append(AdvItem(
                    option: .healthcheck,
                    value: value,
                    secondary: check.intervalSeconds.map(String.init) ?? "",
                    tertiary: check.timeoutSeconds.map(String.init) ?? "",
                    quaternary: check.retries.map(String.init) ?? "",
                    quinary: check.startPeriodSeconds.map(String.init) ?? ""
                ))
            }
            if draft.initProcess {
                items.append(AdvItem(option: .initProcess, value: "", flag: true))
            }
            for port in draft.exposedPorts {
                items.append(AdvItem(option: .expose, value: Self.formatPort(port)))
            }
            self.advItems = items
        }
    }

    private static func joinTokens(_ tokens: [String]) -> String {
        tokens.map { token in
            if token.contains(where: { $0.isWhitespace }) || token.contains("\"") {
                return "\"" + token.replacingOccurrences(of: "\"", with: "\\\"") + "\""
            }
            return token
        }.joined(separator: " ")
    }

    private static func displayCapability(_ cap: String) -> String {
        let upper = cap.uppercased()
        return upper.hasPrefix("CAP_") ? String(upper.dropFirst(4)) : upper
    }

    private static func formatCores(_ nanoCpus: Int64?) -> String {
        guard let nanoCpus else { return "" }
        let cores = Double(nanoCpus) / 1_000_000_000
        if cores == cores.rounded() {
            return String(Int(cores))
        }
        return String(format: "%g", cores)
    }

    private static func formatPort(_ mapping: PortMapping) -> String {
        let suffix = mapping.protocol == "tcp" || mapping.protocol.isEmpty ? "" : "/\(mapping.protocol)"
        if let host = mapping.hostPort {
            return "\(host):\(mapping.containerPort)\(suffix)"
        }
        return "\(mapping.containerPort)\(suffix)"
    }

    private struct ParsedSettings {
        var memoryMB: Int?
        var memorySwapMB: Int?
        var nanoCpus: Int64?
        var cpuShares: Int?
        var user: String
        var privileged: Bool
        var readonlyRootfs: Bool
        var labels: [String: String]
        var shmSizeBytes: Int64?
        var logConfig: ContainerLogConfig
        var mounts: [ContainerMount]
        var extraPorts: [PortMapping]
        var restartMode: ContainerRestartMode
        var entrypoint: String
        var hostname: String
        var workingDir: String
        var extraHosts: [String]
        var dns: [String]
        var dnsSearch: [String]
        var dnsOptions: [String]
        var capAdd: [String]
        var capDrop: [String]
        var devices: [ContainerDevice]
        var pidsLimit: Int?
        var ulimits: [ContainerUlimit]
        var stopSignal: String
        var stopTimeout: Int?
        var healthcheck: ContainerHealthcheck?
        var initProcess: Bool
        var exposedPorts: [PortMapping]
    }

    /// Разбор расширенных полей формы (всё, что уходит в docker run:
    /// ресурсы, пользователь, метки, /dev/shm, журнал, тома, порты, сеть,
    /// capabilities, устройства, лимиты и healthcheck).
    /// При ошибке ставит `localError` и возвращает nil.
    private func parseSettings() -> ParsedSettings? {
        var memory: Int?
        var memorySwap: Int?
        var nano: Int64?
        var cpuShares: Int?
        var cleanUser = ""
        var privileged = false
        var readonlyRootfs = false
        var labels: [String: String] = [:]
        var shmBytes: Int64?
        var logConfig = ContainerLogConfig()
        var mounts: [ContainerMount] = []
        var ports: [PortMapping] = []
        var restartMode: ContainerRestartMode = .no
        var entrypoint = ""
        var hostname = ""
        var workingDir = ""
        var extraHosts: [String] = []
        var dns: [String] = []
        var dnsSearch: [String] = []
        var dnsOptions: [String] = []
        var capAdd: [String] = []
        var capDrop: [String] = []
        var devices: [ContainerDevice] = []
        var pidsLimit: Int?
        var ulimits: [ContainerUlimit] = []
        var stopSignal = ""
        var stopTimeout: Int?
        var healthcheck: ContainerHealthcheck?
        var initProcess = false
        var exposedPorts: [PortMapping] = []

        func cleanList(_ item: AdvItem) -> String {
            item.value.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        for item in advItems {
            switch item.option {
            case .restart:
                restartMode = ContainerRestartMode(rawValue: item.value) ?? .no
            case .memory:
                let text = item.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    guard let value = Int(text), value >= 16, value <= 65_536 else {
                        localError = "лимит памяти — целое число от 16 до 65536 МБ"
                        return nil
                    }
                    memory = value
                }
            case .memorySwap:
                let text = item.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    if text == "-1" {
                        memorySwap = -1
                    } else {
                        guard let value = Int(text), value >= 1, value <= 65_536 else {
                            localError = "лимит swap — от 1 до 65536 МБ или -1 (без ограничения)"
                            return nil
                        }
                        memorySwap = value
                    }
                }
            case .cpus:
                let text = item.value
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                    .replacingOccurrences(of: ",", with: ".")
                if !text.isEmpty {
                    guard let cores = Double(text) else {
                        localError = "лимит процессора — число ядер, например 0.5 или 1"
                        return nil
                    }
                    let value = Int64((cores * 1_000_000_000).rounded())
                    guard value >= 1_000_000, value <= 16_000_000_000 else {
                        localError = "лимит процессора — от 0.001 до 16 ядер"
                        return nil
                    }
                    nano = value
                }
            case .cpuShares:
                let text = item.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    guard let value = Int(text), value >= 2, value <= 262_144 else {
                        localError = "вес процессора — целое число от 2 до 262144"
                        return nil
                    }
                    cpuShares = value
                }
            case .user:
                let text = item.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if text.contains(where: { $0.isWhitespace }) {
                    localError = "имя пользователя не должно содержать пробелы"
                    return nil
                }
                cleanUser = text
            case .privileged:
                privileged = item.flag
            case .readonlyRootfs:
                readonlyRootfs = item.flag
            case .labels:
                let line = item.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !line.isEmpty {
                    guard let eq = line.firstIndex(of: "=") else {
                        localError = "метка должна быть в виде KEY=value"
                        return nil
                    }
                    let key = line[..<eq].trimmingCharacters(in: .whitespaces)
                    let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
                    guard !key.isEmpty else {
                        localError = "метка должна быть в виде KEY=value"
                        return nil
                    }
                    labels[key] = value
                }
            case .shm:
                let text = item.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    guard let mb = Int(text), mb >= 1, mb <= 4096 else {
                        localError = "размер /dev/shm — целое число мегабайт от 1 до 4096"
                        return nil
                    }
                    shmBytes = Int64(mb) * 1_048_576
                }
            case .logDriver:
                logConfig.driver = item.value.isEmpty ? "json-file" : item.value
            case .logRotation:
                let size = item.value.trimmingCharacters(in: .whitespacesAndNewlines)
                logConfig.maxSize = size.isEmpty ? nil : size
                let fileText = item.secondary.trimmingCharacters(in: .whitespacesAndNewlines)
                if !fileText.isEmpty {
                    guard let value = Int(fileText), value >= 1, value <= 100 else {
                        localError = "число файлов журнала — от 1 до 100"
                        return nil
                    }
                    logConfig.maxFile = value
                }
            case .volumes:
                let line = item.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if line.isEmpty { continue }
                let parts = line.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
                guard parts.count >= 2 else {
                    localError = "том указывается как имя:/путь[:ro]"
                    return nil
                }
                let volume = parts[0].trimmingCharacters(in: .whitespaces)
                let path = parts[1].trimmingCharacters(in: .whitespaces)
                let readOnly = parts.dropFirst(2).contains("ro")
                guard !volume.isEmpty, path.hasPrefix("/"), path.count > 1 else {
                    localError = "том указывается как имя:/путь[:ro], путь в контейнере должен начинаться с /"
                    return nil
                }
                mounts.append(ContainerMount(volumeName: volume, containerPath: path, readOnly: readOnly))
            case .ports:
                let raw = item.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if raw.isEmpty { continue }
                var line = raw
                var proto = "tcp"
                if let slash = line.lastIndex(of: "/") {
                    let value = line[line.index(after: slash)...].lowercased()
                    guard value == "tcp" || value == "udp" else {
                        localError = "протокол порта — tcp или udp"
                        return nil
                    }
                    proto = value
                    line = String(line[..<slash])
                }
                let parts = line.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
                var host: Int?
                var container: Int?
                if parts.count == 1 {
                    container = Int(parts[0].trimmingCharacters(in: .whitespaces))
                } else if parts.count == 2 {
                    let hostText = parts[0].trimmingCharacters(in: .whitespaces)
                    host = hostText.isEmpty ? nil : Int(hostText)
                    container = Int(parts[1].trimmingCharacters(in: .whitespaces))
                }
                guard let container, container >= 1, container <= 65535 else {
                    localError = "порт указывается как 8081:80 или 80[/udp]"
                    return nil
                }
                if let host, host < 1 || host > 65535 {
                    localError = "порт телефона должен быть от 1 до 65535"
                    return nil
                }
                ports.append(PortMapping(hostPort: host, containerPort: container, protocol: proto))
            case .entrypoint:
                entrypoint = item.value.trimmingCharacters(in: .whitespacesAndNewlines)
            case .hostname:
                hostname = item.value.trimmingCharacters(in: .whitespacesAndNewlines)
            case .workingDir:
                workingDir = item.value.trimmingCharacters(in: .whitespacesAndNewlines)
            case .extraHosts:
                let text = cleanList(item)
                if !text.isEmpty { extraHosts.append(text) }
            case .dns:
                let text = cleanList(item)
                if !text.isEmpty { dns.append(text) }
            case .dnsSearch:
                let text = cleanList(item)
                if !text.isEmpty { dnsSearch.append(text) }
            case .dnsOptions:
                let text = cleanList(item)
                if !text.isEmpty { dnsOptions.append(text) }
            case .capAdd:
                let text = cleanList(item)
                if !text.isEmpty { capAdd.append(text) }
            case .capDrop:
                let text = cleanList(item)
                if !text.isEmpty { capDrop.append(text) }
            case .devices:
                let text = cleanList(item)
                if text.isEmpty { continue }
                let parts = text.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
                guard let first = parts.first, first.hasPrefix("/dev/"), !first.contains("..") else {
                    localError = "устройство указывается как /dev/путь[:цель[:права]]"
                    return nil
                }
                let target = parts.count > 1 && !parts[1].isEmpty ? parts[1] : nil
                let perms = parts.count > 2 ? parts[2] : "rwm"
                devices.append(ContainerDevice(hostPath: first, containerPath: target, permissions: perms))
            case .pidsLimit:
                let text = item.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    guard let value = Int(text), value >= 1, value <= 4_194_304 else {
                        localError = "лимит процессов — целое число от 1 до 4194304"
                        return nil
                    }
                    pidsLimit = value
                }
            case .ulimits:
                let text = cleanList(item)
                if text.isEmpty { continue }
                let parts = text.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                guard parts.count == 2 else {
                    localError = "лимит ресурсов указывается как имя=мягкий[:жёсткий], например nofile=1024:2048"
                    return nil
                }
                let name = parts[0].trimmingCharacters(in: .whitespaces).lowercased()
                let limits = parts[1].split(separator: ":", omittingEmptySubsequences: false).map(String.init)
                guard !name.isEmpty, limits.count == 1 || limits.count == 2,
                      let soft = Int(limits[0].trimmingCharacters(in: .whitespaces)),
                      let hard = limits.count == 2 ? Int(limits[1].trimmingCharacters(in: .whitespaces)) : soft,
                      soft >= 0, hard >= soft else {
                    localError = "лимит ресурсов указывается как имя=мягкий[:жёсткий], например nofile=1024:2048"
                    return nil
                }
                ulimits.append(ContainerUlimit(name: name, soft: soft, hard: hard))
            case .stopSignal:
                stopSignal = item.value.trimmingCharacters(in: .whitespacesAndNewlines)
            case .stopTimeout:
                let text = item.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !text.isEmpty {
                    guard let value = Int(text), value >= 0, value <= 300 else {
                        localError = "таймаут остановки — от 0 до 300 секунд"
                        return nil
                    }
                    stopTimeout = value
                }
            case .healthcheck:
                let raw = item.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if raw.isEmpty { healthcheck = nil; continue }
                var test: [String]
                let upper = raw.uppercased()
                if upper == "NONE" {
                    test = ["NONE"]
                } else if upper.hasPrefix("CMD-SHELL ") {
                    test = ["CMD-SHELL", String(raw.dropFirst(10)).trimmingCharacters(in: .whitespaces)]
                } else if upper.hasPrefix("CMD ") {
                    do {
                        test = ["CMD"] + (try ContainerCommandLine.parse(String(raw.dropFirst(4))))
                    } catch {
                        localError = String(describing: error)
                        return nil
                    }
                } else {
                    test = ["CMD-SHELL", raw]
                }
                func optionalInt(_ text: String, _ message: String) -> Int?? {
                    let clean = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if clean.isEmpty { return .some(nil) }
                    guard let value = Int(clean), value >= 0, value <= 86_400 else {
                        self.localError = message
                        return nil
                    }
                    return .some(value)
                }
                guard let interval = optionalInt(item.secondary, "интервал healthcheck — от 1 до 86400 секунд"),
                      let timeout = optionalInt(item.tertiary, "таймаут healthcheck — от 1 до 86400 секунд"),
                      let retries = optionalInt(item.quaternary, "число попыток healthcheck — от 1 до 100"),
                      let start = optionalInt(item.quinary, "начальный период healthcheck — от 0 до 86400 секунд")
                else { return nil }
                healthcheck = ContainerHealthcheck(
                    test: test,
                    intervalSeconds: interval,
                    timeoutSeconds: timeout,
                    retries: retries,
                    startPeriodSeconds: start
                )
            case .initProcess:
                initProcess = item.flag
            case .expose:
                let raw = item.value.trimmingCharacters(in: .whitespacesAndNewlines)
                if raw.isEmpty { continue }
                var line = raw
                var proto = "tcp"
                if let slash = line.lastIndex(of: "/") {
                    let value = line[line.index(after: slash)...].lowercased()
                    guard value == "tcp" || value == "udp" else {
                        localError = "протокол открытого порта — tcp или udp"
                        return nil
                    }
                    proto = value
                    line = String(line[..<slash])
                }
                guard let port = Int(line.trimmingCharacters(in: .whitespaces)), port >= 1, port <= 65535 else {
                    localError = "открытый порт указывается как 80 или 53/udp"
                    return nil
                }
                exposedPorts.append(PortMapping(hostPort: nil, containerPort: port, protocol: proto))
            }
        }
        if logConfig.driver.isEmpty { logConfig.driver = "json-file" }
        return ParsedSettings(
            memoryMB: memory,
            memorySwapMB: memorySwap,
            nanoCpus: nano,
            cpuShares: cpuShares,
            user: cleanUser,
            privileged: privileged,
            readonlyRootfs: readonlyRootfs,
            labels: labels,
            shmSizeBytes: shmBytes,
            logConfig: logConfig,
            mounts: mounts,
            extraPorts: ports,
            restartMode: restartMode,
            entrypoint: entrypoint,
            hostname: hostname,
            workingDir: workingDir,
            extraHosts: extraHosts,
            dns: dns,
            dnsSearch: dnsSearch,
            dnsOptions: dnsOptions,
            capAdd: capAdd,
            capDrop: capDrop,
            devices: devices,
            pidsLimit: pidsLimit,
            ulimits: ulimits,
            stopSignal: stopSignal,
            stopTimeout: stopTimeout,
            healthcheck: healthcheck,
            initProcess: initProcess,
            exposedPorts: exposedPorts
        )
    }

    private func submit() {
        localError = nil
        let trimmedImage = image.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedImage.isEmpty else { return }
        guard let settings = parseSettings() else { return }
        if isEdit {
            guard let row = editRow, let original = editDraft else { return }
            var updated = original
            var labels = settings.labels
            let cleanHuman = humanName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !cleanHuman.isEmpty {
                labels[AppCatalog.humanNameLabel] = cleanHuman
            }
            updated.labels = labels
            updated.environment = environment
                .split(whereSeparator: { $0 == "\n" || $0 == ";" })
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            do {
                let line = command.trimmingCharacters(in: .whitespacesAndNewlines)
                updated.command = line.isEmpty ? [] : try ContainerCommandLine.parse(line)
            } catch {
                localError = String(describing: error)
                return
            }
            updated.arguments = []
            updated.lanAccess = lanAccess
            updated.restartPolicy.mode = settings.restartMode
            updated.memoryLimitMB = settings.memoryMB
            updated.memorySwapMB = settings.memorySwapMB
            updated.nanoCpus = settings.nanoCpus
            updated.cpuShares = settings.cpuShares
            updated.user = settings.user
            updated.privileged = settings.privileged
            updated.readonlyRootfs = settings.readonlyRootfs
            updated.shmSizeBytes = settings.shmSizeBytes
            updated.logConfig = settings.logConfig
            updated.mounts = settings.mounts
            if !settings.entrypoint.isEmpty {
                do {
                    updated.entrypoint = try ContainerCommandLine.parse(settings.entrypoint)
                } catch {
                    localError = String(describing: error)
                    return
                }
            } else {
                updated.entrypoint = nil
            }
            updated.hostname = settings.hostname.isEmpty ? nil : settings.hostname
            updated.workingDir = settings.workingDir.isEmpty ? nil : settings.workingDir
            updated.extraHosts = settings.extraHosts
            updated.dns = settings.dns
            updated.dnsSearch = settings.dnsSearch
            updated.dnsOptions = settings.dnsOptions
            updated.capAdd = settings.capAdd
            updated.capDrop = settings.capDrop
            updated.devices = settings.devices
            updated.pidsLimit = settings.pidsLimit
            updated.ulimits = settings.ulimits
            updated.stopSignal = settings.stopSignal.isEmpty ? nil : settings.stopSignal
            updated.stopTimeout = settings.stopTimeout
            updated.healthcheck = settings.healthcheck
            updated.initProcess = settings.initProcess
            updated.exposedPorts = settings.exposedPorts
            updated.tty = true
            var ports: [PortMapping] = []
            if let container = Int(containerPort.trimmingCharacters(in: .whitespaces)) {
                let host = Int(hostPort.trimmingCharacters(in: .whitespaces))
                ports = [PortMapping(hostPort: host, containerPort: container)]
            }
            updated.ports = ports + settings.extraPorts
            controller.editContainer(row, updated: updated)
            if controller.operationError == nil {
                path.removeAll()
            }
            return
        }

        // Контейнер сохраняется сразу: приложение уже видно в списках, даже
        // если образ ещё скачивается. Загрузка идёт фоном.
        let imageReady = imageAvailable
        createNow(trimmedImage, settings: settings, imageReady: imageReady)
    }

    private func createNow(_ trimmedImage: String, settings: ParsedSettings, imageReady: Bool) {
        var ports = settings.extraPorts
        if let container = Int(containerPort.trimmingCharacters(in: .whitespaces)) {
            let host = Int(hostPort.trimmingCharacters(in: .whitespaces))
            ports.insert(PortMapping(hostPort: host, containerPort: container), at: 0)
        }
        let dockerName = uniqueDockerName(for: trimmedImage)
        var labels = settings.labels
        let cleanHuman = humanName.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanHuman.isEmpty {
            labels[AppCatalog.humanNameLabel] = cleanHuman
        }
        let restartPolicy = ContainerRestartPolicy(mode: settings.restartMode)
        let wasReady = controller.canOperate
        Haptics.success()
        controller.createContainer(
            image: trimmedImage,
            name: dockerName,
            containerPort: containerPort,
            hostPort: hostPort,
            command: command,
            environment: environment,
            shmSizeMB: settings.shmSizeBytes.map { String($0 / 1_048_576) } ?? "",
            mounts: settings.mounts,
            ports: ports,
            lanAccess: lanAccess,
            restartPolicy: restartPolicy,
            memoryLimitMB: settings.memoryMB,
            nanoCpus: settings.nanoCpus,
            user: settings.user,
            privileged: settings.privileged,
            labels: labels,
            logConfig: settings.logConfig,
            entrypoint: settings.entrypoint,
            hostname: settings.hostname,
            workingDir: settings.workingDir,
            extraHosts: settings.extraHosts,
            dns: settings.dns,
            dnsSearch: settings.dnsSearch,
            dnsOptions: settings.dnsOptions,
            capAdd: settings.capAdd,
            capDrop: settings.capDrop,
            devices: settings.devices,
            readonlyRootfs: settings.readonlyRootfs,
            pidsLimit: settings.pidsLimit,
            ulimits: settings.ulimits,
            memorySwapMB: settings.memorySwapMB,
            cpuShares: settings.cpuShares,
            stopSignal: settings.stopSignal,
            stopTimeout: settings.stopTimeout,
            healthcheck: settings.healthcheck,
            initProcess: settings.initProcess,
            exposedPorts: settings.exposedPorts,
            tty: true
        )
        if controller.operationError != nil { return }
        if openAfterRun, let created = controller.localContainers.first(where: { $0.name == dockerName }) {
            if wasReady || !imageReady {
                // createContainer/загрузка сразу занимают операцию, поэтому
                // запускаем, как только она закончится.
                startWhenReady(localID: created.id)
            } else if let row = controller.containerRows.first(where: { $0.localID == created.id }) {
                controller.startContainer(row)
            }
        }
        path.removeAll()
        if !imageReady {
            controller.downloadImage(reference: trimmedImage)
        }
    }

    private func startWhenReady(localID: String) {
        Task { @MainActor in
            for _ in 0..<1800 {
                if controller.operationError != nil { return }
                guard let row = controller.containerRows.first(where: { $0.localID == localID }) else {
                    try? await Task.sleep(nanoseconds: 200_000_000)
                    continue
                }
                if row.isRunning { return }
                if let local = controller.localContainers.first(where: { $0.id == localID }) {
                    if local.state == .failed { return }
                    if row.dockerID != nil, !controller.operationBusy, !controller.dockerSyncing {
                        controller.startContainer(row)
                        return
                    }
                }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
    }

    private func uniqueDockerName(for image: String) -> String {
        let base = Self.sanitize(AppCatalog.shortNote(for: image).replacingOccurrences(of: " ", with: "-"))
        let existing = Set(controller.localContainers.map { $0.name })
        if !existing.contains(base) { return base }
        var index = 2
        while existing.contains("\(base)-\(index)") { index += 1 }
        return "\(base)-\(index)"
    }

    private static func sanitize(_ raw: String) -> String {
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
        var result = raw.lowercased().map { allowed.contains($0) ? $0 : "-" }
        while result.first == "-" { result.removeFirst() }
        while result.last == "-" { result.removeLast() }
        if result.isEmpty { result = Array("app") }
        return String(result.prefix(48))
    }
}

enum ImageNameMatch {
    static func same(_ lhs: String, _ rhs: String) -> Bool {
        normalize(lhs) == normalize(rhs)
    }

    static func normalize(_ raw: String) -> String {
        var value = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if value.hasPrefix("docker.io/") { value.removeFirst("docker.io/".count) }
        if value.hasPrefix("library/") { value.removeFirst("library/".count) }
        if !value.contains(":") { value += ":latest" }
        return value
    }
}

/// «?»-подсказка про Docker-термины параметров (правило дизайнера: подсказки
/// объясняют Docker, а не наше приложение).
struct HelpBadge: View {
    let help: String
    @State private var shown = false

    var body: some View {
        Button {
            shown.toggle()
        } label: {
            Text("?")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(SteadColors.label2)
                .fixedSize()
                .frame(width: 18, height: 18)
                .background(SteadColors.bg3, in: Circle())
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .sheet(isPresented: $shown) {
            NavigationStack {
                ScrollView {
                    Text(loc(text))
                        .font(.system(size: 14))
                        .foregroundStyle(SteadColors.label2)
                        .lineSpacing(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(16)
                }
                .background(SteadColors.bg)
                .navigationTitle(loc(title))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Готово") { shown = false }
                    }
                }
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
    }

    private var title: String {
        switch help {
        case "image": return "Образ"
        case "name": return "Имя"
        case "port": return "Порт"
        case "env": return "Переменные окружения"
        case "command": return "Команда"
        case "restart": return "Политика перезапуска"
        case "data": return "Данные"
        case "lan": return "Доступ с других устройств"
        case "memory": return "Лимит памяти"
        case "cpu": return "Лимит процессора"
        case "user": return "Пользователь"
        case "privileged": return "Привилегированный"
        case "labels": return "Метки"
        case "shm": return "Размер /dev/shm"
        case "logging": return "Журнал контейнера"
        case "mounts": return "Тома"
        case "group-lan-access": return "Доступ группы с других устройств"
        case "extraports": return "Дополнительные порты"
        case "memory-swap": return "Лимит swap"
        case "cpu-shares": return "Вес процессора"
        case "readonly": return "Только чтение"
        case "entrypoint": return "Точка входа"
        case "hostname": return "Имя хоста"
        case "workdir": return "Рабочий каталог"
        case "add-host": return "Запись /etc/hosts"
        case "dns": return "DNS"
        case "cap-add": return "Добавить capability"
        case "cap-drop": return "Убрать capability"
        case "device": return "Устройство"
        case "pids-limit": return "Лимит процессов"
        case "ulimit": return "Лимит ресурсов"
        case "stop-signal": return "Сигнал остановки"
        case "stop-timeout": return "Таймаут остановки"
        case "healthcheck": return "Проверка состояния"
        case "init": return "Процесс-инициализатор"
        case "expose": return "Открыть порт"
        case "registry-token": return "Токен реестра"
        default: return help
        }
    }

    private var text: String {
        switch help {
        case "image":
            return "Образ Docker — из чего создаётся контейнер, например nextcloud:29 или nginx:1.27. При первом запуске скачивается из реестра."
        case "name":
            return "Имя контейнера в Docker: латинские буквы, цифры, «_», «.» и «-». На экране приложения показывается человеческое название."
        case "port":
            return "Проброс порта: порт на телефоне открывает порт внутри контейнера. Слева — порт телефона (localhost:8080), справа — порт контейнера (80)."
        case "env":
            return "Переменные окружения передаются в контейнер при запуске в виде KEY=value, по одной в строке."
        case "command":
            return "Команда заменяет CMD образа. Если поле пустое, контейнер запускает команду по умолчанию из образа."
        case "restart":
            return "Политика перезапуска: «При сбое» перезапускает при ошибке, «Всегда» и «Пока запущено» — после остановки контейнера или перезапуска Docker."
        case "data":
            return "Том Docker хранит данные контейнера в папке на iPhone. При удалении приложения том остаётся."
        case "lan":
            return "Пока выключено, приложение открывается только на этом iPhone по адресу localhost:<порт>. Включите, чтобы другие устройства в этой же сети могли открыть его по адресу телефона."
        case "memory":
            return "Максимальный объём памяти для контейнера в мегабайтах (docker run --memory). Пусто — без ограничения."
        case "cpu":
            return "Ограничение процессора в ядрах (docker run --cpus): 0.5 — половина ядра, 1 — одно ядро. Пусто — без ограничения."
        case "user":
            return "Пользователь внутри контейнера (docker run --user): uid, uid:gid или имя из /etc/passwd образа. Пусто — пользователь из образа."
        case "privileged":
            return "Привилегированный контейнер (docker run --privileged): доступ ко всем устройствам и возможностям ядра. Нужен редко и ослабляет изоляцию."
        case "labels":
            return "Метки контейнера (docker run --label): пары KEY=value, по одной в строке."
        case "shm":
            return "Размер /dev/shm в мегабайтах (docker run --shm-size). По умолчанию 64 МБ."
        case "logging":
            return "Драйвер журнала (docker run --log-driver) и ротация размера и числа файлов (--log-opt max-size, max-file)."
        case "mounts":
            return "Тома (docker run -v): имя тома, двоеточие, путь в контейнере, при необходимости :ro для чтения. По одной в строке. Том хранится на iPhone."
        case "group-lan-access":
            return "Открывает все приложения группы для других устройств в локальной сети. Когда приложение убирают из группы, возвращается его собственная настройка доступа."
        case "extraports":
            return "Дополнительные порты (docker run -p): порт телефона:порт контейнера, можно указать /udp. По одной в строке."
        case "memory-swap":
            return "Общий лимит памяти и swap в мегабайтах (docker run --memory-swap). Задаётся вместе с лимитом памяти; -1 — swap без ограничения."
        case "cpu-shares":
            return "Относительный вес процессора (docker run --cpu-shares): от 2 до 262144. Больше вес — больше процессорного времени при конкуренции."
        case "readonly":
            return "Корневая файловая система контейнера только для чтения (docker run --read-only). Записывать можно только в тома и /dev/shm."
        case "entrypoint":
            return "Точка входа заменяет ENTRYPOINT образа (docker run --entrypoint): например /bin/sh -c. Пусто — из образа."
        case "hostname":
            return "Имя хоста внутри контейнера (docker run --hostname). Пусто — по имени контейнера."
        case "workdir":
            return "Рабочий каталог процесса (docker run --workdir): абсолютный путь в контейнере. Пусто — из образа."
        case "add-host":
            return "Дополнительная запись в /etc/hosts (docker run --add-host): имя:адрес, например api.local:192.168.1.10."
        case "dns":
            return "DNS-сервер контейнера (docker run --dns): IP-адрес."
        case "dnsSearch":
            return "Домен поиска DNS (docker run --dns-search)."
        case "dnsOptions":
            return "Опция DNS (docker run --dns-option), например ndots:1."
        case "cap-add":
            return "Добавить capability ядра (docker run --cap-add), например NET_ADMIN или ALL."
        case "cap-drop":
            return "Убрать capability ядра (docker run --cap-drop), например NET_RAW или ALL."
        case "device":
            return "Проброс устройства гостевого Linux (docker run --device): /dev/путь[:цель[:права]], например /dev/null."
        case "pids-limit":
            return "Максимальное число процессов контейнера (docker run --pids-limit)."
        case "ulimit":
            return "Лимит ресурсов процесса (docker run --ulimit): имя=мягкий[:жёсткий], например nofile=1024:2048."
        case "stop-signal":
            return "Сигнал остановки контейнера (docker run --stop-signal), например SIGTERM или SIGINT."
        case "stop-timeout":
            return "Сколько секунд ждать остановки перед SIGKILL (docker run --stop-timeout): от 0 до 300."
        case "healthcheck":
            return "Проверка состояния контейнера (docker run --health-cmd и др.): команда оболочки (CMD-SHELL) или CMD ...; NONE отключает проверку образа. Интервал, таймаут и старт — в секундах."
        case "init":
            return "Запустить процесс-инициализатор PID1 (docker run --init): убирает зомби-процессы и передаёт сигналы дочерним процессам."
        case "expose":
            return "Открыть порт внутри сети контейнеров без проброса на телефон (docker run --expose): 80 или 53/udp."
        case "registry-token":
            return "Токен Docker Hub: Account settings → Security → New access token. Вход поднимает лимит бесплатных скачиваний. Для своего реестра — пароль или токен доступа. Токен хранится в связке ключей и больше не показывается."
        default:
            return ""
        }
    }
}
