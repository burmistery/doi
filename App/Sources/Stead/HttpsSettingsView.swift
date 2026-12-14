// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI
import UIKit
import SteadCore

/// Экран «HTTPS для контейнеров»: профиль, статус доверия и проверка.
///
/// Обещать «просто включи и работает» нельзя: iOS доверяет локальному CA
/// только после установки профиля и ручного «Полного доверия». Поэтому экран
/// ведёт пользователя по шагам и честно говорит, что сертификат действует
/// только для его контейнеров.
///
/// Главное действие — «Установить профиль»: оно открывает `.mobileconfig` в
/// Safari по адресу `http://127.0.0.1:<порт>/ca.mobileconfig`, потому что iOS
/// устанавливает профиль только из браузера (или из «Файлов»), а не из
/// системного листа «Поделиться». «Поделиться» осталось второстепенным — для
/// второго устройства.
struct HttpsSettingsView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.scenePhase) private var scenePhase
    /// Окно Safari поверх приложения, если системный браузер не открылся.
    @State private var fallbackBrowser: BrowserTarget?
    /// «Открыть Настройки» не сработало — тогда говорим, как открыть вручную.
    @State private var settingsFailed = false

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
                    if https.profileReady {
                        installProfileControls(https)
                    } else {
                        createProfileControls(https)
                    }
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
                    if let url = https.profileURL {
                        ShareLink(item: url) {
                            Label(L("https.profile.share"), systemImage: "square.and.arrow.up")
                                .font(.footnote)
                        }
                    }
                }
            }
        }
        .navigationTitle("HTTPS")
        .onAppear {
            model.syncHttpsProxies()
            model.https.refreshProfile()
        }
        // Вернулись из «Настроек» — доверие к профилю могло измениться.
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { model.https.checkTrust() }
        }
        .sheet(item: $fallbackBrowser) { target in
            SafariView(url: target.url)
                .ignoresSafeArea()
        }
    }

    // MARK: - Профиль

    /// Профиль есть: установка — главное действие, шаги — под кнопкой.
    @ViewBuilder
    private func installProfileControls(_ https: HttpsController) -> some View {
        Button {
            installProfile()
        } label: {
            Label(L("https.profile.install"), systemImage: "square.and.arrow.down")
                .font(.headline)
        }
        .disabled(https.installURL == nil)
        ForEach(Array(HttpsMode.installSteps.enumerated()), id: \.offset) { index, step in
            Text("\(index + 1). \(coreText(step))")
                .font(.footnote)
                .foregroundStyle(SteadTheme.secondaryText)
        }
        Button(L("https.open.settings")) {
            openSettings()
        }
        if settingsFailed {
            Text(L("https.open.settings.manual"))
                .font(.footnote)
                .foregroundStyle(SteadTheme.secondaryText)
        }
        LabeledContent(L("https.status"), value: coreText(https.trust.title))
        if let guidance = https.trust.guidance {
            Text(coreText(guidance))
                .font(.footnote)
                .foregroundStyle(SteadTheme.secondaryText)
        }
        Button(L("https.trust.check")) {
            https.checkTrust()
        }
        .font(.footnote)
    }

    /// CA ещё не создан: устанавливать нечего, сначала сертификат.
    @ViewBuilder
    private func createProfileControls(_ https: HttpsController) -> some View {
        Button {
            https.createProfile()
        } label: {
            Label(L("https.create"), systemImage: "key")
                .font(.headline)
        }
        Text(L("https.create.hint"))
            .font(.footnote)
            .foregroundStyle(SteadTheme.secondaryText)
    }

    /// Открывает профиль в Safari: только так iOS предлагает установку.
    private func installProfile() {
        guard let url = model.https.installURL else { return }
        UIApplication.shared.open(url, options: [:]) { opened in
            guard !opened else { return }
            // Системный Safari не открылся — показываем профиль поверх
            // приложения: тот же адрес, тот же профиль.
            Task { @MainActor in
                fallbackBrowser = BrowserTarget(
                    id: url.absoluteString,
                    title: L("https.profile"),
                    url: url
                )
            }
        }
    }

    /// «Настройки» открываются приватной схемой `App-Prefs:`; если iOS её не
    /// приняла — не делаем вид, что открыли, а говорим, куда зайти руками.
    private func openSettings() {
        guard let url = URL(string: "App-Prefs:") else { return }
        UIApplication.shared.open(url, options: [:]) { opened in
            Task { @MainActor in
                settingsFailed = !opened
            }
        }
    }

    // MARK: - Адреса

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
}
