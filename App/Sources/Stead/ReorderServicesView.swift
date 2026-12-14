// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI
import SteadCore

/// «Изменить порядок»: штатный `List` с перетаскиванием строк и ручками правки —
/// тот же жест, только за ручку, и он доступен с VoiceOver и с AssistiveTouch
/// (в режиме правки строку можно двигать без удержания пальцем).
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
            .navigationTitle(L("containers.order.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("common.done")) { dismiss() }
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button(L("containers.order.sortShort")) { sortResetOffered = true }
                        .disabled(!model.isManualOrder)
                }
            }
            .confirmationDialog(
                L("containers.order.reset.title"),
                isPresented: $sortResetOffered,
                titleVisibility: .visible
            ) {
                Button(L("containers.order.sortByName"), role: .destructive) {
                    model.sortCardsByName()
                    dismiss()
                }
                Button(L("common.cancel"), role: .cancel) {}
            } message: {
                Text(L("containers.order.reset.short"))
            }
            .overlay {
                if cards.isEmpty {
                    ContentUnavailableView {
                        Label(L("containers.order.empty.title"), systemImage: "arrow.up.arrow.down")
                    } description: {
                        Text(L("containers.order.empty.message"))
                    }
                }
            }
        }
    }

    private func row(_ card: AppModel.ServiceCard) -> some View {
        HStack(spacing: 10) {
            Circle()
                .fill(card.isRunning ? SteadTheme.running : SteadTheme.stoppedDot)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                Text(card.name)
                    .font(.subheadline)
                Text(card.subtitle)
                    .font(.caption.monospaced())
                    .foregroundStyle(SteadTheme.secondaryText)
                    .lineLimit(1)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            card.isRunning ? L("containers.order.row.running", card.name) : card.name
        )
    }

    @ViewBuilder
    private var footer: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(L("containers.order.footer.gesture"))
            Text(
                model.isManualOrder
                    ? L("containers.order.footer.manual")
                    : L("containers.order.footer.automatic")
            )
            if groupedCount > 0 {
                Text(L("containers.order.footer.grouped", groupedCount))
            }
        }
        .font(.footnote)
        .foregroundStyle(SteadTheme.secondaryText)
    }
}
