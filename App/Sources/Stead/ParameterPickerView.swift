// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI
import SteadCore

/// Список расширенных параметров: поиск и группы.
///
/// Двадцать четыре пункта в форме — каша, поэтому форма показывает только
/// выбранные, а остальные живут здесь: одна строка поиска (название, объяснение,
/// флаг, пример) и группы — сеть, права, процесс, здоровье, ресурсы, хранилище.
/// Выбрал параметр — ввёл значение в форме; убрать можно там же.
struct ParameterPickerView: View {
    /// Уже выбранные параметры: второй раз их не предлагаем.
    let assigned: Set<ContainerOptions.Key>
    let onPick: (ContainerParameter) -> Void

    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    private var groups: [ContainerParameter.Group] {
        ContainerParameter.Group.allCases.filter { $0 != .basic }
    }

    private var visible: [ContainerParameter] {
        groups.flatMap { parameters(in: $0) }
    }

    private func parameters(in group: ContainerParameter.Group) -> [ContainerParameter] {
        let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return ContainerParameterCatalog.parameters(in: group).filter { parameter in
            guard let key = parameter.key, !assigned.contains(key) else { return false }
            return text.isEmpty || Self.matches(parameter, query: text)
        }
    }

    /// Поиск по всему, что поможет вспомнить параметр: название по-русски, флаг
    /// docker, пример значения, объяснение и группа.
    private static func matches(_ parameter: ContainerParameter, query: String) -> Bool {
        let needle = query.lowercased()
        let haystack = [
            coreText(parameter.title),
            coreText(parameter.help),
            parameter.example,
            parameter.key?.rawValue ?? "",
            coreText(parameter.group.title)
        ].joined(separator: " ").lowercased()
        return haystack.contains(needle)
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(groups, id: \.self) { group in
                    let items = parameters(in: group)
                    if !items.isEmpty {
                        Section(coreText(group.title)) {
                            ForEach(items) { parameter in
                                Button {
                                    onPick(parameter)
                                    dismiss()
                                } label: {
                                    row(parameter)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .searchable(
                text: $query,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "Название или флаг: dns, cap-add, память"
            )
            .navigationTitle("Добавить параметр")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                }
            }
            .overlay {
                if visible.isEmpty {
                    ContentUnavailableView {
                        Label("Такого параметра нет", systemImage: "magnifyingglass")
                    } description: {
                        Text("Попробуй другое слово — например, «dns» или «память».")
                    }
                    .background(.background)
                }
            }
        }
    }

    private func row(_ parameter: ContainerParameter) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(coreText(parameter.title))
                    .font(.callout)
                    .foregroundStyle(parameter.risky ? SteadTheme.attention : Color.primary)
                if let key = parameter.key {
                    Text(key.rawValue)
                        .font(.caption2.monospaced())
                        .foregroundStyle(SteadTheme.secondaryText)
                }
                Spacer(minLength: 0)
                Image(systemName: "plus.circle")
                    .foregroundStyle(.tint)
            }
            if !parameter.example.isEmpty {
                Text("например, \(parameter.example)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(SteadTheme.secondaryText)
            }
        }
        .contentShape(Rectangle())
    }
}
