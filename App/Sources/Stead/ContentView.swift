import SwiftUI
import SteadCore

struct ContentView: View {
    @EnvironmentObject private var controller: EngineController
    @State private var showLogs = false

    @State private var imageReference = ""
    @State private var containerImage = ""
    @State private var containerName = ""
    @State private var containerPort = ""
    @State private var hostPort = ""
    @State private var containerCommand = ""
    @State private var pendingImageDelete: DockerImage?
    @State private var pendingContainerDelete: DockerContainer?

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 20) {
                    header
                    operationStatus
                    imagesCard
                    containersCard
                    bottomButtons
                }
                .padding(20)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Stead")
            .sheet(isPresented: $showLogs) {
                LogsView()
                    .environmentObject(controller)
            }
            .confirmationDialog(
                "Удалить образ?",
                isPresented: Binding(
                    get: { pendingImageDelete != nil },
                    set: { if !$0 { pendingImageDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let image = pendingImageDelete {
                    Button("Удалить \(image.displayName)", role: .destructive) {
                        pendingImageDelete = nil
                        controller.deleteImage(id: image.id, displayName: image.displayName)
                    }
                }
                Button("Отмена", role: .cancel) { pendingImageDelete = nil }
            }
            .confirmationDialog(
                "Удалить контейнер?",
                isPresented: Binding(
                    get: { pendingContainerDelete != nil },
                    set: { if !$0 { pendingContainerDelete = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let container = pendingContainerDelete {
                    Button("Удалить \(container.displayName)", role: .destructive) {
                        pendingContainerDelete = nil
                        controller.deleteContainer(id: container.id, displayName: container.displayName)
                    }
                }
                Button("Отмена", role: .cancel) { pendingContainerDelete = nil }
            }
            .onChange(of: controller.dockerImages) { _, images in
                if containerImage.isEmpty, let first = images.first {
                    containerImage = first.displayName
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

    private var indicator: some View {
        ZStack {
            Circle()
                .stroke(indicatorColor.opacity(0.25), lineWidth: 14)
                .frame(width: 132, height: 132)
            Circle()
                .fill(indicatorColor)
                .frame(width: 72, height: 72)
            if controller.status.isBusy {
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
        if controller.operationBusy || controller.preparingReset {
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
                        .lineLimit(2)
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
                subtitle: controller.dockerImagesKnown
                    ? "в Docker: \(controller.dockerImages.count)"
                    : "жду ответа Docker API",
                color: !controller.dockerImagesKnown ? .gray : (controller.dockerImages.isEmpty ? .blue : .green)
            )

            HStack(spacing: 8) {
                TextField("Имя образа, например nginx:alpine", text: $imageReference)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .textFieldStyle(.roundedBorder)
                    .disabled(!controller.canOperate)
                    .onSubmit {
                        controller.downloadImage(reference: imageReference)
                    }
                Button("Скачать") {
                    controller.downloadImage(reference: imageReference)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!controller.canOperate || imageReference.trimmingCharacters(in: .whitespaces).isEmpty)
            }

            if controller.dockerImagesKnown {
                if controller.dockerImages.isEmpty {
                    Text("(образов нет)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(controller.dockerImages, id: \.id) { image in
                            HStack(alignment: .top, spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(image.displayName)
                                        .font(.callout.monospaced())
                                        .multilineTextAlignment(.leading)
                                    Text(imageRow(image))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("В контейнер") {
                                    containerImage = image.displayName
                                }
                                .font(.caption)
                                .buttonStyle(.bordered)
                                .disabled(!controller.canOperate)
                                Button(role: .destructive) {
                                    pendingImageDelete = image
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.bordered)
                                .disabled(!controller.canOperate)
                            }
                        }
                    }
                }
            }
        }
        .cardStyle()
    }

    private func imageRow(_ image: DockerImage) -> String {
        let shortId = String(image.id.replacingOccurrences(of: "sha256:", with: "").prefix(12))
        let size = ByteCountFormatter.string(fromByteCount: image.sizeBytes, countStyle: .file)
        return "\(shortId) · \(size)"
    }

    // MARK: - Контейнеры

    private var containersCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionHeader(
                title: "Контейнеры",
                subtitle: controller.dockerContainersKnown
                    ? "в Docker: \(controller.dockerContainers.count)"
                    : "жду ответа Docker API",
                color: !controller.dockerContainersKnown
                    ? .gray
                    : (controller.dockerContainers.isEmpty ? .blue : .green)
            )

            TextField("Образ для контейнера", text: $containerImage)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
                .disabled(!controller.canOperate)
            TextField("Имя контейнера (необязательно)", text: $containerName)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
                .disabled(!controller.canOperate)
            HStack(spacing: 8) {
                TextField("Порт контейнера, 80", text: $containerPort)
                    .keyboardType(.numberPad)
                    .textFieldStyle(.roundedBorder)
                    .disabled(!controller.canOperate)
                Text("→")
                    .foregroundStyle(.secondary)
                TextField("Порт телефона, 8080", text: $hostPort)
                    .keyboardType(.numberPad)
                    .textFieldStyle(.roundedBorder)
                    .disabled(!controller.canOperate)
            }
            TextField("Команда (необязательно), например httpd -f -p 80", text: $containerCommand)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .textFieldStyle(.roundedBorder)
                .disabled(!controller.canOperate)

            Button {
                controller.createAndRunContainer(
                    image: containerImage,
                    name: containerName,
                    containerPort: containerPort,
                    hostPort: hostPort,
                    command: containerCommand
                )
            } label: {
                Label("Создать и запустить", systemImage: "play.circle.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!controller.canOperate || containerImage.trimmingCharacters(in: .whitespaces).isEmpty)

            Text("Порт телефона откроется на 0.0.0.0 — контейнер доступен по адресу http://<IP-телефона>:<порт>. Пусто — без проброса порта.")
                .font(.caption2)
                .foregroundStyle(.secondary)

            if controller.dockerContainersKnown {
                if controller.dockerContainers.isEmpty {
                    Text("(контейнеров нет)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(controller.dockerContainers, id: \.id) { container in
                            HStack(alignment: .top, spacing: 8) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(container.displayName)
                                        .font(.callout.monospaced())
                                    Text(containerRow(container))
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(.secondary)
                                        .multilineTextAlignment(.leading)
                                }
                                Spacer()
                                Button(role: .destructive) {
                                    pendingContainerDelete = container
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.bordered)
                                .disabled(!controller.canOperate)
                            }
                        }
                    }
                }
            }
        }
        .cardStyle()
    }

    private func containerRow(_ container: DockerContainer) -> String {
        var parts = [container.state, container.image]
        if !container.portSummary.isEmpty { parts.append("порты \(container.portSummary)") }
        if !container.status.isEmpty { parts.append(container.status) }
        return parts.joined(separator: " · ")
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

            Button(role: .destructive) {
                controller.resetGolden()
            } label: {
                Label(
                    controller.preparingReset ? "Готовлю сброс…" : "Сбросить золотой снапшот",
                    systemImage: "arrow.counterclockwise"
                )
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(controller.busy || controller.preparingReset || controller.operationBusy)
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
