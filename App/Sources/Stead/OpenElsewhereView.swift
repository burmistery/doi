// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import CoreImage
import SwiftUI
import UIKit
import SteadCore

#if canImport(Darwin)
import Darwin
#endif

/// «Открыть на другом устройстве»: адрес сервиса, QR-код и честная граница
/// сети. Модель и все тексты — в ядре (`OpenElsewhere`, `ServiceEndpoints`),
/// экран только рисует.
///
/// QR-код показывается, когда есть адрес, по которому другое устройство
/// действительно может подключиться: Wi-Fi, точка доступа или последний
/// известный адрес такой сети. Мобильная сеть адресом для подключения не
/// считается, и её IP на экране не появляется: владелец (14.12) — «Почему в
/// адресе телефона указано 2 IP? Мы можем только по Wi-Fi/точке доступа
/// подключиться». Если локального адреса нет, вместо кода — строка «подключитесь
/// к Wi-Fi или включите точку доступа».
struct OpenElsewhereView: View {
    let title: String
    let port: Int
    let deviceName: String

    @Environment(\.dismiss) private var dismiss
    @State private var presence = LocalNetwork.presence()
    /// Последний известный адрес: без сети QR-код остаётся на экране.
    @State private var lastKnown = LocalNetwork.lastKnownRoutes()
    /// Имя `.local`, если оно действительно резолвится: тогда его тоже можно
    /// назвать человеку. Нет — остаётся IP.
    @State private var localHost: String?
    /// Какой адрес только что скопирован: подпись кнопки меняется на месте.
    @State private var copied: String?
    @State private var showingHowTo = false

    private var model: OpenElsewhere {
        OpenElsewhere(
            port: port,
            presence: presence,
            deviceName: deviceName,
            localHost: localHost,
            lastKnown: lastKnown
        )
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(title)
                        .font(.headline)
                    qrSection
                    addressSection
                    warningSection
                    allAddressesSection
                    Text(coreText(OpenElsewhere.hint(deviceName: deviceName)))
                        .font(.footnote)
                        .foregroundStyle(SteadTheme.secondaryText)
                    if let local = model.localHostURL {
                        LabeledContent(L("open.elsewhere.by.name"), value: local)
                            .font(.footnote)
                    }
                    Button {
                        showingHowTo = true
                    } label: {
                        Label(L("open.elsewhere.how"), systemImage: "network")
                    }
                }
                .padding(20)
            }
            .navigationTitle(L("open.elsewhere.title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("common.done")) { dismiss() }
                }
            }
            .sheet(isPresented: $showingHowTo) {
                OpenFromLaptopView(port: port, deviceName: deviceName, presence: presence)
            }
            .task {
                // Сеть могла смениться, пока шит закрывали: адреса перечитываем
                // при каждом открытии — вместе с последним известным.
                presence = LocalNetwork.presence()
                lastKnown = LocalNetwork.lastKnownRoutes()
                // Резолв `.local` идёт через mDNS и может занять секунды: экран
                // показывается сразу, имя доезжает отдельно.
                guard let candidate = OpenElsewhere.localHostName(deviceName: deviceName) else { return }
                if await LocalHostResolver.resolves(candidate) {
                    localHost = candidate
                }
            }
        }
    }

    /// QR-код: единственный адрес, который видят другие устройства.
    @ViewBuilder
    private var qrSection: some View {
        if let qrCode = model.qrCode, let image = QRCode.image(for: qrCode) {
            Image(uiImage: image)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: 220)
                .frame(maxWidth: .infinity)
                .accessibilityLabel(L("open.elsewhere.qr.label", qrCode))
        }
    }

    /// Два адреса подписями: этот iPhone и другие устройства. Копируются оба.
    private var addressSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            addressRow(
                title: L("open.elsewhere.local.title"),
                value: model.endpoints.localLabel,
                copyable: true
            )
            addressRow(
                title: L("open.elsewhere.other.title"),
                value: model.endpoints.shareLabel ?? L("open.elsewhere.other.none"),
                copyable: model.endpoints.shareLabel != nil
            )
        }
    }

    private func addressRow(title: String, value: String, copyable: Bool) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.caption)
                .foregroundStyle(SteadTheme.secondaryText)
            HStack(spacing: 8) {
                Text(value)
                    .font(.body.monospaced())
                    .textSelection(.enabled)
                if copyable {
                    Button {
                        UIPasteboard.general.string = value
                        copied = value
                    } label: {
                        Image(systemName: copied == value ? "checkmark" : "doc.on.doc")
                            .font(.footnote)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(
                        copied == value ? L("common.copied") : L("open.elsewhere.address.copy")
                    )
                }
            }
        }
    }

    /// Почему код может не сработать: та же сеть, точка доступа, последний
    /// известный адрес. Предупреждение не прячет QR — оно его объясняет.
    private var warningSection: some View {
        Label {
            Text(coreText(model.warning))
                .font(.footnote)
        } icon: {
            Image(systemName: warningSymbol)
        }
        .foregroundStyle(model.endpoints.isLive && model.endpoints.share != nil
                         ? SteadTheme.secondaryText
                         : SteadTheme.attention)
    }

    private var warningSymbol: String {
        guard model.endpoints.isLive, model.endpoints.share != nil else {
            return "exclamationmark.triangle"
        }
        return "wifi"
    }

    /// Если адресов несколько (Wi-Fi и точка доступа) — в подробностях все.
    @ViewBuilder
    private var allAddressesSection: some View {
        if model.endpoints.hosts.count > 1 {
            VStack(alignment: .leading, spacing: 6) {
                Text(L("open.elsewhere.all.title"))
                    .font(.caption)
                    .foregroundStyle(SteadTheme.secondaryText)
                ForEach(model.endpoints.hosts, id: \.address) { host in
                    LabeledContent(coreText(host.kind.title), value: host.label(port: port))
                        .font(.footnote)
                        .textSelection(.enabled)
                }
            }
        }
    }
}

/// Короткая инструкция «Как открыть с другого устройства»: три шага, без сервера.
///
/// Адрес здесь показывается **без порта**: порт свой у каждого контейнера, и в
/// общей инструкции он был бы чужой (владелец: «указан адрес уже с портом, хотя
/// порт может быть любой»). Где искать порт — сказано отдельной подписью.
struct OpenFromLaptopView: View {
    let port: Int
    let deviceName: String
    let presence: DevicePresence

    @Environment(\.dismiss) private var dismiss

    /// `http://<ip>` без порта; nil — локальной сети нет.
    private var address: String? {
        OpenElsewhere(
            port: port,
            presence: presence,
            deviceName: deviceName,
            lastKnown: LocalNetwork.lastKnownRoutes()
        ).hostAddress
    }

    private var steps: [OpenElsewhere.Step] {
        OpenElsewhere.steps(
            address: address ?? L("open.elsewhere.other.none"),
            deviceName: deviceName
        )
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let address {
                        Text(address)
                            .font(.body.monospaced())
                            .textSelection(.enabled)
                    } else {
                        Text(L("open.elsewhere.other.none"))
                            .foregroundStyle(SteadTheme.secondaryText)
                    }
                } header: {
                    Text(L("open.elsewhere.address"))
                } footer: {
                    Text(L("open.elsewhere.port.note"))
                }
                Section(L("open.elsewhere.steps")) {
                    ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                        VStack(alignment: .leading, spacing: 4) {
                            Text("\(index + 1). \(coreText(step.title))")
                                .font(.headline)
                            Text(coreText(step.detail))
                                .font(.footnote)
                                .foregroundStyle(SteadTheme.secondaryText)
                        }
                        .padding(.vertical, 2)
                    }
                }
                Section {
                    Text(L("open.elsewhere.explain"))
                        .font(.footnote)
                        .foregroundStyle(SteadTheme.secondaryText)
                }
            }
            .navigationTitle(L("open.elsewhere.how"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(L("common.done")) { dismiss() }
                }
            }
        }
    }
}

/// QR-код из строки: генерируется на телефоне системным CoreImage, без сети
/// и без сторонних библиотек.
enum QRCode {
    static func image(for text: String, scale: CGFloat = 10) -> UIImage? {
        guard let data = text.data(using: .utf8), !data.isEmpty else { return nil }
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(data, forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let context = CIContext()
        guard let image = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: image)
    }
}

/// Резолвится ли имя в локальной сети: `<имя>.local` система публикует сама,
/// но не всегда — тогда имя не показываем и оставляем IP.
enum LocalHostResolver {
    static func resolves(_ host: String) async -> Bool {
        await Task.detached(priority: .utility) { resolvesNow(host) }.value
    }

    private static func resolvesNow(_ host: String) -> Bool {
        var hints = addrinfo(
            ai_flags: AI_ADDRCONFIG,
            ai_family: AF_INET,
            ai_socktype: SOCK_STREAM,
            ai_protocol: 0,
            ai_addrlen: 0,
            ai_canonname: nil,
            ai_addr: nil,
            ai_next: nil
        )
        var result: UnsafeMutablePointer<addrinfo>?
        let status = getaddrinfo(host, nil, &hints, &result)
        if result != nil { freeaddrinfo(result) }
        return status == 0
    }
}
