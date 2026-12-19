import SwiftUI
import SteadCore
import DockerAPIKit

/// Окно управления памятью по нажатию на «Хранилище»: занятое место и
/// удаление образов, томов и контейнеров.
struct StorageSheet: View {
    @EnvironmentObject private var controller: EngineController
    @Environment(\.dismiss) private var dismiss
    @State private var storage: StorageInfo?
    @State private var pending: StorageDeleteTarget?
    @State private var errorText: String?
    @State private var busy = false
    @State private var toast: String?

    private var images: [ImageRow] {
        controller.imageRows.sorted { $0.reference.localizedCaseInsensitiveCompare($1.reference) == .orderedAscending }
    }

    private var containers: [ContainerRow] {
        controller.containerRows.sorted {
            $0.displayName.localizedCaseInsensitiveCompare($1.displayName) == .orderedAscending
        }
    }

    private var volumes: [DockerVolume] {
        controller.volumes.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private var imagesBytes: Int64 { images.reduce(0) { $0 + max(0, $1.sizeBytes) } }
    private var volumesBytes: Int64 { volumes.reduce(0) { $0 + max(0, $1.usage.sizeBytes) } }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    overviewCard
                    if let errorText, !errorText.isEmpty {
                        HStack(alignment: .top, spacing: 8) {
                            Text(errorText)
                                .font(SteadFont.caption)
                                .foregroundStyle(SteadColors.red)
                                .textSelection(.enabled)
                            Spacer(minLength: 0)
                            Button("Скрыть") { self.errorText = nil }
                                .font(SteadFont.caption)
                        }
                        .padding(12)
                        .steadCard()
                        .padding(.top, 10)
                    }
                    memorySection(
                        title: "Контейнеры",
                        count: containers.count,
                        detail: nil,
                        empty: "Контейнеров нет"
                    ) {
                        ForEach(Array(containers.enumerated()), id: \.element.id) { index, row in
                            if index > 0 { ListDivider() }
                            memoryRow(
                                icon: Glyph.box.systemName,
                                tint: .indigo,
                                title: row.displayName,
                                subtitle: "\(row.image) · \(row.isRunning ? "работает" : "остановлен")",
                                trailing: nil,
                                deleteLabel: "Удалить контейнер \(row.displayName)"
                            ) {
                                pending = .container(row)
                            }
                        }
                    }
                    memorySection(
                        title: "Образы",
                        count: images.count,
                        detail: imagesBytes > 0 ? SteadFormat.bytes(imagesBytes) : nil,
                        empty: "Образов нет"
                    ) {
                        ForEach(Array(images.enumerated()), id: \.element.id) { index, row in
                            if index > 0 { ListDivider() }
                            memoryRow(
                                icon: Glyph.layers.systemName,
                                tint: .blue,
                                title: row.reference,
                                subtitle: row.presence,
                                trailing: row.sizeBytes > 0 ? SteadFormat.bytes(row.sizeBytes) : nil,
                                deleteLabel: "Удалить образ \(row.reference)"
                            ) {
                                pending = .image(row)
                            }
                        }
                    }
                    memorySection(
                        title: "Тома",
                        count: volumes.count,
                        detail: volumesBytes > 0 ? SteadFormat.bytes(volumesBytes) : nil,
                        empty: "Томов нет"
                    ) {
                        ForEach(Array(volumes.enumerated()), id: \.element.name) { index, volume in
                            if index > 0 { ListDivider() }
                            memoryRow(
                                icon: Glyph.folder.systemName,
                                tint: .pink,
                                title: volume.name,
                                subtitle: volume.driver.isEmpty ? "том" : volume.driver,
                                trailing: volume.usage.sizeBytes > 0 ? SteadFormat.bytes(volume.usage.sizeBytes) : nil,
                                deleteLabel: "Удалить том \(volume.name)"
                            ) {
                                pending = .volume(volume)
                            }
                        }
                    }
                }
                .padding(.horizontal, SteadMetrics.screenPadding)
                .padding(.top, 12)
                .padding(.bottom, 40)
            }
            .scrollIndicators(.hidden)
            .background(SteadColors.bg)
            .navigationTitle("Хранилище")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
            .refreshable {
                storage = await StorageInfo.load()
                await controller.loadVolumes()
            }
            .task {
                storage = await StorageInfo.load()
                await controller.loadVolumes()
            }
            .confirmationDialog(
                "Удалить?",
                isPresented: Binding(
                    get: { pending != nil },
                    set: { if !$0 { pending = nil } }
                ),
                titleVisibility: .visible,
                presenting: pending
            ) { target in
                Button(target.confirmTitle, role: .destructive) {
                    perform(target)
                }
                Button("Отмена", role: .cancel) { pending = nil }
            } message: { target in
                Text(target.message)
            }
            .overlay(alignment: .bottom) {
                if let toast {
                    Text(toast)
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.label)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 20)
                        .transition(.opacity)
                }
            }
        }
    }

    private var overviewCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(storage.map { "Занято \(SteadFormat.bytes($0.total - $0.free)) из \(SteadFormat.bytes($0.total))" } ?? "Хранилище")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(SteadColors.label)
                Spacer(minLength: 8)
                if let storage {
                    Text("свободно \(SteadFormat.bytes(storage.free))")
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.label2)
                }
            }
            if let storage {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(SteadColors.bg3)
                        Capsule()
                            .fill(GlyphTint.indigo.gradient)
                            .frame(width: max(6, geo.size.width * storage.usedFraction))
                    }
                }
                .frame(height: 8)
            }
            HStack(spacing: 14) {
                summaryItem("Контейнеры", "\(containers.count)")
                summaryItem("Образы", imagesBytes > 0 ? SteadFormat.bytes(imagesBytes) : "\(images.count)")
                summaryItem("Тома", volumesBytes > 0 ? SteadFormat.bytes(volumesBytes) : "\(volumes.count)")
            }
        }
        .padding(14)
        .steadCard()
    }

    private func summaryItem(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(SteadColors.label)
            Text(title)
                .font(SteadFont.small)
                .foregroundStyle(SteadColors.label2)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func memorySection<Content: View>(
        title: String,
        count: Int,
        detail: String?,
        empty: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(SteadColors.label)
                Spacer()
                if let detail {
                    Text(detail)
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.label2)
                }
            }
            if count == 0 {
                Text(empty)
                    .font(SteadFont.caption)
                    .foregroundStyle(SteadColors.label2)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .steadCard()
            } else {
                VStack(spacing: 0) {
                    content()
                }
                .steadCard()
            }
        }
        .padding(.top, 16)
    }

    private func memoryRow(
        icon: String,
        tint: GlyphTint,
        title: String,
        subtitle: String,
        trailing: String?,
        deleteLabel: String,
        onDelete: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(tint.gradient)
                .frame(width: 30, height: 30)
                .overlay(
                    Image(systemName: icon)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white)
                )
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(SteadColors.label)
                    .lineLimit(1)
                Text(subtitle)
                    .font(SteadFont.small)
                    .foregroundStyle(SteadColors.label2)
                    .lineLimit(1)
            }
            Spacer(minLength: 6)
            if let trailing {
                Text(trailing)
                    .font(SteadFont.caption)
                    .foregroundStyle(SteadColors.label2)
                    .lineLimit(1)
            }
            Button(action: onDelete) {
                Image(systemName: Glyph.trash.systemName)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(SteadColors.red)
                    .frame(width: 30, height: 30)
                    .background(SteadColors.red.opacity(0.12), in: Circle())
            }
            .buttonStyle(.plain)
            .disabled(busy)
            .accessibilityLabel(deleteLabel)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
    }

    private func perform(_ target: StorageDeleteTarget) {
        pending = nil
        busy = true
        errorText = nil
        Task { @MainActor in
            defer { busy = false }
            switch target {
            case .container(let row):
                controller.deleteContainerRow(row, removeVolumes: false)
                flash("Контейнер удалён")
            case .image(let row):
                controller.deleteImageRow(row)
                flash("Образ удалён")
            case .volume(let volume):
                if let error = await controller.deleteVolume(name: volume.name, force: true) {
                    errorText = error
                    return
                }
                flash("Том удалён")
            }
            storage = await StorageInfo.load()
        }
    }

    private func flash(_ text: String) {
        withAnimation(.easeInOut(duration: 0.15)) { toast = text }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_600_000_000)
            withAnimation(.easeInOut(duration: 0.2)) { toast = nil }
        }
    }
}

enum StorageDeleteTarget: Identifiable {
    case container(ContainerRow)
    case image(ImageRow)
    case volume(DockerVolume)

    var id: String {
        switch self {
        case .container(let row): return "c-\(row.id)"
        case .image(let row): return "i-\(row.id)"
        case .volume(let volume): return "v-\(volume.name)"
        }
    }

    var dialogTitle: String {
        switch self {
        case .container(let row): return "Удалить контейнер «\(row.displayName)»?"
        case .image(let row): return "Удалить образ \(row.reference)?"
        case .volume(let volume): return "Удалить том «\(volume.name)»?"
        }
    }

    var confirmTitle: String {
        switch self {
        case .container: return "Удалить контейнер"
        case .image: return "Удалить образ"
        case .volume: return "Удалить том"
        }
    }

    var message: String {
        switch self {
        case .container: return "Контейнер будет остановлен и удалён. Образ и данные в томах останутся."
        case .image: return "Образ будет удалён с iPhone и из Docker. Запущенные из него контейнеры не удаляются."
        case .volume: return "Данные тома будут удалены без возможности восстановления."
        }
    }
}
