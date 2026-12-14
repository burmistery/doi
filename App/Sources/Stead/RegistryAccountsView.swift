// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI
import SteadCore

/// Вход в реестр: сервер, логин и токен.
///
/// Нужен, когда Docker Hub отвечает «исчерпан лимит анонимных загрузок» или
/// образ лежит в закрытом реестре (`t_0a098f2a`). Токен уходит в Keychain, на
/// экране остаётся только маска: целиком он не показывается даже тому, кто его
/// ввёл.
struct RegistryAccountsView: View {
    @Environment(AppModel.self) private var model

    @State private var server = ""
    @State private var login = ""
    @State private var token = ""
    @State private var error: String?
    @State private var saved: String?

    /// Куда входят чаще всего: нажатие подставляет адрес, чтобы не набирать.
    private let common = ["docker.io", "ghcr.io", "quay.io"]

    var body: some View {
        Form {
            if !model.registryAccounts.isEmpty {
                Section(L("registries.saved")) {
                    ForEach(model.registryAccounts, id: \.host) { account in
                        accountRow(account)
                    }
                }
            }

            Section(L("registries.login.title")) {
                TextField(L("download.registry.section"), text: $server)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("registry-server")
                // Частые серверы — системным выпадающим списком, а не рядом
                // своих кнопок: в форме это привычный `Menu`, он сам рисует
                // подпись, стрелку и поведение iOS.
                Menu {
                    ForEach(common, id: \.self) { host in
                        Button(host) { server = host }
                            .accessibilityIdentifier("registry-preset-\(host)")
                    }
                } label: {
                    Label(L("registries.common.servers"), systemImage: "chevron.up.chevron.down")
                        .font(.callout)
                }
                .accessibilityIdentifier("registry-presets")
                TextField(L("registries.login"), text: $login)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("registry-login")
                SecureField(L("registries.token"), text: $token)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("registry-token")
                Button(L("registries.save")) { save() }
                    .disabled(server.isEmpty || login.isEmpty || token.isEmpty)
                    .accessibilityIdentifier("registry-save")
                if let saved {
                    Text(saved)
                        .font(.footnote)
                        .foregroundStyle(SteadTheme.runningText)
                        .accessibilityIdentifier("registry-saved")
                }
                if let error {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(SteadTheme.attention)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("registry-error")
                }
            }

            Section {
                Text(L("registries.hint.dockerhub"))
                    .font(.footnote)
                    .foregroundStyle(SteadTheme.secondaryText)
                Text(L("registries.hint.keychain"))
                    .font(.footnote)
                    .foregroundStyle(SteadTheme.secondaryText)
                Text(L("registries.hint.others"))
                    .font(.footnote)
                    .foregroundStyle(SteadTheme.secondaryText)
            }
        }
        .navigationTitle(L("registries.title"))
        .task {
            // Экран открыли по кнопке у отказа: адрес уже понятен, подставляем
            // Docker Hub, чтобы осталось ввести логин и токен.
            if server.isEmpty { server = "docker.io" }
        }
    }

    private func accountRow(_ account: RegistryCredentials) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(verbatim: "\(account.host) — \(account.login)")
                .font(.callout)
            Text(verbatim: L("registries.token.masked", account.maskedToken))
                .font(.caption.monospaced())
                .foregroundStyle(SteadTheme.secondaryText)
        }
        .swipeActions {
            Button(L("common.delete"), role: .destructive) {
                model.removeRegistryAccount(account)
                saved = L("registries.removed", account.host)
                error = nil
            }
        }
    }

    private func save() {
        error = model.saveRegistryAccount(server: server, login: login, token: token)
        guard error == nil else {
            saved = nil
            return
        }
        saved = L("registries.saved.hint")
        // Поле токена чистим сразу: он больше не нужен на экране.
        token = ""
    }
}
