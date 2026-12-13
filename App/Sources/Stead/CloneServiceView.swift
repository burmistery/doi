// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI
import SteadCore

/// Шит клонирования: имя копии можно прочитать и поправить до создания.
///
/// Раньше клон создавался сразу из контекстного меню карточки, и имя
/// (`nginx-copy`, `nginx-2`) было сюрпризом. Теперь поле предзаполнено
/// предложением `<имя>-<id источника>-copy`, и из него видно, из какого
/// контейнера сделана копия. Пустое и занятое имя в ядро не уходит: кнопка
/// «Клонировать» недоступна. Недопустимое имя отвергает `ServiceDraft`, и текст
/// ошибки появляется под полем по нажатию.
struct CloneServiceView: View {
    let service: CatalogService
    /// Ошибка, которую не исправить в шторке (диск, ядро): её показывает алерт
    /// главного экрана после закрытия шторки.
    let onError: (String) -> Void

    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var prefill = false
    @State private var error: String?
    /// Создание идёт: второе нажатие не создаёт вторую копию.
    @State private var cloning = false

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Сервис, который уже носит введённое имя: два сервиса с одним именем
    /// сносили контейнер друг друга при запуске.
    private var nameOwner: CatalogService? {
        ContainerName.conflictingService(for: trimmedName, among: model.allServices)
    }

    private var canClone: Bool {
        !trimmedName.isEmpty && nameOwner == nil && !cloning
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Имя контейнера", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.callout.monospaced())
                    if let nameOwner {
                        Text("Имя уже занято контейнером «\(nameOwner.title)». Выбери другое.")
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                } header: {
                    Text("Имя копии")
                } footer: {
                    Text("В имени виден id источника — из какого контейнера сделана копия.")
                }

                if let error {
                    Section {
                        Text(error)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Копия контейнера")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                guard !prefill else { return }
                prefill = true
                name = model.proposedCloneName(for: service)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Отмена") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Клонировать") { clone() }
                        .disabled(!canClone)
                }
            }
        }
    }

    private func clone() {
        guard !cloning else { return }
        cloning = true
        error = nil
        do {
            try model.cloneService(service, name: trimmedName)
            dismiss()
        } catch let failure as ServiceDraftError {
            // Имя могли занять, пока шторка была открыта: набор имён
            // пересчитывается при сохранении, а человек исправляет имя тут же.
            switch failure {
            case .badName, .nameTaken:
                self.error = "\(failure)"
                cloning = false
            default:
                onError("\(failure)")
                dismiss()
            }
        } catch {
            onError("\(error)")
            dismiss()
        }
    }
}
