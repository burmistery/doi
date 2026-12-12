// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import SwiftUI
import SteadCore

struct CatalogView: View {
    @Environment(AppModel.self) private var model
    @State private var showingAddService = false
    @State private var editing: CatalogService?
    @State private var pendingDelete: CatalogService?

    var body: some View {
        List {
            containersSection
            imagesSection

            if !model.customServices.isEmpty {
                Section("Мои сервисы") {
                    ForEach(model.customServices) { service in
                        HStack(spacing: 8) {
                            NavigationLink {
                                ServiceDetailView(service: service)
                            } label: {
                                row(for: service)
                            }
                            controls(for: service)
                        }
                        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                            Button(role: .destructive) {
                                pendingDelete = service
                            } label: {
                                Label("Удалить", systemImage: "trash")
                            }
                            Button {
                                editing = service
                            } label: {
                                Label("Изменить", systemImage: "square.and.pencil")
                            }
                            .tint(.blue)
                            .disabled(model.isRunning(serviceID: service.id))
                        }
                    }
                }
            } else if model.allServices.isEmpty {
                Section {
                    Text("Сервисов пока нет. Нажми «+», чтобы добавить свой: достаточно имени образа.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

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
                            HStack(spacing: 8) {
                                NavigationLink {
                                    ServiceDetailView(service: service)
                                } label: {
                                    row(for: service)
                                }
                                controls(for: service)
                            }
                        }
                    }
                }
            }

            if let phase = model.enginePhase, model.engineState != .ready {
                Section {
                    HStack(spacing: 8) {
                        ProgressView()
                        Text(phase)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .refreshable { await model.refreshEngineState() }
        .task { await model.refreshEngineState() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showingAddService = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Добавить сервис")
            }
        }
        .sheet(isPresented: $showingAddService) {
            ServiceFormView()
        }
        .sheet(item: $editing) { service in
            ServiceFormView(editing: service)
        }
        .confirmationDialog(
            "Удалить сервис?",
            isPresented: Binding(
                get: { pendingDelete != nil },
                set: { if !$0 { pendingDelete = nil } }
            ),
            titleVisibility: .visible,
            presenting: pendingDelete
        ) { service in
            Button("Удалить", role: .destructive) {
                model.deleteCustomService(id: service.id)
                pendingDelete = nil
            }
            Button("Отмена", role: .cancel) { pendingDelete = nil }
        } message: { service in
            Text("\(service.title) исчезнет из списка. Данные в томах останутся в госте.")
        }
    }

    // MARK: - Верх списка: что реально работает

    private var containersSection: some View {
        Section("Контейнеры") {
            if model.sortedContainers.isEmpty {
                Text("Ни одного контейнера")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(model.sortedContainers, id: \.id) { container in
                if let service = model.allServices.first(where: { "stead-\($0.id)" == container.displayName }) {
                    NavigationLink {
                        ServiceDetailView(service: service)
                    } label: {
                        containerRow(container)
                    }
                } else {
                    containerRow(container)
                }
            }
        }
    }

    private func containerRow(_ container: ContainerSummary) -> some View {
        HStack(spacing: 10) {
            Circle()
                .fill(container.state.isRunning ? Color.green : Color.secondary.opacity(0.35))
                .frame(width: 9, height: 9)
            VStack(alignment: .leading, spacing: 2) {
                Text(container.displayName)
                    .font(.body.weight(.medium))
                Text(container.status ?? "")
                    .font(.caption2)
                    .foregroundStyle(container.state.isRunning ? Color.green : Color.secondary)
            }
            Spacer()
            Text(String(container.id.prefix(8)))
                .font(.caption2.monospaced())
                .foregroundStyle(.tertiary)
        }
    }

    private var imagesSection: some View {
        Section("Образы") {
            if model.images.isEmpty {
                Text("Образов нет — они появятся после первого запуска")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(model.images, id: \.id) { image in
                VStack(alignment: .leading, spacing: 2) {
                    Text(image.repoTags.first.map(shortReference) ?? "<none>")
                        .font(.callout.monospaced())
                        .lineLimit(1)
                    Text(ByteCountFormatter.string(fromByteCount: image.sizeBytes, countStyle: .file))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// `docker.io/library/nginx:alpine` → `nginx:alpine`; полное имя остаётся
    /// в подсказке, чтобы реестр не терялся.
    private func shortReference(_ tag: String) -> String {
        tag
            .replacingOccurrences(of: "docker.io/library/", with: "")
            .replacingOccurrences(of: "docker.io/", with: "")
    }

    /// Кнопка запуска/остановки прямо в строке сервиса, без текста.
    @ViewBuilder
    private func controls(for service: CatalogService) -> some View {
        if model.isStopping(serviceID: service.id) || model.busyServiceID == service.id {
            ProgressView()
                .controlSize(.small)
                .frame(width: 28)
        } else if model.isRunning(serviceID: service.id) {
            Button {
                Task { await model.stopService(service) }
            } label: {
                Image(systemName: "stop.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.red)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Остановить \(service.title)")
        } else {
            Button {
                Task { await model.startService(service) }
            } label: {
                Image(systemName: "play.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.green)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel("Запустить \(service.title)")
            .disabled(model.busyServiceID != nil || model.isStopping(serviceID: service.id) || model.engineState != .ready)
        }
    }

    private func row(for service: CatalogService) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(service.title)
                    .font(.body.weight(.medium))
                if model.isRunning(serviceID: service.id) {
                    Circle().fill(.green).frame(width: 7, height: 7)
                }
                if model.isStopping(serviceID: service.id) {
                    ProgressView().controlSize(.mini)
                }
            }
            Text(service.summary)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            if service.origin == .custom {
                Text("свой")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tint)
            }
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

            Section("Логи") {
                NavigationLink("Движок и Docker") { LogsView() }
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
    @Environment(\.dismiss) private var dismiss
    @State private var showingDelete = false
    @State private var showingEdit = false

    var body: some View {
        List {
            Section("Образ") {
                LabeledContent("Имя", value: service.imageReference)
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
                    Button(role: .destructive) {
                        Task { await model.stopService(service) }
                    } label: {
                        HStack(spacing: 8) {
                            Text(model.isStopping(serviceID: service.id) ? "Останавливаю…" : "Остановить")
                            if model.isStopping(serviceID: service.id) {
                                ProgressView().controlSize(.small)
                            }
                        }
                    }
                    .disabled(model.isStopping(serviceID: service.id))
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
                    .disabled(model.busyServiceID != nil || model.isStopping(serviceID: service.id) || model.engineState != .ready)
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

            if model.runningService(for: service) != nil {
                Section("Логи") {
                    NavigationLink("Логи сервиса") { ServiceLogsView(service: service) }
                }
            }

            if service.origin == .custom {
                Section {
                    Button {
                        showingEdit = true
                    } label: {
                        Label("Изменить настройки", systemImage: "square.and.pencil")
                    }
                    .disabled(model.isRunning(serviceID: service.id))
                } footer: {
                    if model.isRunning(serviceID: service.id) {
                        Text("Пока контейнер запущен, настройки не меняются: останови его, чтобы отредактировать.")
                    }
                }
            }

            if service.origin == .custom {
                Section {
                    Button(role: .destructive) {
                        showingDelete = true
                    } label: {
                        Label("Удалить сервис", systemImage: "trash")
                    }
                } footer: {
                    Text("Удаляется только запись о сервисе, данные в томах остаются в госте.")
                }
            }

        }
        .navigationTitle(service.title)
        .alert("Удалить сервис?", isPresented: $showingDelete) {
            Button("Отмена", role: .cancel) {}
            Button("Удалить", role: .destructive) {
                model.deleteCustomService(id: service.id)
                dismiss()
            }
        } message: {
            Text("Запись исчезнет из списка. Данные в томах останутся в госте.")
        }
        .sheet(isPresented: $showingEdit) {
            ServiceFormView(editing: service)
        }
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

/// Логи движка и Docker — отдельный экран, а не главный список.
///
/// Разделены намеренно: «Движок» отвечает на вопрос «как загружаются QEMU,
/// Alpine и dockerd», «Docker» — «что приложение просит у демона и что он
/// отвечает». Смешивать их в одном потоке бесполезно: у них разный ритм и
/// разный адресат.
struct LogsView: View {
    @Environment(AppModel.self) private var model
    @State private var tab = Tab.engine
    @State private var engineLines: [String] = []
    @State private var consoleLines: [String] = []
    @State private var qemuLines: [String] = []
    @State private var dockerLines: [String] = []
    @State private var guestDockerLines: [String] = []
    @State private var apiLines: [String] = []

    enum Tab: String, CaseIterable {
        case engine = "Движок"
        case docker = "Docker"
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Раздел", selection: $tab) {
                ForEach(Tab.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal)
            .padding(.vertical, 8)

            List {
                switch tab {
                case .engine:
                    section("Шаги запуска", engineLines)
                    section("QEMU (stderr)", qemuLines)
                    section("Консоль гостя", consoleLines)
                case .docker:
                    section("Запросы приложения к Docker", apiLines)
                    section("dockerd в госте", guestDockerLines)
                }
            }
            .listStyle(.plain)
        }
        .navigationTitle("Логи")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    refresh()
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("Обновить")
            }
            ToolbarItem(placement: .topBarTrailing) {
                Button("Повторить запуск") { Task { await model.restart(); refresh() } }
                    .disabled(model.isPreparingGuest)
            }
        }
        .task { refresh() }
    }

    @ViewBuilder
    private func section(_ title: String, _ lines: [String]) -> some View {
        Section(title) {
            if lines.isEmpty {
                Text("пусто")
                    .foregroundStyle(.secondary)
                    .font(.footnote)
            } else {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    Text(line)
                        .font(.caption2.monospaced())
                        .textSelection(.enabled)
                }
            }
        }
    }

    private func refresh() {
        engineLines = Array(model.launchLog.suffix(200))
        qemuLines = model.engineLogTail()
        consoleLines = model.guestConsoleTail()
        model.refreshDockerLog()
        apiLines = model.dockerAPILog
        guestDockerLines = model.guestDockerLogTail()
    }
}

/// Логи одного сервиса: то, что контейнер печатает в stdout/stderr.
struct ServiceLogsView: View {
    let service: CatalogService
    @Environment(AppModel.self) private var model
    @State private var text = "загружаю…"

    var body: some View {
        ScrollView {
            Text(text)
                .font(.caption2.monospaced())
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding()
        }
        .navigationTitle(service.title)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await reload() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .accessibilityLabel("Обновить")
            }
        }
        .task { await reload() }
    }

    private func reload() async {
        text = await model.loadServiceLogs(for: service)
    }
}