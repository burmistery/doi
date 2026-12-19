import SwiftUI
import SteadCore

// Сборка образа из Dockerfile (макет `s-build`): имя образа, текст Dockerfile,
// журнал сборки и переход к созданию приложения из готового образа.
// В v1 экран не подключён к интерфейсу (решение владельца: сборка из
// Dockerfile — в v2), файл оставлен под v2.

struct BuildImageScreen: View {
    @EnvironmentObject private var controller: EngineController
    @Binding var path: [AppRoute]

    @State private var tag = ""
    @State private var dockerfile = "FROM alpine:3.20\nRUN apk add --no-cache python3\nWORKDIR /app\nEXPOSE 8000\nCMD [\"sh\"]\n"
    @State private var localError: String?
    @State private var builtTag: String?
    @FocusState private var editorFocused: Bool

    var body: some View {
        ScrollView {
            VStack(spacing: 0) {
                PlainSectionLabel(text: "Название образа")
                TextField("myapp:latest", text: $tag)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .steadField()
                    .disabled(controller.imageBuildActive)

                PlainSectionLabel(text: "Dockerfile")
                TextEditor(text: $dockerfile)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(SteadColors.label)
                    .scrollContentBackground(.hidden)
                    .background(Color(hex: 0x0c0c10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .frame(minHeight: 190)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5)
                    )
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .disabled(controller.imageBuildActive)

                if let text = localError ?? controller.imageBuildError, !text.isEmpty {
                    Text(text)
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 12)
                }

                if controller.imageBuildActive {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Собираю образ…")
                            .font(SteadFont.caption)
                            .foregroundStyle(SteadColors.label2)
                        Spacer()
                    }
                    .padding(.top, 12)
                }

                Button {
                    startBuild()
                } label: {
                    HStack(spacing: 8) {
                        if controller.imageBuildActive { ProgressView().controlSize(.small) }
                        Text("Собрать")
                    }
                }
                .buttonStyle(PrimaryButtonStyle(tint: canBuild ? SteadColors.blue : SteadColors.bg4))
                .disabled(!canBuild)
                .padding(.top, 16)

                if let builtTag, !controller.imageBuildActive, controller.imageBuildResultID != nil {
                    Button("Создать приложение из образа") {
                        path.append(.create(image: builtTag, name: ""))
                    }
                    .buttonStyle(SecondaryButtonStyle())
                    .padding(.top, 10)
                }

                if !controller.imageBuildLog.isEmpty {
                    PlainSectionLabel(text: "Журнал сборки")
                    Text(controller.imageBuildLog)
                        .font(SteadFont.monoSmall)
                        .foregroundStyle(controller.imageBuildResultID != nil ? SteadColors.label : SteadColors.label2)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                        .background(Color(hex: 0x0c0c10), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                }
            }
            .padding(.horizontal, SteadMetrics.screenPadding)
            .padding(.bottom, 128)
        }
        .scrollIndicators(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("Новый образ")
        .navigationBarTitleDisplayMode(.inline)
        .onDisappear {
            if !controller.imageBuildActive {
                controller.clearOperationError()
            }
        }
    }

    private var canBuild: Bool {
        !controller.imageBuildActive
            && controller.canOperate
            && !tag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !dockerfile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private func startBuild() {
        localError = nil
        let cleanTag = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleanTag.contains(":") || !cleanTag.isEmpty else { return }
        let files: [String: Data] = ["Dockerfile": Data(dockerfile.utf8)]
        builtTag = cleanTag.contains(":") ? cleanTag : "\(cleanTag):latest"
        Task {
            let error = await controller.buildImage(files: files, tags: [builtTag ?? cleanTag])
            if let error, !error.isEmpty {
                localError = error
            }
        }
    }
}
