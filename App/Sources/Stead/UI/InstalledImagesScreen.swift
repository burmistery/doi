import SwiftUI
import SteadCore

// «Установленные образы» (перенесено из Библиотеки в Профиль → Хранилище):
// список скачанных образов, свайп влево — удалить, кнопка «Создать приложение».
struct InstalledImagesScreen: View {
    @EnvironmentObject private var controller: EngineController
    @Binding var path: [AppRoute]

    @State private var pendingDelete: ImageRow?
    @State private var confirmPrune = false
    @State private var actionError: String?
    @State private var actionNote: String?
    @State private var busyLocal = false

    private var installed: [ImageRow] {
        controller.imageRows.filter { $0.inStore || $0.inDocker }
    }

    private var installedBytes: Int64 {
        installed.reduce(0) { $0 + max(0, $1.sizeBytes) }
    }

    private var busy: Bool {
        controller.operationBusy || busyLocal
    }

    var body: some View {
        List {
            if let actionError, !actionError.isEmpty {
                Text(actionError)
                    .font(SteadFont.caption)
                    .foregroundStyle(SteadColors.red)
                    .textSelection(.enabled)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4))
            }
            if let actionNote, !actionNote.isEmpty {
                InfoNote(text: actionNote)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            }
            if installed.isEmpty {
                Text("На iPhone пока нет скачанных образов")
                    .font(SteadFont.sub)
                    .foregroundStyle(SteadColors.label2)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
                    .listRowBackground(Color.clear)
            } else {
                ForEach(installed) { row in
                    installedRow(row)
                        .listRowBackground(Color.clear)
                        .listRowSeparator(.hidden)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                pendingDelete = row
                            } label: {
                                Label("Удалить", systemImage: Glyph.trash.systemName)
                            }
                            .disabled(!controller.canLocalOperate || controller.operationBusy)
                        }
                }
                Button {
                    confirmPrune = true
                } label: {
                    HStack(spacing: 12) {
                        GlyphTile(glyph: .trash, tint: .red, size: .sm)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Очистить неиспользуемые")
                                .font(.system(size: 15, weight: .medium))
                                .foregroundStyle(SteadColors.label)
                            if controller.lastPrunedBytes > 0 {
                                Text("освобождено \(SteadFormat.bytes(controller.lastPrunedBytes))")
                                    .font(.system(size: 12.5))
                                    .foregroundStyle(SteadColors.label2)
                            }
                        }
                        Spacer(minLength: 8)
                        if busy { ProgressView().controlSize(.small) }
                    }
                    .padding(.horizontal, 14)
                    .padding(.vertical, 12)
                    .steadCard()
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(busy)
                .listRowBackground(Color.clear)
                .listRowSeparator(.hidden)
                .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            }
        }
        .listStyle(.plain)
        .scrollContentBackground(.hidden)
        .scrollIndicators(.hidden)
        .safeAreaPadding(.bottom, 112)
        .navigationTitle("Установленные образы")
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog(
            "Удалить образ?",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { row in
            Button("Удалить", role: .destructive) {
                pendingDelete = nil
                Task { await delete(row) }
            }
            Button("Отмена", role: .cancel) { pendingDelete = nil }
        } message: { _ in
            Text("Приложения, созданные из образа, останутся. Образ можно скачать заново.")
        }
        .confirmationDialog("Очистить неиспользуемые образы?", isPresented: $confirmPrune, titleVisibility: .visible) {
            Button("Очистить", role: .destructive) {
                Task { await pruneUnused() }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Образы, на которых основаны приложения, останутся.")
        }
    }

    private func installedRow(_ row: ImageRow) -> some View {
        HStack(spacing: 12) {
            Button {
                path.append(.imageDetail(row.reference))
            } label: {
                HStack(spacing: 12) {
                    GlyphTile(glyph: AppCatalog.glyph(for: row.reference), tint: AppCatalog.tint(for: row.reference), image: row.reference)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(row.reference)
                            .font(.system(size: 14, weight: .semibold, design: .monospaced))
                            .foregroundStyle(SteadColors.label)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                        Text("Установлен · \(SteadFormat.bytes(row.sizeBytes))")
                            .font(.system(size: 12.5))
                            .foregroundStyle(SteadColors.label2)
                    }
                    Spacer(minLength: 0)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button("Создать приложение") {
                path.append(.create(image: row.reference, name: ""))
            }
            .buttonStyle(SoftSmallButtonStyle())
            .disabled(!controller.canLocalOperate || controller.operationBusy)
            .fixedSize()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .steadCard()
    }

    private func delete(_ row: ImageRow) async {
        actionError = nil
        actionNote = nil
        if let error = await controller.removeImage(reference: row.reference), !error.isEmpty {
            actionError = error
        }
    }

    private func pruneUnused() async {
        actionError = nil
        actionNote = nil
        busyLocal = true
        defer { busyLocal = false }

        let usedImages = controller.containerRows.map(\.image).filter { !$0.isEmpty }
            + controller.localContainers.map(\.imageReference)
        let unused = installed.filter { row in
            !usedImages.contains { ImageNameMatch.same($0, row.reference) }
        }
        var removed = 0
        var freed: Int64 = 0
        for row in unused {
            if let error = await controller.removeImage(reference: row.reference), !error.isEmpty {
                actionError = error
            } else {
                removed += 1
                freed += max(0, row.sizeBytes)
            }
        }
        if controller.canOperate {
            if let error = await controller.pruneImages(), !error.isEmpty, actionError == nil {
                actionError = error
            }
            freed += controller.lastPrunedBytes
        }
        if actionError == nil {
            actionNote = removed == 0 && freed == 0
                ? "Нечего очищать: все образы используются приложениями"
                : "Освобождено \(SteadFormat.bytes(freed))"
        }
    }
}
