import SwiftUI
import SteadCore
import DockerAPIKit
import OCIKit
import DockerStoreKit
import Ext4Kit

private enum PendingDelete {
    case image(ImageRow)
    case container(ContainerRow)

    var title: String {
        switch self {
        case .image: return "Удалить образ?"
        case .container: return "Удалить контейнер?"
        }
    }

    var actionTitle: String {
        switch self {
        case .image(let row): return "Удалить \(row.reference)"
        case .container(let row): return "Удалить \(row.displayName)"
        }
    }
}

struct ContentView: View {
    @EnvironmentObject private var controller: EngineController
    @State private var showLogs = false

    @State private var imageReference = ""
    @State private var containerImage = ""
    @State private var containerName = ""
    @State private var containerPort = ""
    @State private var hostPort = ""
    @State private var containerCommand = ""
    @State private var containerArguments = ""
    @State private var containerEnvironment = ""
    @State private var containerShmSizeMB = ""
    @State private var pendingDelete: PendingDelete?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    header
                    vmToggle
                    operationStatus
                    imagesCard
                    containersCard
                    bottomButtons
                }
                .padding(20)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle(SteadConfig.App.displayName)
            .sheet(isPresented: $showLogs) {
                LogsView()
                    .environmentObject(controller)
            }
            .sheet(isPresented: $controller.containerLogsVisible, onDismiss: {
                controller.stopContainerLogs()
            }) {
                ContainerLogsView()
                    .environmentObject(controller)
            }
            .confirmationDialog(
                pendingDelete?.title ?? "",
                isPresented: Binding(
                    get: { pendingDelete != nil },
                    set: { if !$0 { pendingDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let pending = pendingDelete {
                    Button(pending.actionTitle, role: .destructive) {
                        pendingDelete = nil
                        switch pending {
                        case .image(let row):
                            controller.deleteImageRow(row)
                        case .container(let row):
                            controller.deleteContainerRow(row)
                        }
                    }
                }
                Button("Отмена", role: .cancel) { pendingDelete = nil }
            }
            .onChange(of: controller.imageRows) { _, rows in
                if containerImage.isEmpty, let first = rows.first {
                    containerImage = first.reference
                }
            }
        }
    }

    private var header: some View {
        VStack(spacing: 10) {
            indicator
            Text(controller.status.title)
                .font(.title2.weight(.semibold))
                .multilineTextAlignment(.center)
            if !controller.status.detail.isEmpty {
                Text(controller.status.detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }
            if let seconds = controller.readySeconds, controller.status.isReady {
                Text(String(format: "%.1f с до готовности Docker", seconds))
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private var vmToggle: some View {
        Button {
            controller.toggleVM()
        } label: {
            Label(
                controller.vmToggleTitle,
                systemImage: controller.vmToggleTitle == "Выключить ВМ" ? "stop.fill" : "play.fill"
            )
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.borderedProminent)
        .tint(controller.vmToggleTitle == "Выключить ВМ" ? .orange : .green)
        .disabled(!controller.canToggleVM)
    }

    private var indicator: some View {
        ZStack {
            Circle()
                .stroke(indicatorColor.opacity(0.25), lineWidth: 14)
                .frame(width: 132, height: 132)
            Circle()
                .fill(indicatorColor)
                .frame(width: 72, height: 72)
            if controller.status.isBusy || controller.operationBusy || controller.dockerSyncing {
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(.black)
            }
        }
        .animation(.easeInOut(duration: 0.25), value: controller.status.indicator)
    }

    private var indicatorColor: Color {
        switch controller.status.indicator {
        case .idle: return .gray
        case .busy: return .orange
        case .ready: return .green
        case .failed: return .red
        }
    }

    @ViewBuilder
    private var operationStatus: some View {
        if controller.operationBusy || controller.dockerSyncing {
            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    ProgressView()
                    Text(controller.operationStage.isEmpty ? "работаю…" : controller.operationStage)
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
                if let progress = controller.pullProgress {
                    ProgressView(value: min(max(progress.fraction, 0), 1))
                        .tint(.orange)
                    Text(pullProgressText(progress))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
        }
        if let error = controller.operationError {
            HStack(alignment: .top, spacing: 8) {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
                Spacer()
                Button("Скрыть") { controller.clearOperationError() }
                    .font(.caption)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 14))
        }
    }

    private func pullProgressText(_ progress: DockerPullProgress) -> String {
        var parts: [String] = []
        if !progress.statusText.isEmpty { parts.append(progress.statusText) }
        if progress.totalBytes > 0 {
            let done = ByteCountFormatter.string(fromByteCount: progress.downloadedBytes, countStyle: .file)
            let total = ByteCountFormatter.string(fromByteCount: progress.totalBytes, countStyle: .file)
            parts.append("\(done) / \(total) (\(Int(progress.fraction * 100))%)")
        }
        if progress.layersDone > 0 {
            parts.append("слоёв готово: \(progress.layersDone)")
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Образы

    private var imagesCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader(
                title: "Образы",
                subtitle: "на iPhone: \(controller.localImages.count) · в Docker: \(controller.dockerImagesKnown ? "\(controller.dockerImages.count)" : "—")",
                color: imageSectionColor
            )

            HStack(spacing: 8) {
                TextField("Имя образа, например nginx:alpine", text: $imageReference)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                    .disabled(!controller.canLocalOperate)
                    .onSubmit {
                        controller.downloadImage(reference: imageReference)
                    }
                Button("Скачать") {
                    controller.downloadImage(reference: imageReference)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!controller.canLocalOperate || imageReference.trimmingCharacters(in: .whitespaces).isEmpty)
            }
            Text("Скачивание идёт напрямую из реестра на iPhone (OCI, несколькими соединениями параллельно) и не требует Docker. При выключенной ВМ образ сразу раскладывается в containerd на images.img — после включения ВМ Docker увидит его сразу.")
                .font(.caption2)
                .foregroundStyle(.secondary)

            let rows = controller.imageRows
            if rows.isEmpty {
                Text("(образов нет)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(rows) { row in
                        HStack(alignment: .top, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.reference)
                                    .font(.callout.monospaced())
                                    .multilineTextAlignment(.leading)
                                Text(imageRowLine(row))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button("В контейнер") {
                                containerImage = row.reference
                            }
                            .font(.caption)
                            .buttonStyle(.bordered)
                            .disabled(!controller.canLocalOperate)
                            Button(role: .destructive) {
                                pendingDelete = .image(row)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.bordered)
                            .disabled(!controller.canLocalOperate || (!row.inStore && !row.inDocker))
                        }
                    }
                }
            }
        }
        .cardStyle()
    }

    private var imageSectionColor: Color {
        if !controller.localImages.isEmpty || !controller.dockerImages.isEmpty { return .green }
        return controller.dockerImagesKnown ? .blue : .gray
    }

    private func imageRowLine(_ row: ImageRow) -> String {
        var parts = [row.presence]
        if row.sizeBytes > 0 {
            parts.append(ByteCountFormatter.string(fromByteCount: row.sizeBytes, countStyle: .file))
        }
        if !row.digest.isEmpty {
            let short = row.digest.replacingOccurrences(of: "sha256:", with: "").prefix(12)
            parts.append(String(short))
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Контейнеры

    private var containersCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader(
                title: "Контейнеры",
                subtitle: "на iPhone: \(controller.localContainers.count) · в Docker: \(controller.dockerContainersKnown ? "\(controller.dockerContainers.count)" : "—")",
                color: containerSectionColor
            )

            TextField("Образ для контейнера", text: $containerImage)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
                .disabled(!controller.canLocalOperate)
            TextField("Имя контейнера (необязательно)", text: $containerName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
                .disabled(!controller.canLocalOperate)
            HStack(spacing: 8) {
                TextField("Порт контейнера, 80", text: $containerPort)
                    .keyboardType(.numberPad)
                    .textFieldStyle(.roundedBorder)
                    .disabled(!controller.canLocalOperate)
                Text("→")
                    .foregroundStyle(.secondary)
                TextField("Порт телефона, 8080", text: $hostPort)
                    .keyboardType(.numberPad)
                    .textFieldStyle(.roundedBorder)
                    .disabled(!controller.canLocalOperate)
            }
            TextField("Команда (необязательно), например httpd", text: $containerCommand)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
                .disabled(!controller.canLocalOperate)
            TextField("Кастомные аргументы (необязательно), например -f -p 80", text: $containerArguments)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
                .disabled(!controller.canLocalOperate)
            TextField("Размер /dev/shm, МБ (необязательно), например 512", text: $containerShmSizeMB)
                .keyboardType(.numberPad)
                .textFieldStyle(.roundedBorder)
                .disabled(!controller.canLocalOperate)
            TextField(
                "Переменные окружения (необязательно), по одной в строке: KEY=value",
                text: $containerEnvironment,
                axis: .vertical
            )
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .lineLimit(2...4)
            .textFieldStyle(.roundedBorder)
            .disabled(!controller.canLocalOperate)

            Button {
                controller.createContainer(
                    image: containerImage,
                    name: containerName,
                    containerPort: containerPort,
                    hostPort: hostPort,
                    command: containerCommand,
                    arguments: containerArguments,
                    environment: containerEnvironment,
                    shmSizeMB: containerShmSizeMB
                )
            } label: {
                Label("Создать контейнер", systemImage: "plus.circle.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!controller.canLocalOperate || containerImage.trimmingCharacters(in: .whitespaces).isEmpty)

            Text("Создание работает при выключенной ВМ: контейнер сохраняется на iPhone, при включении ВМ создаётся в Docker и остаётся остановленным — запустите его кнопкой ▶. Кнопка ▶ у выключенной ВМ сначала включает её; остановка последнего запущенного контейнера выключает ВМ. Порт телефона откроется на 0.0.0.0 — http://<IP-телефона>:<порт>. Если приложение внутри слушает TLS (например, kasmweb/doom 1.18+) — открывайте https://<IP-телефона>:<порт>; на http браузер будет ждать ответа до таймаута.")
                .font(.caption2)
                .foregroundStyle(.secondary)

            let rows = controller.containerRows
            if rows.isEmpty {
                Text("(контейнеров нет)")
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    ForEach(rows) { row in
                        HStack(alignment: .top, spacing: 8) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.displayName)
                                    .font(.callout.monospaced())
                                Text(containerRowLine(row))
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(.secondary)
                                    .multilineTextAlignment(.leading)
                                if let error = row.error, !error.isEmpty {
                                    Text(error)
                                        .font(.caption2)
                                        .foregroundStyle(.red)
                                        .multilineTextAlignment(.leading)
                                        .lineLimit(4)
                                }
                            }
                            Spacer()
                            Button {
                                controller.startContainer(row)
                            } label: {
                                Image(systemName: "play.fill")
                            }
                            .buttonStyle(.bordered)
                            .tint(.green)
                            .disabled(!controller.canStartContainer(row))
                            .accessibilityLabel("Запустить контейнер \(row.displayName)")
                            Button {
                                controller.stopContainer(row)
                            } label: {
                                Image(systemName: "stop.fill")
                            }
                            .buttonStyle(.bordered)
                            .tint(.orange)
                            .disabled(!controller.canStopContainer(row))
                            .accessibilityLabel("Остановить контейнер \(row.displayName)")
                            Button {
                                controller.showContainerLogs(row)
                            } label: {
                                Image(systemName: "doc.text")
                            }
                            .buttonStyle(.bordered)
                            .disabled(!controller.canLocalOperate)
                            Button(role: .destructive) {
                                pendingDelete = .container(row)
                            } label: {
                                Image(systemName: "trash")
                            }
                            .buttonStyle(.bordered)
                            .disabled(!controller.canLocalOperate)
                        }
                    }
                }
            }
        }
        .cardStyle()
    }

    private var containerSectionColor: Color {
        if !controller.localContainers.isEmpty || !controller.dockerContainers.isEmpty { return .green }
        return controller.dockerContainersKnown ? .blue : .gray
    }

    private func containerRowLine(_ row: ContainerRow) -> String {
        if row.details.isEmpty { return row.stateLabel }
        return "\(row.stateLabel) · \(row.details)"
    }

    // MARK: - Низ экрана

    private var bottomButtons: some View {
        VStack(spacing: 12) {
            Button {
                controller.refreshDocker(reason: "по кнопке")
            } label: {
                Label("Обновить списки", systemImage: "arrow.clockwise")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(!controller.canOperate)

            Button {
                showLogs = true
            } label: {
                Label("Логи", systemImage: "doc.text.magnifyingglass")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
        }
    }

    private func sectionHeader(title: String, subtitle: String, color: Color) -> some View {
        HStack(spacing: 10) {
            Circle()
                .fill(color)
                .frame(width: 12, height: 12)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.headline)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
    }
}

private extension View {
    func cardStyle() -> some View {
        self
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }
}

/// Лог контейнера из Docker: stdout+stderr приложения внутри контейнера.
/// Пока лист открыт, контроллер раз в секунду перечитывает хвост лога.
struct ContainerLogsView: View {
    @EnvironmentObject private var controller: EngineController

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("обновляется автоматически каждую секунду")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        if controller.containerLogsLoading {
                            ProgressView("Читаю лог контейнера…")
                                .padding(.vertical, 20)
                        }
                        if let error = controller.containerLogsError {
                            Text(error)
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                        if !controller.containerLogsLoading || !controller.containerLogsText.isEmpty {
                            Text(controller.containerLogsText)
                                .font(.caption.monospaced())
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Color.clear
                                .frame(height: 1)
                                .id("container-log-bottom")
                        }
                    }
                    .padding(14)
                }
                .onChange(of: controller.containerLogsText) { _, _ in
                    guard controller.containerLogsVisible else { return }
                    withAnimation(.easeOut(duration: 0.15)) {
                        proxy.scrollTo("container-log-bottom", anchor: .bottom)
                    }
                }
            }
            .navigationTitle(controller.containerLogsTitle)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { controller.containerLogsVisible = false }
                }
            }
        }
    }
}
