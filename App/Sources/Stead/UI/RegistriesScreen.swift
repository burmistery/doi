import SwiftUI
import SteadCore

// Экран «Реестры и входы» (макет `s-registries`, требования §1.18, §2.21)
// и форма реестра (`s-registry`). Учётные данные хранит EngineController в
// Keychain; токен после сохранения в UI не возвращается — только маска.

struct RegistriesScreen: View {
    @EnvironmentObject private var controller: EngineController
    @Binding var path: [AppRoute]
    @State private var pendingDelete: RegistryAccount?

    private var dockerHub: RegistryAccount? {
        controller.registryAccounts.first(where: { $0.isDockerHub })
    }

    private var others: [RegistryAccount] {
        controller.registryAccounts.filter { !$0.isDockerHub }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                PlainSectionLabel(text: "Docker Hub")
                dockerHubCard
                    .padding(.top, 6)

                PlainSectionLabel(text: "Мои реестры")
                if others.isEmpty {
                    Text("Своих реестров нет")
                        .font(SteadFont.sub)
                        .foregroundStyle(SteadColors.label2)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 22)
                        .steadCard()
                        .padding(.top, 8)
                } else {
                    VStack(spacing: 0) {
                        ForEach(Array(others.enumerated()), id: \.element.id) { index, account in
                            if index > 0 { ListDivider() }
                            Button {
                                path.append(.registry(account.displayHost))
                            } label: {
                                TiledRow(
                                    glyph: .cloud,
                                    tint: .indigo,
                                    title: account.displayHost,
                                    subtitle: "\(account.login) · токен \(account.maskedToken)",
                                    chevron: true
                                ) { EmptyView() }
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button(role: .destructive) {
                                    pendingDelete = account
                                } label: {
                                    Label("Удалить", systemImage: "trash")
                                }
                            }
                        }
                    }
                    .steadCard()
                    .padding(.top, 8)
                }
            }
            .padding(.horizontal, SteadMetrics.screenPadding)
            .padding(.top, 10)
            .padding(.bottom, 128)
        }
        .scrollIndicators(.hidden)
        .navigationTitle("Реестры и входы")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    path.append(.registry(nil))
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(SteadColors.blue)
                }
                .accessibilityLabel("Добавить реестр")
            }
        }
        .onAppear {
            controller.refreshRegistryAccounts()
        }
        .confirmationDialog(
            "Удалить реестр?",
            isPresented: Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } }),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { account in
            Button("Удалить", role: .destructive) {
                _ = controller.removeRegistryCredential(server: account.host)
                pendingDelete = nil
            }
            Button("Отмена", role: .cancel) { pendingDelete = nil }
        } message: { account in
            Text(loc("Вход для %@ будет удалён. Образы останутся на iPhone.", account.displayHost))
        }
    }

    @ViewBuilder
    private var dockerHubCard: some View {
        if let account = dockerHub {
            Button {
                path.append(.registry(account.displayHost))
            } label: {
                TiledRow(
                    glyph: .cloud,
                    tint: .blue,
                    title: "Docker Hub",
                    subtitle: "\(account.displayHost) · \(account.login) · токен \(account.maskedToken)",
                    chevron: true
                ) { EmptyView() }
            }
            .buttonStyle(.plain)
            .contextMenu {
                Button(role: .destructive) {
                    pendingDelete = account
                } label: {
                    Label("Удалить", systemImage: "trash")
                }
            }
            .steadCard()
        } else {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 12) {
                    GlyphTile(glyph: .cloud, tint: .blue, size: .sm)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Docker Hub")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundStyle(SteadColors.label)
                        Text("Не выполнен вход · docker.io")
                            .font(.system(size: 12.5))
                            .foregroundStyle(SteadColors.label2)
                    }
                    Spacer(minLength: 0)
                }
                Button("Войти в Docker Hub") {
                    path.append(.registry("docker.io"))
                }
                .buttonStyle(PrimaryButtonStyle())
            }
            .padding(14)
            .steadCard()
        }
    }
}

/// Форма реестра: адрес, логин, токен, «Без TLS (http)», сохранить/удалить.
struct RegistryFormScreen: View {
    @EnvironmentObject private var controller: EngineController
    @Binding var path: [AppRoute]
    /// `nil` — новый реестр; иначе адрес существующего (`docker.io`, `ghcr.io`, …).
    let existingDisplayHost: String?

    @State private var server = ""
    @State private var login = ""
    @State private var token = ""
    @State private var allowInsecure = false
    @State private var busy = false
    @State private var errorText: String?
    @State private var confirmDelete = false
    @State private var loaded = false

    private var existing: RegistryAccount? {
        guard let host = existingDisplayHost else { return nil }
        return controller.registryAccounts.first {
            $0.displayHost.caseInsensitiveCompare(host) == .orderedSame || $0.host.caseInsensitiveCompare(host) == .orderedSame
        }
    }

    private var isDockerHubTarget: Bool {
        existing?.isDockerHub == true || server.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "docker.io"
    }

    private var canSave: Bool {
        !server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !login.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !busy
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                PlainSectionLabel(text: isDockerHubTarget ? "Docker Hub" : "Реестр")
                VStack(spacing: 0) {
                    fieldRow(key: "Адрес") {
                        TextField("ghcr.io · 10.0.0.5:5000 · docker.io", text: $server)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .keyboardType(.URL)
                            .steadField()
                            .disabled(existing != nil || busy)
                    }
                    ListDivider()
                    fieldRow(key: "Логин") {
                        TextField("логин", text: $login)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .steadField()
                            .disabled(busy)
                    }
                    ListDivider()
                    fieldRow(key: "Токен или пароль", help: "registry-token") {
                        SecureField("••••1f2e", text: $token)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .steadField()
                            .disabled(busy)
                    }
                    ListDivider()
                    Toggle(isOn: Binding(get: { allowInsecure }, set: { value in
                        allowInsecure = value
                        Haptics.tap()
                    })) {
                        Text("Без TLS (http)")
                            .font(SteadFont.body)
                            .foregroundStyle(SteadColors.label)
                    }
                    .tint(SteadColors.green)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(minHeight: 46)
                    .disabled(busy)
                }
                .steadCard()

                if let errorText, !errorText.isEmpty {
                    Text(loc(errorText))
                        .font(SteadFont.caption)
                        .foregroundStyle(SteadColors.red)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 12)
                }

                Button {
                    save()
                } label: {
                    Text("Сохранить")
                }
                .buttonStyle(PrimaryButtonStyle(tint: canSave ? SteadColors.blue : SteadColors.bg4))
                .disabled(!canSave)
                .padding(.top, 18)

                if existing != nil {
                    Button(role: .destructive) {
                        confirmDelete = true
                    } label: {
                        Text("Удалить")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(SteadColors.red)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                    }
                    .disabled(busy)
                    .steadCard()
                    .padding(.top, 10)
                }
            }
            .padding(.horizontal, SteadMetrics.screenPadding)
            .padding(.top, 10)
            .padding(.bottom, 128)
        }
        .scrollIndicators(.hidden)
        .navigationTitle(existing == nil ? "Новый реестр" : "Реестр")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear(perform: loadInitial)
        .confirmationDialog("Удалить реестр?", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("Удалить", role: .destructive) {
                guard let account = existing else { return }
                if let error = controller.removeRegistryCredential(server: account.host) {
                    errorText = error
                } else {
                    pop()
                }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Вход будет удалён. Образы останутся на iPhone.")
        }
    }

    @ViewBuilder
    private func fieldRow<Content: View>(key: String, help: String? = nil, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(key)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(SteadColors.label2)
                if let help {
                    HelpBadge(help: help)
                }
                Spacer()
            }
            content()
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
    }

    private func loadInitial() {
        guard !loaded else { return }
        loaded = true
        if let account = existing {
            server = account.displayHost
            login = account.login
            allowInsecure = account.allowInsecure
            return
        }
        if let host = existingDisplayHost {
            server = host
        }
        allowInsecure = Self.isLocalRegistry(server)
    }

    /// Локальным реестрам http предлагаем сразу (политика та же, что в OCIKit).
    private static func isLocalRegistry(_ host: String) -> Bool {
        let lower = host.lowercased()
        if lower.hasPrefix("localhost") || lower.hasPrefix("127.") || lower.hasPrefix("10.")
            || lower.hasPrefix("192.168.") || lower.hasSuffix(".local") || lower.hasPrefix("[::1]") {
            return true
        }
        if lower.hasPrefix("172."), let octet = lower.split(separator: ".").dropFirst().first,
           let second = Int(octet), (16...31).contains(second) {
            return true
        }
        return false
    }

    private func save() {
        let serverText = server.trimmingCharacters(in: .whitespacesAndNewlines)
        let loginText = login.trimmingCharacters(in: .whitespacesAndNewlines)
        let tokenText = token.trimmingCharacters(in: .whitespacesAndNewlines)
        errorText = nil
        busy = true
        Haptics.tap()
        Task { @MainActor in
            let error = await controller.saveRegistryCredential(
                server: serverText,
                login: loginText,
                token: tokenText,
                allowInsecure: allowInsecure
            )
            busy = false
            if let error {
                errorText = error
                return
            }
            token = ""
            Haptics.success()
            pop()
        }
    }

    private func pop() {
        if !path.isEmpty { path.removeLast() }
    }
}
