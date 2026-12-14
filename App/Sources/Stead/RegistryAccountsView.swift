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
                Section("Сохранённые входы") {
                    ForEach(model.registryAccounts, id: \.host) { account in
                        accountRow(account)
                    }
                }
            }

            Section("Вход в реестр") {
                TextField("Сервер", text: $server)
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
                    Label("Обычные серверы", systemImage: "chevron.up.chevron.down")
                        .font(.callout)
                }
                .accessibilityIdentifier("registry-presets")
                TextField("Логин", text: $login)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("registry-login")
                SecureField("Токен (Personal Access Token)", text: $token)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .accessibilityIdentifier("registry-token")
                Button("Сохранить вход") { save() }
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
                Text("Docker Hub: исчерпан лимит анонимных загрузок — войдите, и лимит станет выше. Токен создаётся на hub.docker.com → Account settings → Personal access tokens, права достаточно «Read-only»: приватные образы читаются, писать ничего не нужно.")
                    .font(.footnote)
                    .foregroundStyle(SteadTheme.secondaryText)
                Text("Логин и токен хранятся в Keychain телефона, а не в файлах и не в журнале запусков. В журнал попадает только маска токена.")
                    .font(.footnote)
                    .foregroundStyle(SteadTheme.secondaryText)
                Text("Для ghcr.io и quay.io — тот же порядок: сервер, логин, токен с правом чтения пакетов.")
                    .font(.footnote)
                    .foregroundStyle(SteadTheme.secondaryText)
            }
        }
        .navigationTitle("Реестры")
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
            Text(verbatim: "токен \(account.maskedToken)")
                .font(.caption.monospaced())
                .foregroundStyle(SteadTheme.secondaryText)
        }
        .swipeActions {
            Button("Удалить", role: .destructive) {
                model.removeRegistryAccount(account)
                saved = "вход для \(account.host) удалён — снова анонимно"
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
        saved = "вход сохранён: повторите загрузку — лимит обходится"
        // Поле токена чистим сразу: он больше не нужен на экране.
        token = ""
    }
}
