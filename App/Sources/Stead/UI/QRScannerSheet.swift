import SwiftUI
import UIKit
@preconcurrency import AVFoundation
import SteadCore

// Экран «Сканировать QR» (макет `s-scan`): камера нативно (AVFoundation),
// рамка наведения и карточка «Найдено» с кнопкой «Добавить приложение».
// Если камера недоступна или доступ запрещён — ручной ввод текста рецепта
// и кнопка «Открыть Настройки».

struct QRScannerSheet: View {
    @EnvironmentObject private var controller: EngineController
    @Environment(\.dismiss) private var dismiss
    let onScanned: (String) -> Void

    private enum Access { case checking, granted, denied, unavailable }

    @State private var access: Access = .checking
    @State private var found: FoundRecipe?
    @State private var errorText: String?
    @State private var manualText = ""
    @State private var added = false

    private struct FoundRecipe: Equatable {
        let text: String
        let name: String
        let image: String
        let port: String?
        let count: Int
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    if let found {
                        foundCard(found)
                    } else {
                        scannerArea
                    }
                    if let errorText, !errorText.isEmpty {
                        Text(loc(errorText))
                            .font(SteadFont.caption)
                            .foregroundStyle(SteadColors.red)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    manualArea
                }
                .padding(.horizontal, SteadMetrics.screenPadding)
                .padding(.bottom, 28)
            }
            .scrollIndicators(.hidden)
            .background(SteadColors.bg.ignoresSafeArea())
            .navigationTitle("Сканировать QR")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: Glyph.x.systemName)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(SteadColors.label2)
                    }
                    .accessibilityLabel("Закрыть")
                }
            }
            .task { await prepareCamera() }
        }
        .presentationDragIndicator(.visible)
    }

    private var scannerArea: some View {
        VStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(Color.black)
                Group {
                    switch access {
                    case .granted:
                        QRCameraView { code in
                            handle(code: code)
                        }
                    case .checking:
                        ProgressView()
                            .tint(.white)
                    case .denied, .unavailable:
                        VStack(spacing: 10) {
                            Image(systemName: "qrcode.viewfinder")
                                .font(.system(size: 42, weight: .regular))
                                .foregroundStyle(Color.white.opacity(0.35))
                            Text(access == .denied
                                 ? "Доступ к камере запрещён. Разрешите его в Настройках, чтобы сканировать QR-коды."
                                 : "Камера недоступна. Вставьте текст рецепта вручную.")
                                .font(.system(size: 13))
                                .foregroundStyle(Color.white.opacity(0.7))
                                .multilineTextAlignment(.center)
                                .padding(.horizontal, 24)
                            if access == .denied {
                                Button("Открыть Настройки") {
                                    if let url = URL(string: UIApplication.openSettingsURLString) {
                                        UIApplication.shared.open(url)
                                    }
                                }
                                .buttonStyle(SecondaryButtonStyle())
                                .padding(.horizontal, 36)
                            }
                        }
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 22, style: .continuous))

                if access == .granted {
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.9), lineWidth: 2)
                        .frame(width: 210, height: 210)
                        .shadow(color: .black.opacity(0.4), radius: 8)
                }
            }
            .frame(height: 300)
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.1), lineWidth: 0.5)
            )

            if access == .granted {
                Text("Держите код в рамке — приложение появится само")
                    .font(.system(size: 13))
                    .foregroundStyle(SteadColors.label2)
                    .multilineTextAlignment(.center)
            }
        }
    }

    private func foundCard(_ recipe: FoundRecipe) -> some View {
        HStack(spacing: 12) {
            GlyphTile(glyph: AppCatalog.glyph(for: recipe.image), tint: AppCatalog.tint(for: recipe.image), image: recipe.image)
            VStack(alignment: .leading, spacing: 3) {
                Text("Найдено: \(recipe.name)")
                    .font(.system(size: 15.5, weight: .semibold))
                    .foregroundStyle(SteadColors.label)
                    .lineLimit(2)
                Text(recipeSubtitle(recipe))
                    .font(.system(size: 13))
                    .foregroundStyle(SteadColors.label2)
                    .lineLimit(2)
            }
            Spacer(minLength: 8)
            Button(added ? "Добавлено" : "Добавить") {
                guard !added else { return }
                added = true
                Haptics.success()
                onScanned(recipe.text)
                dismiss()
            }
            .buttonStyle(SoftSmallButtonStyle())
            .disabled(added)
        }
        .padding(14)
        .steadCard()
        .padding(.top, 4)
    }

    private func recipeSubtitle(_ recipe: FoundRecipe) -> String {
        var parts = [recipe.image]
        if let port = recipe.port { parts.append("порт \(port)") }
        if recipe.count > 1 { parts.append("приложений: \(recipe.count)") }
        return parts.joined(separator: " · ")
    }

    private var manualArea: some View {
        VStack(alignment: .leading, spacing: 8) {
            if found == nil {
                TextField("Вставить текст рецепта", text: $manualText, axis: .vertical)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .lineLimit(2...5)
                    .steadField()
                Button("Проверить") {
                    let text = manualText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !text.isEmpty else { return }
                    handle(code: text)
                }
                .buttonStyle(SecondaryButtonStyle())
                .disabled(manualText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            } else {
                Button("Сканировать ещё") {
                    found = nil
                    errorText = nil
                    added = false
                    manualText = ""
                }
                .buttonStyle(SecondaryButtonStyle())
            }
        }
        .padding(.top, 4)
    }

    private func prepareCamera() async {
        guard Bundle.main.object(forInfoDictionaryKey: "NSCameraUsageDescription") != nil else {
            access = .unavailable
            return
        }
        guard AVCaptureDevice.default(for: .video) != nil else {
            access = .unavailable
            return
        }
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            access = .granted
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            access = granted ? .granted : .denied
        default:
            access = .denied
        }
    }

    private func handle(code raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let recipe = try ContainerRecipe.parse(from: text)
            guard let first = recipe.containers.first else {
                errorText = "В коде нет ни одного приложения"
                return
            }
            let port: String? = first.ports.first.map { mapping in
                let host = mapping.hostPort.map(String.init) ?? "—"
                return "\(host) → \(mapping.containerPort)"
            }
            let name = first.labels[AppCatalog.humanNameLabel].flatMap { $0.isEmpty ? nil : $0 }
                ?? (first.name.isEmpty ? AppCatalog.displayName(name: "", image: first.image, labels: first.labels) : first.name)
            errorText = nil
            Haptics.success()
            found = FoundRecipe(
                text: text,
                name: name,
                image: first.image,
                port: port,
                count: recipe.containers.count
            )
        } catch {
            errorText = (error as? RecipeParseError)?.description ?? "Это не рецепт Stead"
        }
    }
}

/// Живое превью камеры с распознаванием QR (AVCaptureMetadataOutput).
struct QRCameraView: UIViewRepresentable {
    let onCode: (String) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onCode: onCode)
    }

    @MainActor
    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        context.coordinator.start(in: view)
        return view
    }

    @MainActor
    func updateUIView(_ uiView: PreviewView, context: Context) {}

    static func dismantleUIView(_ uiView: PreviewView, coordinator: Coordinator) {
        coordinator.stop()
    }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

        var previewLayer: AVCaptureVideoPreviewLayer {
            layer as! AVCaptureVideoPreviewLayer
        }
    }

    final class Coordinator: NSObject, AVCaptureMetadataOutputObjectsDelegate, @unchecked Sendable {
        private let session = AVCaptureSession()
        private let queue = DispatchQueue(label: "dev.stead.qr.session")
        private let onCode: (String) -> Void
        private var received = false

        init(onCode: @escaping (String) -> Void) {
            self.onCode = onCode
        }

        @MainActor
        func start(in view: PreviewView) {
            guard let device = AVCaptureDevice.default(for: .video),
                  let input = try? AVCaptureDeviceInput(device: device),
                  session.canAddInput(input) else { return }
            session.beginConfiguration()
            session.addInput(input)
            let output = AVCaptureMetadataOutput()
            if session.canAddOutput(output) {
                session.addOutput(output)
                output.setMetadataObjectsDelegate(self, queue: .main)
                if output.availableMetadataObjectTypes.contains(.qr) {
                    output.metadataObjectTypes = [.qr]
                }
            }
            session.commitConfiguration()
            view.previewLayer.session = session
            view.previewLayer.videoGravity = .resizeAspectFill
            queue.async { [weak self] in
                guard let self, !self.session.isRunning else { return }
                self.session.startRunning()
            }
        }

        func stop() {
            queue.async { [weak self] in
                guard let self, self.session.isRunning else { return }
                self.session.stopRunning()
            }
        }

        nonisolated func metadataOutput(
            _ output: AVCaptureMetadataOutput,
            didOutput metadataObjects: [AVMetadataObject],
            from connection: AVCaptureConnection
        ) {
            guard !received else { return }
            guard let object = metadataObjects.first as? AVMetadataMachineReadableCodeObject,
                  object.type == .qr,
                  let value = object.stringValue else { return }
            received = true
            let handler = onCode
            Task { @MainActor in
                handler(value)
            }
        }
    }
}
