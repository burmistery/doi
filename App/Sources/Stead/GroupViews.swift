// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI
import SteadCore

/// Отрисовка групп: цвет, облачко вокруг набора и окно выбора группы.
///
/// Цвет группы хранится в ядре строкой (`GroupColor`), а `Color` живёт только
/// здесь: `SteadCore` собирается на Linux и о SwiftUI ничего не знает.
extension GroupColor {
    var color: Color {
        switch self {
        case .blue: return .blue
        case .indigo: return .indigo
        case .violet: return .purple
        case .pink: return .pink
        case .orange: return SteadTheme.attention
        case .teal: return .teal
        case .brown: return .brown
        case .olive: return Color(red: 0.45, green: 0.45, blue: 0.18)
        }
    }
}

/// Блок группы: заголовок с запуском и одна общая рамка-«облачко» вокруг
/// карточек участников.
///
/// Рамка одна на весь набор, а не у каждой карточки: так видно, что сервисы
/// объединены, и она не спорит с зелёной рамкой работающей карточки.
struct GroupBlockView<Card: View>: View {
    let group: ServiceGroup
    let cards: [AppModel.ServiceCard]
    let engineReady: Bool
    let onStart: () -> Void
    let onRename: () -> Void
    let onColor: (GroupColor) -> Void
    let onToggleNetwork: () -> Void
    let onShortcut: () -> Void
    let onShare: () -> Void
    let onImport: () -> Void
    let onDelete: () -> Void
    @ViewBuilder let card: (AppModel.ServiceCard) -> Card

    private var runningCount: Int { cards.filter { $0.isRunning }.count }
    private var hasStopped: Bool { cards.contains { !$0.isRunning } }
    private var canStart: Bool { engineReady && hasStopped }

    /// Сетка та же, что у общего списка: карточки в группе не должны выглядеть
    /// иначе, чем вне её.
    private let columns = [GridItem(.adaptive(minimum: 150, maximum: 260), spacing: 12)]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Circle()
                    .fill(group.color.color)
                    .frame(width: 10, height: 10)
                    // Цвет группы — только для глаз: название группы рядом и
                    // сказано словами.
                    .accessibilityHidden(true)
                Button(action: onStart) {
                    HStack(spacing: 8) {
                        Text(group.name)
                            .font(.subheadline.weight(.semibold))
                            .adaptiveLineLimit()
                        Spacer(minLength: 0)
                        Text(counterText)
                            .font(.caption2)
                            .foregroundStyle(SteadTheme.secondaryText)
                            .adaptiveLineLimit()
                        Image(systemName: hasStopped ? "play.circle.fill" : "checkmark.circle.fill")
                            .font(.title3)
                            .foregroundStyle(canStart ? SteadTheme.running : SteadTheme.secondaryText)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canStart)
                .accessibilityLabel(
                    hasStopped
                        ? L("group.start.a11y", group.name)
                        : L("group.all.running.a11y", group.name)
                )
                Menu {
                    Button {
                        onRename()
                    } label: {
                        Label(L("group.rename"), systemImage: "pencil")
                    }
                    Menu {
                        ForEach(GroupColor.allCases, id: \.self) { color in
                            Button {
                                onColor(color)
                            } label: {
                                Label(
                                    color == group.color
                                        ? "\(coreText(color.title)) ✓"
                                        : coreText(color.title),
                                    systemImage: "circle.fill"
                                )
                            }
                        }
                    } label: {
                        Label(L("group.color"), systemImage: "paintpalette")
                    }
                    Divider()
                    // Общая сеть — переключатель, а не украшение: по умолчанию
                    // выключена, и включать её человек решает сам.
                    Button(action: onToggleNetwork) {
                        Label(
                            group.sharesNetwork
                                ? L("group.network.on")
                                : L("group.network.toggle"),
                            systemImage: group.sharesNetwork ? "checkmark.circle" : "point.3.connected.trianglepath.dotted"
                        )
                    }
                    Divider()
                    // Ярлык на экран «Домой» и перенос группы на другое
                    // устройство: то, что просили отдельно от запуска.
                    Button(action: onShortcut) {
                        Label(L("shortcut.button.home"), systemImage: "command")
                    }
                    Button(action: onShare) {
                        Label(L("group.share.menu"), systemImage: "square.and.arrow.up")
                    }
                    Button(action: onImport) {
                        Label(L("group.import.menu"), systemImage: "square.and.arrow.down")
                    }
                    Divider()
                    Button(role: .destructive, action: onDelete) {
                        Label(L("group.delete"), systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.footnote)
                        .padding(.horizontal, 4)
                }
                .accessibilityLabel(L("group.menu.a11y", group.name))
            }

            if group.sharesNetwork {
                // Что даёт переключатель — словами, без флага `--network`:
                // человек должен видеть, что именно поменялось.
                Text(L("group.network.summary"))
                    .font(.caption2)
                    .foregroundStyle(SteadTheme.secondaryText)
                    .padding(.leading, 18)
            }

            if cards.isEmpty {
                Text(L("group.containers.none"))
                    .font(.caption2)
                    .foregroundStyle(SteadTheme.secondaryText)
                    .padding(.leading, 18)
            } else {
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(cards) { card in
                        cardView(card)
                    }
                }
            }
        }
        .padding(10)
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(group.color.color, lineWidth: 2)
        )
    }

    private func cardView(_ card: AppModel.ServiceCard) -> Card {
        self.card(card)
    }

    private var counterText: String {
        cards.isEmpty ? L("group.count.empty") : L("group.count.running", runningCount, cards.count)
    }
}

/// Окно «В группу»: выбрать существующую группу или создать новую.
struct GroupPickerView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let serviceIDs: [String]
    /// Сколько отмеченных карточек — контейнеры без записи сервиса: они в группу
    /// не попадают, и об этом надо сказать, а не молча пропустить.
    let skippedCount: Int
    /// Вызывается после того, как сервисы попали в группу.
    let onDone: () -> Void

    @State private var newName = ""
    @State private var error: String?

    private var trimmedName: String {
        newName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    var body: some View {
        NavigationStack {
            List {
                if !model.groups.isEmpty {
                    Section(L("group.existing.section")) {
                        ForEach(model.groups) { group in
                            Button {
                                add(to: group)
                            } label: {
                                HStack(spacing: 10) {
                                    Circle()
                                        .fill(group.color.color)
                                        .frame(width: 10, height: 10)
                                    Text(group.name)
                                        .foregroundStyle(.primary)
                                    Spacer()
                                    Text("\(group.memberIDs.count)")
                                        .font(.caption)
                                        .foregroundStyle(SteadTheme.secondaryText)
                                }
                            }
                        }
                    }
                }

                Section(L("group.new.section")) {
                    TextField(L("group.name.placeholder"), text: $newName)
                    Button(L("group.create")) {
                        createGroup()
                    }
                    .disabled(trimmedName.isEmpty)
                }

                if skippedCount > 0 {
                    Section {
                        Text(L("group.skipped.hint", skippedCount))
                            .font(.footnote)
                            .foregroundStyle(SteadTheme.secondaryText)
                    }
                }

                if let error {
                    Section {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(SteadTheme.failed)
                    }
                }
            }
            .navigationTitle(L("group.add.title"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L("common.cancel")) { dismiss() }
                }
            }
        }
    }

    private func add(to group: ServiceGroup) {
        do {
            try model.add(serviceIDs, toGroup: group.id)
            error = nil
            onDone()
            dismiss()
        } catch {
            self.error = coreText(error)
        }
    }

    private func createGroup() {
        do {
            try model.createGroup(name: trimmedName, serviceIDs: serviceIDs)
            error = nil
            onDone()
            dismiss()
        } catch {
            self.error = coreText(error)
        }
    }
}
