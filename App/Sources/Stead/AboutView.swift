// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SteadCore
import SwiftUI
import UIKit

/// «О программе»: версия программы, Docker, Alpine и QEMU.
///
/// Все значения доступны без запущенной среды: программа — из `build-info.json`
/// (генерирует сборка), Alpine — из отметки гостевого образа, QEMU — константа
/// QEMU-прослойки. Docker — из ответа демона `GET /version`; если движок
/// выключен, показываем последнюю известную версию (она сохраняется), а если
/// её ещё не узнавали — «не запущен».
struct AboutView: View {
    @Environment(AppModel.self) private var model
    @State private var copied = false

    private var info: BuildInfo { model.buildInfo }

    private var programLine: String {
        L(
            "about.program.value",
            info.version.isEmpty ? "—" : info.version,
            info.build.isEmpty ? "—" : info.build
        )
    }

    private var programDetail: String {
        [info.date, info.sha].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var alpineText: String {
        guard let alpine = info.alpine, !alpine.isEmpty else { return "—" }
        return alpine
    }

    private var dockerText: String {
        if let current = model.dockerVersion, !current.isEmpty { return current }
        if let last = model.lastKnownDockerVersion, !last.isEmpty { return last }
        return L("about.not.running")
    }

    private var qemuText: String {
        let version = QEMUEngineHost.qemuVersion
        return version.isEmpty ? "—" : version
    }

    private var copyLine: String {
        info.summaryLine(docker: dockerText, alpine: alpineText, qemu: qemuText)
    }

    var body: some View {
        List {
            Section {
                LabeledContent {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(programLine)
                            .multilineTextAlignment(.trailing)
                        if !programDetail.isEmpty {
                            Text(programDetail)
                                .font(.caption2)
                                .foregroundStyle(SteadTheme.secondaryText)
                        }
                    }
                } label: {
                    Label(L("about.program"), systemImage: "info.circle")
                }
                LabeledContent {
                    Text(dockerText)
                } label: {
                    Label(L("about.docker"), systemImage: "shippingbox")
                }
                Text(L(
                    "about.docker.resources",
                    GuestResources.gigabytes(GuestResources.fixedMemoryMB),
                    GuestResources.fixedCPUCount
                ))
                .font(.footnote)
                .foregroundStyle(SteadTheme.secondaryText)
                LabeledContent {
                    Text(alpineText)
                } label: {
                    Label(L("about.alpine"), systemImage: "mountain.2")
                }
                LabeledContent {
                    Text(qemuText)
                } label: {
                    Label(L("about.qemu"), systemImage: "cpu")
                }
                Button {
                    UIPasteboard.general.string = copyLine
                    copied = true
                } label: {
                    Label(
                        copied ? L("about.copied") : L("about.copy"),
                        systemImage: copied ? "checkmark" : "doc.on.doc"
                    )
                }
            }
        }
        .navigationTitle(L("about.title"))
        .navigationBarTitleDisplayMode(.inline)
    }
}
