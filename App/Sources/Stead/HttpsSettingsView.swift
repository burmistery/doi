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
            Section(L("https.title")) {
                Toggle(L("https.title"), isOn: Binding(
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
                Section(L("https.profile")) {
                    if let url = https.profileURL {
                        ShareLink(item: url) {
                            Label(L("https.profile.install"), systemImage: "square.and.arrow.up")
                        }
                    }
                    ForEach(Array(HttpsMode.installSteps.enumerated()), id: \.offset) { index, step in
                        Text("\(index + 1). \(coreText(step))")
                            .font(.footnote)
                            .foregroundStyle(SteadTheme.secondaryText)
                    }
                    LabeledContent(L("https.status"), value: statusText)
                }

                Section(L("https.addresses")) {
                    if model.httpsContainers.isEmpty {
                        Text(L("https.addresses.empty"))
                            .font(.footnote)
                            .foregroundStyle(SteadTheme.secondaryText)
                    }
                    ForEach(model.httpsContainers) { container in
                        addressRow(container)
                    }
                }

                Section(L("https.other.devices")) {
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
                Text(L("https.no.address"))
                    .font(.footnote)
                    .foregroundStyle(SteadTheme.secondaryText)
            }
            if let external = model.https.externalAddress(for: container.id) {
                Text(L("https.external", external))
                    .font(.caption2)
                    .foregroundStyle(SteadTheme.secondaryText)
            }
            Button(L("https.check")) {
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
        case .trusted: return L("https.check.trusted")
        case .certificateUntrusted: return L("https.check.profile.missing")
        case .proxyDown: return L("https.check.proxy.silent")
        case .failed: return L("https.check.failed")
        case nil: return L("https.check.not.checked")
        }
    }
}
