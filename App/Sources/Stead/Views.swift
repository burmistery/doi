// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI
import SteadCore

struct CatalogView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        List {
            if let error = model.loadError {
                Section {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }

            ForEach(CatalogService.Category.allCases, id: \.self) { category in
                let services = model.catalog.services.filter { $0.category == category }
                if !services.isEmpty {
                    Section(category.title) {
                        ForEach(services) { service in
                            NavigationLink {
                                ServiceDetailView(service: service)
                            } label: {
                                row(for: service)
                            }
                        }
                    }
                }
            }

            if !model.running.isEmpty {
                Section("Запущено") {
                    ForEach(model.running) { item in
                        if let url = item.url {
                            Link(destination: url) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(item.title).font(.body.weight(.medium))
                                    Text(url.absoluteString)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                }
                            }
                        } else {
                            Text(item.title)
                        }
                    }
                }
            }

            Section("Запуск") {
                if let phase = model.enginePhase {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(phase)
                            .font(.footnote.monospaced())
                            .foregroundStyle(.secondary)
                    }
                }
                ForEach(Array(model.launchLog.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                }
                Button("Повторить") { Task { await model.restart() } }
                    .disabled(model.isPreparingGuest)
            }
        }
    }

    private func row(for service: CatalogService) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(service.title)
                .font(.body.weight(.medium))
            Text(service.summary)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            HStack(spacing: 12) {
                Label("\(service.memoryLimitMB) МБ", systemImage: "memorychip")
                if let port = service.ports.first {
                    Label(port, systemImage: "network")
                }
            }
            .font(.caption2)
            .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 2)
    }
}

extension CatalogService.Category {
    var title: String {
        switch self {
        case .diagnostics: return "Диагностика"
        case .files: return "Файлы"
        case .data: return "Данные"
        case .web: return "Веб"
        case .app: return "Приложения"
        }
    }
}

struct DiagnosticsView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        List {
            Section("Что видит приложение") {
                if model.diagnostics.isEmpty {
                    Text("ещё не собиралось")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(model.diagnostics.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.footnote.monospaced())
                            .textSelection(.enabled)
                    }
                }
            }

            Section {
                Button("Собрать заново") { model.runDiagnostics() }
                Button("Удалить распакованное", role: .destructive) { model.resetGuest() }
            } footer: {
                Text("Удаление заставляет приложение распаковать образ среды с нуля — это и есть повторная попытка.")
            }

            Section("Среда") {
                LabeledContent("Состояние", value: model.guestStatus)
            }

            if !model.running.isEmpty {
                Section("Запущенные сервисы") {
                    ForEach(model.running) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(item.title)  \(item.shortContainerID)")
                                .font(.callout.monospaced())
                            Text(item.url?.absoluteString ?? "порт не опубликован")
                                .font(.caption.monospaced())
                                .foregroundStyle(item.url == nil ? .secondary : .primary)
                        }
                    }
                }
            }

            Section("Docker API") {
                if model.dockerAPILog.isEmpty {
                    Text("пока пусто: запросов к демону не было")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(Array(model.dockerAPILog.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.caption2.monospaced())
                            .textSelection(.enabled)
                    }
                }
                Button("Обновить лог") { model.refreshDockerLog() }
            }
        }
        .navigationTitle("Диагностика")
        .onAppear {
            model.runDiagnostics()
            model.refreshDockerLog()
        }
    }
}

struct ServiceDetailView: View {
    let service: CatalogService
    @Environment(AppModel.self) private var model
    @Environment(\.openURL) private var openURL

    var body: some View {
        List {
            Section("Образ") {
                LabeledContent("Имя", value: service.image)
                LabeledContent("Память", value: "\(service.memoryLimitMB) МБ")
                LabeledContent("Порты", value: service.ports.joined(separator: ", "))
            }

            Section("Запуск") {
                if let running = model.runningService(for: service) {
                    LabeledContent("Контейнер", value: running.shortContainerID)
                    if let url = running.url {
                        Button {
                            openURL(url)
                        } label: {
                            Label("Открыть \(url.absoluteString)", systemImage: "safari")
                        }
                    }
                    Button("Остановить", role: .destructive) {
                        Task { await model.stopService(service) }
                    }
                } else {
                    Button {
                        Task { await model.startService(service) }
                    } label: {
                        HStack(spacing: 8) {
                            Text("Запустить")
                            if model.busyServiceID == service.id {
                                ProgressView()
                            }
                        }
                    }
                    .disabled(model.busyServiceID != nil || model.engineState != .ready)
                }

                if let error = model.serviceError {
                    Text(error)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }

            if !service.volumes.isEmpty {
                Section("Тома") {
                    ForEach(service.volumes, id: \.self) { volume in
                        Text(volume).font(.callout.monospaced())
                    }
                }
            }

            Section("Доступ") {
                Text(accessText)
                Text("Публикация в локальную сеть включается отдельно и требует разрешения iOS.")
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle(service.title)
    }

    /// Адрес показывается только после того, как порт реально проброшен:
    /// до этого `127.0.0.1` отвечает отказом, и ссылка была бы обманом.
    private var accessText: String {
        if let url = model.runningService(for: service)?.url {
            return "Сервис доступен на этом телефоне по адресу \(url.absoluteString)."
        }
        if let port = expectedHostPort {
            return "После запуска сервис будет доступен по адресу http://127.0.0.1:\(port)."
        }
        return "У сервиса нет портов: он не публикует сеть."
    }

    private var expectedHostPort: Int? {
        (try? PortMapping.parse(service.ports.first ?? ""))?.hostPort
    }
}

struct ResourcesView: View {
    @Environment(AppModel.self) private var model
    @State private var memoryMB: Double = 2048
    @State private var cpus: Double = 2
    @State private var showingWarning = false

    var body: some View {
        Form {
            Section("Память среды") {
                Slider(value: $memoryMB, in: 1024...3072, step: 256) {
                    Text("Память")
                } minimumValueLabel: {
                    Text("1 ГБ").font(.caption2)
                } maximumValueLabel: {
                    Text("3 ГБ").font(.caption2)
                }
                LabeledContent("Выбрано", value: "\(Int(memoryMB)) МБ")
            }

            Section("Ядра") {
                Stepper("\(Int(cpus)) ядра", value: $cpus, in: 1...4)
            }

            Section {
                Text("Изменение ресурсов пересоздаёт среду: повторный запуск займёт около двух минут, данные сервисов сохранятся.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("Применить") {
                    showingWarning = true
                }
            }
        }
        .navigationTitle("Ресурсы")
        .alert("Перезапустить среду?", isPresented: $showingWarning) {
            Button("Отмена", role: .cancel) {}
            Button("Перезапустить", role: .destructive) {
                model.changeResources(memoryMB: Int(memoryMB), cpus: Int(cpus))
            }
        } message: {
            Text("Среда загрузится заново. Запущенные сервисы будут перезапущены, тома и образы останутся на месте.")
        }
    }
}