// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI
import SteadCore

/// «Изменить порядок»: штатный `List` с перетаскиванием строк и кнопкой
/// «Изменить» — тот же жест, только за ручку, и он доступен с VoiceOver
/// (кнопка в режиме правки двигает строку без удержания пальцем).
///
/// Отдельный список, а не перетаскивание в самой сетке карточек: у `List` есть
/// готовые `.onMove`, автопрокрутка и отклик, а свой drag-слой пришлось бы
/// писать руками и он не работал бы с VoiceOver.
///
/// Здесь только карточки общего списка: порядок участников группы задаётся
/// внутри группы (`memberIDs`), об этом говорит подпись внизу.
struct ReorderServicesView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    @State private var sortResetOffered = false

    /// Общий список в том порядке, в котором его видит пользователь.
    private var cards: [AppModel.ServiceCard] {
        model.cards.filter { $0.groupID == nil }
    }

    private var groupedCount: Int {
        model.cards.count - cards.count
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(cards) { card in
                        row(card)
                    }
                    // Правило перемещения живёт в ядре (`ServiceOrderRules.moved`)
                    // и проверено тестом: та же семантика, что у SwiftUI, но её
                    // видно без телефона.
                    .onMove { source, destination in
                        let ids = cards.map(\.id)
                        model.applyManualOrder(
                            ServiceOrderRules.moved(ids, fromOffsets: source, toOffset: destination)
                        )
                    }
                } footer: {
                    footer
                }
            }
            .environment(\.editMode, .constant(.active))
            .navigationTitle("Порядок")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button("По имени") { sortResetOffered = true }
                        .disabled(!model.isManualOrder)
                }
            }
            .confirmationDialog(
                "Сортировать по имени?",
                isPresented: $sortResetOffered,
                titleVisibility: .visible
            ) {
                Button("Сортировать по имени", role: .destructive) {
                    model.sortCardsByName()
                    dismiss()
                }
                Button("Отмена", role: .cancel) {}
            } message: {
                Text("Свой порядок будет сброшен.")
            }
            .overlay {
                if cards.isEmpty {
                    ContentUnavailableView(
                        "Нечего переставлять",
                        systemImage: "arrow.up.arrow.down",
                        description: Text("Все контейнеры в группах: порядок внутри группы задаётся самой группой.")
                    )
                }
            }
        }
    }

    private func row(_ card: AppModel.ServiceCard) -> some View {
        HStack(spacing: 10) {
            Circle()
                .fill(card.isRunning ? Color.green : Color.secondary.opacity(0.35))
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(card.name)
                    .font(.subheadline)
                Text(card.subtitle)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(card.isRunning ? "\(card.name), работает" : card.name)
    }

    @ViewBuilder
    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Потяните карточку за ручку справа или нажмите «Изменить» и двигайте кнопками — порядок сохранится и сортировка выключится.")
            if model.isManualOrder {
                Text("Сейчас: свой порядок.")
            } else {
                Text("Сейчас: по имени, работающие сверху.")
            }
            if groupedCount > 0 {
                Text("В группах: \(groupedCount). Порядок внутри группы — в самой группе.")
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
    }
}
