import SwiftUI
import SteadCore

struct ContentView: View {
    @EnvironmentObject private var controller: EngineController
    @State private var showLogs = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    indicator
                    VStack(spacing: 8) {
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

                    imagesCard

                    VStack(spacing: 12) {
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
                            Label("Сбросить золотой снапшот", systemImage: "arrow.counterclockwise")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(controller.busy || controller.imageTestBusy)
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("Stead")
            .sheet(isPresented: $showLogs) {
                LogsView()
                    .environmentObject(controller)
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

    /// Новый индикатор проверки образа на ext4: цвет и подпись отражают
    /// реальный ответ `docker image list` и этап установки.
    private var imagesCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Circle()
                    .fill(imagesIndicatorColor)
                    .frame(width: 14, height: 14)
                VStack(alignment: .leading, spacing: 2) {
                    Text(imagesTitle)
                        .font(.subheadline.weight(.semibold))
                        .multilineTextAlignment(.leading)
                    Text("docker image list")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            if controller.dockerImagesKnown {
                if controller.dockerImages.isEmpty {
                    Text("(пусто — образов нет)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(controller.dockerImages.enumerated()), id: \.offset) { _, image in
                            Text(imageRow(image))
                                .font(.caption.monospaced())
                                .foregroundStyle(.primary)
                                .multilineTextAlignment(.leading)
                        }
                    }
                }
            }

            if controller.imageTestBusy && !controller.imageTestStage.isEmpty {
                Text(controller.imageTestStage)
                    .font(.caption)
                    .foregroundStyle(.orange)
            }
            if let error = controller.imageTestError {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Button {
                controller.installTestImage()
            } label: {
                Label(
                    controller.imageTestBusy ? "Идёт проверка образа…" : "Проверить: образ в ext4",
                    systemImage: "shippingbox"
                )
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!controller.canInstallTestImage)
        }
        .padding(14)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
    }

    private var imagesIndicatorColor: Color {
        if controller.imageTestBusy { return .orange }
        if controller.imageTestError != nil { return .red }
        if !controller.dockerImagesKnown { return .gray }
        return controller.dockerImages.isEmpty ? .blue : .green
    }

    private var imagesTitle: String {
        if controller.imageTestBusy {
            return "проверка образа: \(controller.imageTestStage.isEmpty ? "работаю" : controller.imageTestStage)"
        }
        if let error = controller.imageTestError {
            return "проверка не удалась: \(error)"
        }
        if !controller.dockerImagesKnown {
            return "жду Docker для docker image list"
        }
        if controller.dockerImages.isEmpty {
            return "docker image list: пусто (голый ext4)"
        }
        return "docker image list: образов \(controller.dockerImages.count)"
    }

    private func imageRow(_ image: DockerImage) -> String {
        let shortId = String(image.id.replacingOccurrences(of: "sha256:", with: "").prefix(12))
        let size = ByteCountFormatter.string(fromByteCount: image.sizeBytes, countStyle: .file)
        return "\(image.displayName)  \(shortId)  \(size)"
    }
}
