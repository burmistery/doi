import SwiftUI
import SteadCore
import DockerAPIKit

/// Окно управления памятью по нажатию на «Хранилище»: занятое место и
/// удаление образов и томов (контейнеры почти ничего не занимают и в
/// хранилище не показываются). В режиме выбора — «Выделить все» и
/// «Удалить (N)» с подтверждением; выбранное скрывается сразу, удаление
/// идёт в фоне.
struct StorageSheet: View {
    @EnvironmentObject private var controller: EngineController
    @Environment(\.dismiss) private var dismiss
    @State private var storage: StorageInfo?
    @State private var pending: StorageDeleteTarget?
    @State private var pendingBulk = false
    @State private var selecting = false
    @State private var selected: Set<String> = []
    @State private var hidden: Set<String> = []
    @State private var errorText: String?
    @State private var busy = false
    @State private var toast: String?

    private func imageKey(_ row: ImageRow) -> String { "i:\(row.id)" }
    private func volumeKey(_ volume: DockerVolume) -> String { "v:\(volume.name)" }

    private var images: [ImageRow] {
        controller.imageRows
            .filter { !hidden.contains(imageKey($0)) }
            .sorted { $0.reference.localizedCaseInsensitiveCompare($1.reference) == .orderedAscending }
    }

    private var volumes: [DockerVolume] {
        controller.volumes
            .filter { !hidden.contains(volumeKey($0)) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private var imagesBytes: Int64 { images.reduce(0) { $0 + max(0, $1.sizeBytes) } }
    private var volumesBytes: Int64 { volumes.reduce(0) { $0 + max(0, $1.usage.sizeBytes) } }

    private var allKeys: Set<String> {
        Set(images.map(imageKey)) .union(volumes.map(volumeKey))
    }

    private var allSelected: Bool {
        !allKeys.isEmpty && allKeys.isSubset(of: selected)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    overviewCard
                    if let errorText, !errorText.isEmpty {
                        HStack(alignment: .top, spacing: 8) {
                            Text(loc(errorText))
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
                        title: "Образы",
                        count: images.count,
                        detail: imagesBytes > 0 ? SteadFormat.bytes(imagesBytes) : nil,
                        empty: "Образов нет"
                    ) {
                        ForEach(Array(images.enumerated()), id: \.element.id) { index, row in
                            if index > 0 { ListDivider() }
                            memoryRow(
                                key: imageKey(row),
                                icon: Glyph.layers.systemName,
                                tint: .blue,
                                title: row.reference,
                                subtitle: row.presence,
                                trailing: row.sizeBytes > 0 ? SteadFormat.bytes(row.sizeBytes) : nil,
                                deleteLabel: loc("Удалить образ %@", row.reference)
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
                                key: volumeKey(volume),
                                icon: Glyph.folder.systemName,
                                tint: .pink,
                                title: volume.name,
                                subtitle: volume.driver.isEmpty ? loc("том") : volume.driver,
                                trailing: volume.usage.sizeBytes > 0 ? SteadFormat.bytes(volume.usage.sizeBytes) : nil,
                                deleteLabel: loc("Удалить том %@", volume.name)
                            ) {
                                pending = .volume(volume)
                            }
                        }
                    }
                }
                .padding(.horizontal, SteadMetrics.screenPadding)
                .padding(.top, 12)
                .padding(.bottom, selecting ? 96 : 40)
            }
            .scrollIndicators(.hidden)
            .background(SteadColors.bg)
            .navigationTitle("Хранилище")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if selecting {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button("Отмена") { endSelection() }
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button(allSelected ? "Снять выбор" : "Выделить все") {
                            toggleSelectAll()
                        }
                        .disabled(allKeys.isEmpty || busy)
                    }
                } else {
                    ToolbarItem(placement: .navigationBarLeading) {
                        Button("Выбрать") {
                            selecting = true
                            selected = []
                        }
                        .disabled(allKeys.isEmpty || busy)
                    }
                    ToolbarItem(placement: .navigationBarTrailing) {
                        Button("Готово") { dismiss() }
                    }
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
            .confirmationDialog(
                "Удалить выбранное?",
                isPresented: $pendingBulk,
                titleVisibility: .visible
            ) {
                Button(loc("Удалить (%lld)", selected.count), role: .destructive) {
                    performSelected()
                }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text(bulkMessage)
            }
            .overlay(alignment: .bottom) {
                VStack(spacing: 8) {
                    if let toast {
                        Text(loc(toast))
                            .font(SteadFont.caption)
                            .foregroundStyle(SteadColors.label)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                            .background(.ultraThinMaterial, in: Capsule())
                            .transition(.opacity)
                    }
                    if selecting {
                        selectionBar
                    }
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 16)
            }
        }
    }

    private var bulkMessage: String {
        let imageCount = images.filter { selected.contains(imageKey($0)) }.count
        let volumeCount = volumes.filter { selected.contains(volumeKey($0)) }.count
        var parts: [String] = []
        if imageCount > 0 { parts.append(loc("образов: %lld", imageCount)) }
        if volumeCount > 0 { parts.append(loc("томов: %lld", volumeCount)) }
        let tail = volumeCount > 0 ? loc(" Данные выбранных томов будут удалены без возможности восстановления.") : ""
        return loc("Будет удалено — %@.%@", parts.joined(separator: ", "), tail)
    }

    private var selectionBar: some View {
        HStack(spacing: 8) {
            Text(loc("Выбрано: %lld", selected.count))
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(SteadColors.label)
            Spacer(minLength: 4)
            Button(loc("Удалить (%lld)", selected.count)) {
                pendingBulk = true
            }
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(SteadColors.red.opacity(selected.isEmpty ? 0.45 : 1), in: Capsule())
            .disabled(selected.isEmpty || busy)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .glassPill(radius: 22)
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func toggleSelectAll() {
        if allSelected {
            selected = []
        } else {
            selected = allKeys
        }
    }

    private func endSelection() {
        selecting = false
        selected = []
    }

    private func toggleSelection(_ key: String) {
        if selected.contains(key) {
            selected.remove(key)
        } else {
            selected.insert(key)
        }
    }

    private var overviewCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(storage.map { loc("Занято %@ из %@", SteadFormat.bytes($0.total - $0.free), SteadFormat.bytes($0.total)) } ?? loc("Хранилище"))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(SteadColors.label)
                Spacer(minLength: 8)
                if let storage {
                    Text(loc("свободно %@", SteadFormat.bytes(storage.free)))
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
            Text(loc(title))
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
                Text(loc(title))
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
                Text(loc(empty))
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

    private func selectionCheck(_ on: Bool) -> some View {
        ZStack {
            Circle().fill(on ? SteadColors.blue : Color.black.opacity(0.25))
            Circle().strokeBorder(Color.white.opacity(on ? 0.9 : 0.55), lineWidth: 1.5)
            if on {
                Image(systemName: Glyph.check.systemName)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white)
            }
        }
        .frame(width: 22, height: 22)
    }

    private func memoryRow(
        key: String,
        icon: String,
        tint: GlyphTint,
        title: String,
        subtitle: String,
        trailing: String?,
        deleteLabel: String,
        onDelete: @escaping () -> Void
    ) -> some View {
        let isSelected = selecting && selected.contains(key)
        return HStack(spacing: 10) {
            if selecting {
                selectionCheck(isSelected)
            }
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
            if !selecting {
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
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .contentShape(Rectangle())
        .onTapGesture {
            guard selecting else { return }
            toggleSelection(key)
            Haptics.tap()
        }
    }

    private func perform(_ target: StorageDeleteTarget) {
        pending = nil
        busy = true
        errorText = nil
        switch target {
        case .image(let row):
            hidden.insert(imageKey(row))
        case .volume(let volume):
            hidden.insert(volumeKey(volume))
        }
        Task { @MainActor in
            let key: String
            let error: String?
            let doneText: String
            switch target {
            case .image(let row):
                key = imageKey(row)
                await waitForIdle()
                error = await controller.removeImage(reference: row.reference)
                doneText = "Образ удалён"
            case .volume(let volume):
                key = volumeKey(volume)
                await waitForIdle()
                error = await controller.deleteVolume(name: volume.name, force: true)
                doneText = "Том удалён"
            }
            hidden.remove(key)
            if let error, !error.isEmpty {
                errorText = error
            } else {
                flash(doneText)
            }
            busy = false
            storage = await StorageInfo.load()
            await controller.loadVolumes()
        }
    }

    private func performSelected() {
        pendingBulk = false
        let imageTargets = images.filter { selected.contains(imageKey($0)) }
        let volumeTargets = volumes.filter { selected.contains(volumeKey($0)) }
        guard !imageTargets.isEmpty || !volumeTargets.isEmpty else { return }
        let keys = Set(imageTargets.map(imageKey)).union(volumeTargets.map(volumeKey))
        hidden.formUnion(keys)
        selected = []
        selecting = false
        busy = true
        errorText = nil
        Task { @MainActor in
            var errors: [String] = []
            var removed = 0
            for row in imageTargets {
                await waitForIdle()
                if let error = await controller.removeImage(reference: row.reference) {
                    if !error.isEmpty { errors.append(error) }
                } else {
                    removed += 1
                }
            }
            for volume in volumeTargets {
                await waitForIdle()
                if let error = await controller.deleteVolume(name: volume.name, force: true) {
                    if !error.isEmpty { errors.append(error) }
                } else {
                    removed += 1
                }
            }
            hidden.subtract(keys)
            busy = false
            if !errors.isEmpty { errorText = errors.joined(separator: "; ") }
            if removed > 0 { flash(loc("Удалено: %lld", removed)) }
            storage = await StorageInfo.load()
            await controller.loadVolumes()
        }
    }

    @MainActor
    private func waitForIdle() async {
        var tries = 0
        while controller.operationBusy && tries < 600 {
            try? await Task.sleep(nanoseconds: 100_000_000)
            tries += 1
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
    case image(ImageRow)
    case volume(DockerVolume)

    var id: String {
        switch self {
        case .image(let row): return "i-\(row.id)"
        case .volume(let volume): return "v-\(volume.name)"
        }
    }

    var dialogTitle: String {
        switch self {
        case .image(let row): return loc("Удалить образ %@?", row.reference)
        case .volume(let volume): return loc("Удалить том «%@»?", volume.name)
        }
    }

    var confirmTitle: String {
        switch self {
        case .image: return loc("Удалить образ")
        case .volume: return loc("Удалить том")
        }
    }

    var message: String {
        switch self {
        case .image: return loc("Образ будет удалён с iPhone и из Docker. Запущенные из него контейнеры не удаляются.")
        case .volume: return loc("Данные тома будут удалены без возможности восстановления.")
        }
    }
}
