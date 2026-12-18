import SwiftUI
import SteadCore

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
    @State private var autoStart = false
    @State private var lanAccess = false
    @State private var restartMode: ContainerRestartMode = .no
    @State private var groupName: String?
    @State private var showAdvanced = false
    @State private var loaded = false
    @State private var pendingAfterDownload = false
    @State private var pendingOpenAfterCreate = false
    @State private var localError: String?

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

    private var look: AppLook? { AppCatalog.look(for: image) }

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
                        Text(text)
                            .font(SteadFont.caption)
                            .foregroundStyle(SteadColors.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if let prompt = controller.registrySignIn {
                            Button(prompt.title) {
                                path.append(.registries)
                            }
                            .buttonStyle(SoftSmallButtonStyle())
                        }
                    }
                    .padding(.top, 12)
                }
                if controller.operationBusy {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(controller.operationStage.isEmpty ? "Подождите…" : controller.operationStage)
                            .font(SteadFont.caption)
                            .foregroundStyle(SteadColors.label2)
                        Spacer()
                    }
                    .padding(.top, 12)
                }
                submitButton
                if isEdit, let row = editRow {
                    Button(role: .destructive) {
                        controller.deleteContainerRow(row)
                        path.removeAll()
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
            .padding(.bottom, 32)
        }
        .scrollIndicators(.hidden)
        .navigationTitle(isEdit ? "Изменить приложение" : "Новое приложение")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: loadInitial)
        .onChange(of: controller.operationBusy) { _, busy in
            if !busy { finishPending() }
        }
    }

    private func editHeader(_ draft: LocalContainer) -> some View {
        HStack(spacing: 12) {
            GlyphTile(glyph: AppCatalog.glyph(for: draft.imageReference), tint: AppCatalog.tint(for: draft.imageReference))
            VStack(alignment: .leading, spacing: 3) {
                Text(AppCatalog.displayName(name: draft.name, image: draft.imageReference, labels: draft.labels))
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(SteadColors.label)
                Text(isRunning(draft) ? "Работает · изменения применятся после перезапуска" : "Остановлено")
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
                HStack {
                    Text("Группа")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(SteadColors.label2)
                    Spacer()
                    Menu {
                        Button {
                            groupName = nil
                        } label: {
                            if groupName == nil {
                                Label("Без группы", systemImage: Glyph.check.systemName)
                            } else {
                                Text("Без группы")
                            }
                        }
                        ForEach(controller.containerGroups) { group in
                            Button {
                                groupName = group.name
                            } label: {
                                if groupName == group.name {
                                    Label(group.name, systemImage: Glyph.check.systemName)
                                } else {
                                    Text(group.name)
                                }
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Text(groupName ?? "Без группы")
                                .font(SteadFont.body)
                                .foregroundStyle(groupName == nil ? SteadColors.label2 : SteadColors.blue)
                            Image(systemName: "chevron.up.chevron.down")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(SteadColors.label3)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(minHeight: 46)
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

    private var advancedFields: some View {
        VStack(spacing: 0) {
            ListDivider().padding(.top, 10)
            fieldRow(key: "Перезапуск", help: "restart") {
                Picker("Перезапуск", selection: $restartMode) {
                    Text("Нет").tag(ContainerRestartMode.no)
                    Text("При сбое").tag(ContainerRestartMode.onFailure)
                    Text("Всегда").tag(ContainerRestartMode.always)
                    Text("Пока запущено").tag(ContainerRestartMode.unlessStopped)
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .tint(SteadColors.blue)
            }
            ListDivider()
            Toggle(isOn: $autoStart) {
                Text("Запускать вместе с Docker")
                    .font(SteadFont.body)
                    .foregroundStyle(SteadColors.label)
            }
            .tint(SteadColors.green)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minHeight: 46)
            ListDivider()
            Toggle(isOn: $lanAccess) {
                HStack(spacing: 6) {
                    Text("Доступ из локальной сети")
                        .font(SteadFont.body)
                        .foregroundStyle(SteadColors.label)
                    HelpBadge(help: "lan")
                }
            }
            .tint(SteadColors.green)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(minHeight: 46)
        }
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
            Text(isEdit ? "Сохранить" : "Запустить")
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
            } else if let look = look {
                self.humanName = look.name
            }
            if let port = look?.webPort {
                self.containerPort = "\(port)"
                self.hostPort = "\(nextFreeHostPort())"
            }
        case .edit(let localID):
            guard let draft = controller.localContainers.first(where: { $0.id == localID }) else { return }
            self.image = draft.imageReference
            self.humanName = AppCatalog.displayName(name: draft.name, image: draft.imageReference, labels: draft.labels)
            self.environment = draft.environment.joined(separator: "\n")
            self.command = (draft.command + draft.arguments).joined(separator: " ")
            self.autoStart = draft.autoStart
            self.lanAccess = draft.lanAccess
            self.restartMode = draft.restartPolicy.mode
            self.groupName = draft.groupID
            if let mapping = draft.ports.first(where: { $0.hostPort != nil }) ?? draft.ports.first {
                self.containerPort = "\(mapping.containerPort)"
                self.hostPort = mapping.hostPort.map(String.init) ?? ""
            }
        }
    }

    private func nextFreeHostPort() -> Int {
        let used = Set(controller.localContainers.flatMap { $0.ports.compactMap { $0.hostPort } })
        let reserved = EngineController.reservedHostPorts()
        for port in 8000...8999 where !used.contains(port) && !reserved.contains(port) {
            return port
        }
        return 8080
    }

    private func submit() {
        localError = nil
        let trimmedImage = image.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedImage.isEmpty else { return }
        if isEdit {
            guard let row = editRow, let original = editDraft else { return }
            var updated = original
            updated.labels[AppCatalog.humanNameLabel] = humanName.trimmingCharacters(in: .whitespacesAndNewlines)
            updated.environment = environment
                .split(whereSeparator: { $0 == "\n" || $0 == ";" })
                .map { $0.trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
            updated.command = command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? [] : [command.trimmingCharacters(in: .whitespacesAndNewlines)]
            updated.arguments = []
            updated.autoStart = autoStart
            updated.lanAccess = lanAccess
            updated.restartPolicy.mode = restartMode
            updated.groupID = groupName
            var ports: [PortMapping] = []
            if let container = Int(containerPort.trimmingCharacters(in: .whitespaces)) {
                let host = Int(hostPort.trimmingCharacters(in: .whitespaces))
                ports = [PortMapping(hostPort: host, containerPort: container)]
            }
            updated.ports = ports
            controller.editContainer(row, updated: updated)
            if controller.operationError == nil {
                if groupName != original.groupID {
                    let target = groupName
                    let savedRow = row
                    Task { _ = await controller.setContainerGroup(savedRow, to: target) }
                }
                path.removeAll()
            }
            return
        }

        // Новое приложение: если образа нет на iPhone — сначала скачиваем его.
        if !imageAvailable {
            pendingAfterDownload = true
            pendingOpenAfterCreate = openAfterRun
            controller.downloadImage(reference: trimmedImage)
            return
        }
        pendingOpenAfterCreate = openAfterRun
        createNow(trimmedImage)
    }

    private func createNow(_ trimmedImage: String) {
        var ports: [PortMapping] = []
        if let container = Int(containerPort.trimmingCharacters(in: .whitespaces)) {
            let host = Int(hostPort.trimmingCharacters(in: .whitespaces))
            ports = [PortMapping(hostPort: host, containerPort: container)]
        }
        let dockerName = uniqueDockerName(for: trimmedImage)
        var labels: [String: String] = [:]
        let cleanHuman = humanName.trimmingCharacters(in: .whitespacesAndNewlines)
        labels[AppCatalog.humanNameLabel] = cleanHuman.isEmpty ? (look?.name ?? "") : cleanHuman
        let restartPolicy = ContainerRestartPolicy(mode: restartMode)
        let wasReady = controller.canOperate
        Haptics.success()
        controller.createContainer(
            image: trimmedImage,
            name: dockerName,
            containerPort: containerPort,
            hostPort: hostPort,
            command: command,
            environment: environment,
            ports: ports,
            lanAccess: lanAccess,
            autoStart: autoStart,
            restartPolicy: restartPolicy,
            labels: labels,
            groupID: groupName
        )
        if controller.operationError != nil { return }
        pendingAfterDownload = false
        if openAfterRun, let created = controller.localContainers.first(where: { $0.name == dockerName }) {
            if wasReady {
                // createContainer сразу запускает синхронизацию с Docker, поэтому
                // startContainer в этот момент отклоняется гейтом — запускаем,
                // как только синхронизация закончится.
                startWhenReady(localID: created.id)
            } else if let row = controller.containerRows.first(where: { $0.localID == created.id }) {
                controller.startContainer(row)
            }
        }
        path.removeAll()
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

    private func finishPending() {
        guard pendingAfterDownload else { return }
        pendingAfterDownload = false
        if controller.operationError != nil { return }
        let trimmed = image.trimmingCharacters(in: .whitespacesAndNewlines)
        createNow(trimmed)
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
                .frame(width: 18, height: 18)
                .background(SteadColors.bg3, in: Circle())
        }
        .buttonStyle(.plain)
        .popover(isPresented: $shown, arrowEdge: .top) {
            VStack(alignment: .leading, spacing: 6) {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(SteadColors.label)
                Text(text)
                    .font(.system(size: 13))
                    .foregroundStyle(SteadColors.label2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .frame(maxWidth: 300)
            .presentationCompactAdaptation(.popover)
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
        case "lan": return "Доступ из локальной сети"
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
        case "registry-token":
            return "Токен Docker Hub: Account settings → Security → New access token. Вход поднимает лимит бесплатных скачиваний. Для своего реестра — пароль или токен доступа. Токен хранится в связке ключей и больше не показывается."
        default:
            return ""
        }
    }
}
