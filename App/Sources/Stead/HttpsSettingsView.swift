// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI
import SteadCore

/// Экран «HTTPS для контейнеров»: профиль, статус доверия и проверка.
///
/// Обещать «просто включи и работает» нельзя: iOS доверяет локальному CA
/// только после установки профиля и ручного «Полного доверия». Поэтому экран
/// ведёт пользователя по шагам и честно говорит, что сертификат действует
/// только для его контейнеров.
struct HttpsSettingsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var https = model.https
        List {
            Section("HTTPS для контейнеров") {
                Toggle("HTTPS для контейнеров", isOn: Binding(
                    get: { https.enabled },
                    set: { value in
                        https.setEnabled(value, containers: model.httpsContainers)
                    }
                ))
                Text(coreText(HttpsMode.honestyText))
                    .font(.footnote)
                    .foregroundStyle(SteadTheme.secondaryText)
                if let error = https.error {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(SteadTheme.failed)
                }
            }

            if https.enabled {
                Section("Профиль") {
                    if let url = https.profileURL {
                        ShareLink(item: url) {
                            Label("Установить профиль", systemImage: "square.and.arrow.up")
                        }
                    }
                    ForEach(Array(HttpsMode.installSteps.enumerated()), id: \.offset) { index, step in
                        Text("\(index + 1). \(coreText(step))")
                            .font(.footnote)
                            .foregroundStyle(SteadTheme.secondaryText)
                    }
                    LabeledContent("Статус", value: statusText)
                }

                Section("Адреса") {
                    if model.httpsContainers.isEmpty {
                        Text("Запустите контейнер — адрес появится здесь.")
                            .font(.footnote)
                            .foregroundStyle(SteadTheme.secondaryText)
                    }
                    ForEach(model.httpsContainers) { container in
                        addressRow(container)
                    }
                }

                Section("Другие устройства") {
                    Text(coreText(HttpsMode.otherDeviceText))
                        .font(.footnote)
                        .foregroundStyle(SteadTheme.secondaryText)
                }
            }
        }
        .navigationTitle("HTTPS")
        .onAppear { model.syncHttpsProxies() }
    }

    @ViewBuilder
    private func addressRow(_ container: HttpsContainer) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(container.name)
            if let address = model.https.address(for: container.id) {
                Text(address)
                    .font(.footnote.monospaced())
                    .textSelection(.enabled)
            } else {
                Text("пока нет https-адреса")
                    .font(.footnote)
                    .foregroundStyle(SteadTheme.secondaryText)
            }
            if let external = model.https.externalAddress(for: container.id) {
                Text("с другого устройства: \(external)")
                    .font(.caption2)
                    .foregroundStyle(SteadTheme.secondaryText)
            }
            Button("Проверить") {
                Task { await model.https.check(containerID: container.id) }
            }
            if let probe = probeResult(for: container),
               let guidance = HttpsMode.guidance(probe) {
                Text(coreText(guidance))
                    .font(.footnote)
                    .foregroundStyle(SteadTheme.secondaryText)
            }
        }
    }

    /// Результат проверки именно этого контейнера, иначе nil.
    private func probeResult(for container: HttpsContainer) -> HttpsMode.Probe? {
        guard model.https.checkedPort == model.https.ports[container.id] else { return nil }
        return model.https.probe
    }

    private var statusText: String {
        switch model.https.probe {
        case .trusted: return "сертификату доверяют"
        case .certificateUntrusted: return "профиль не установлен или нет полного доверия"
        case .proxyDown: return "прокси не отвечает"
        case .failed: return "проверка не удалась"
        case nil: return "не проверено"
        }
    }
}
