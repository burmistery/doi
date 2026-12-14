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
/// сети. Модель и все тексты — в ядре (`OpenElsewhere`), экран только рисует.
struct OpenElsewhereView: View {
    let title: String
    let port: Int
    let deviceName: String

    @Environment(\.dismiss) private var dismiss
    @State private var presence = LocalNetwork.presence()
    /// Имя `.local`, если оно действительно резолвится: тогда его тоже можно
    /// назвать человеку. Нет — остаётся IP.
    @State private var localHost: String?
    @State private var copied = false
    @State private var showingHowTo = false

    private var model: OpenElsewhere {
        OpenElsewhere(port: port, presence: presence, deviceName: deviceName, localHost: localHost)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    Text(title)
                        .font(.headline)
                    switch model.access {
                    case let .network(url, qrCode, local):
                        networkSection(url: url, qrCode: qrCode, local: local)
                    case .noWifi:
                        noWifiSection
                    }
                    Button {
                        showingHowTo = true
                    } label: {
                        Label(L("open.elsewhere.how"), systemImage: "laptopcomputer")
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
                // Сеть могла смениться, пока шит закрывали: адрес — только из
                // Wi-Fi, поэтому состояние перечитываем при каждом открытии.
                presence = LocalNetwork.presence()
                // Резолв `.local` идёт через mDNS и может занять секунды: экран
                // показывается сразу, имя доезжает отдельно.
                guard let candidate = OpenElsewhere.localHostName(deviceName: deviceName) else { return }
                if await LocalHostResolver.resolves(candidate) {
                    localHost = candidate
                }
            }
        }
    }

    @ViewBuilder
    private func networkSection(url: String, qrCode: String, local: String?) -> some View {
        if let code = QRCode.image(for: qrCode) {
            Image(uiImage: code)
                .interpolation(.none)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: 220)
                .frame(maxWidth: .infinity)
                .accessibilityLabel(L("open.elsewhere.qr.label", qrCode))
        }
        VStack(alignment: .leading, spacing: 8) {
            Text(L("open.elsewhere.address"))
                .font(.caption)
                .foregroundStyle(SteadTheme.secondaryText)
            Text(url)
                .font(.body.monospaced())
                .textSelection(.enabled)
            Button {
                UIPasteboard.general.string = url
                copied = true
            } label: {
                Label(copied ? L("common.copied") : L("open.elsewhere.address.copy"), systemImage: "doc.on.doc")
            }
            .buttonStyle(.borderedProminent)
        }
        Text(coreText(OpenElsewhere.hint(deviceName: deviceName)))
            .font(.footnote)
            .foregroundStyle(SteadTheme.secondaryText)
        if let local {
            LabeledContent(L("open.elsewhere.by.name"), value: local)
                .font(.footnote)
        }
    }

    private var noWifiSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(L("open.elsewhere.unreachable"), systemImage: "wifi.slash")
                .font(.headline)
                .foregroundStyle(SteadTheme.attention)
            Text(coreText(OpenElsewhere.noWifiMessage))
                .font(.footnote)
                .foregroundStyle(SteadTheme.secondaryText)
            LabeledContent(L("open.elsewhere.this.phone"), value: model.address)
                .font(.footnote)
        }
    }
}

/// Короткая инструкция «Как открыть с ноутбука»: три шага, без сервера.
struct OpenFromLaptopView: View {
    let port: Int
    let deviceName: String
    let presence: DevicePresence

    @Environment(\.dismiss) private var dismiss

    private var address: String {
        OpenElsewhere(port: port, presence: presence, deviceName: deviceName).address
    }

    private var steps: [OpenElsewhere.Step] {
        OpenElsewhere.steps(address: address, deviceName: deviceName)
    }

    var body: some View {
        NavigationStack {
            List {
                Section(L("open.elsewhere.address")) {
                    Text(address)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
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
