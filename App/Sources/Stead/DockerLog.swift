// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation
import SteadCore
import os

/// Пишет каждый запрос к Docker API в файл и в syslog.
///
/// Зачем: на телефоне не видно ни команды, ни ответа демона, и «сервис не
/// открывается» одинаково выглядит при любой причине. Здесь фиксируется ровно
/// то, что приложение отправило (`→ POST /containers/create?name=...`) и что
/// демон ответил (`← 201`, тело ошибки), с длительностью — по ней видно, что
/// образ качается, а не висит.
final class LoggingDockerTransport: DockerTransport {
    private let inner: DockerTransport
    private let fileURL: URL?
    /// Общая на все экземпляры: журнал один, и его чистка на старте идёт
    /// параллельно записи первых запросов.
    private static let lock = NSLock()
    private static let logger = Logger(subsystem: "dev.stead.app", category: "docker")

    init(inner: DockerTransport, fileURL: URL?) {
        self.inner = inner
        self.fileURL = fileURL
    }

    func send(_ request: DockerRequest) async throws -> DockerResponse {
        let query = request.query.isEmpty
            ? ""
            : "?" + request.query
                .sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" }
                .joined(separator: "&")
        let body = request.body.flatMap { String(data: $0, encoding: .utf8) }
        // Значения переменных среды в телах не пишем: видно имена, не пароли.
        let shown = body.map { Self.oneLine(LogMasking.maskEnvironment(in: $0, marker: L("log.masked")), limit: 400) }
        record("→ \(request.method) \(request.path)\(query)\(shown.map { " " + $0 } ?? "")")

        let started = Date()
        do {
            let response = try await inner.send(request)
            let seconds = Date().timeIntervalSince(started)
            let full = String(decoding: response.body, as: UTF8.self)
            let text = Self.oneLine(LogMasking.maskEnvironment(in: full, marker: L("log.masked")), limit: 800)
            record(String(format: "← %d за %.1f с %@", response.status, seconds, text))
            return response
        } catch {
            record("✗ \(request.method) \(request.path): \(error)")
            throw error
        }
    }

    /// Потоковая отправка: прогресс скачивания идёт через тот же транспорт, а
    /// в лог пишем итог, чтобы не забивать файл сотнями строк прогресса.
    func stream(
        _ request: DockerRequest,
        onChunk: @escaping @Sendable (Data) -> Void
    ) async throws -> DockerResponse {
        record("→ \(request.method) \(request.path) (поток)")
        let started = Date()
        do {
            let response = try await inner.stream(request, onChunk: onChunk)
            let seconds = Date().timeIntervalSince(started)
            record(String(format: "← %d за %.1f с (поток, %d байт)", response.status, seconds, response.body.count))
            return response
        } catch {
            record("✗ \(request.method) \(request.path): \(error)")
            throw error
        }
    }

    /// Отправка файла идёт через внутренний транспорт **потоком с диска**:
    /// раньше этот метод не был переопределён, и протокольная заглушка читала
    /// весь архив (сотни мегабайт) в `Data` на телефоне — память и время
    /// уходили в никуда, а прогресса не было. Здесь только запись итога в лог.
    func sendFile(_ request: DockerRequest, from url: URL) async throws -> DockerResponse {
        try await sendFile(request, from: url, onUpload: { _, _ in }, onResponseChunk: { _ in })
    }

    func sendFile(
        _ request: DockerRequest,
        from url: URL,
        onUpload: @escaping @Sendable (Int64, Int64) -> Void,
        onResponseChunk: @escaping @Sendable (Data) -> Void
    ) async throws -> DockerResponse {
        let query = request.query.isEmpty
            ? ""
            : "?" + request.query.sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" }.joined(separator: "&")
        record("→ \(request.method) \(request.path)\(query) (file \(url.lastPathComponent))")
        let started = Date()
        do {
            let response = try await inner.sendFile(
                request, from: url, onUpload: onUpload, onResponseChunk: onResponseChunk
            )
            let seconds = Date().timeIntervalSince(started)
            let text = Self.oneLine(String(decoding: response.body, as: UTF8.self), limit: 800)
            record(String(format: "← %d in %.1f s (file) %@", response.status, seconds, text))
            return response
        } catch {
            record("✗ \(request.method) \(request.path): \(error)")
            throw error
        }
    }

    /// Файл лога рядом с гостевыми образами: его видно на экране диагностики
    /// и можно забрать через `pymobiledevice3 apps pull`.
    static func logURL() -> URL? {
        GuestImage.guestDirectory()?.appendingPathComponent("docker-api.log")
    }

    /// Последние строки для экрана диагностики.
    ///
    /// Строки маскируются ещё раз при чтении: файл мог быть дописан до чистки
    /// (или чистка не удалась), а экран «Логи» показывать секрет не должен ни
    /// при каком порядке событий. Маскирование идемпотентно, поэтому по
    /// очищенному файлу это ничего не меняет.
    static func tail(lines: Int) -> [String] {
        guard let url = logURL() else { return [] }
        return FileTail.lines(of: url, lines: lines)
            .map { LogMasking.maskEnvironment(in: $0, marker: L("log.masked")) }
    }

    /// Чистит накопленный журнал на старте приложения.
    ///
    /// Маскирование работает при записи, но файл дописывается с конца: то, что
    /// попало в него до маскирования, лежит открытым текстом — и на диске
    /// телефона, и на экране «Логи». `LogScrubber` переписывает файл целиком.
    /// Ошибка чистки журнал не роняет: она пишется в syslog и всё, а экран
    /// закрыт вторым слоем — маскированием в `tail`.
    static func scrubAccumulated() {
        guard let url = logURL() else { return }
        lock.lock()
        defer { lock.unlock() }
        do {
            let changed = try LogScrubber.scrubFile(at: url, marker: L("log.masked"))
            if changed > 0 {
                logger.notice("журнал запросов: скрыто значений окружения в строках \(changed)")
            }
        } catch {
            logger.error("журнал запросов не очищен: \(error, privacy: .public)")
        }
    }

    private func record(_ line: String) {
        // Приватный уровень: в syslog видно, что запрос был, а тело — нет.
        // Тело уже с вырезанными значениями среды, но лишний слой не мешает:
        // syslog читают не только свои глаза.
        Self.logger.notice("\(line, privacy: .private)")
        guard let fileURL else { return }
        let stamped = "\(Self.stamp()) \(line)\n"
        Self.lock.lock()
        defer { Self.lock.unlock() }
        guard let data = stamped.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: fileURL.path),
           let handle = try? FileHandle(forWritingAtPath: fileURL.path) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data)
        } else {
            try? data.write(to: fileURL)
        }
    }

    private static func stamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        return formatter.string(from: Date())
    }

    /// Одна строка: тела ответов приходят JSON-ом в несколько строк.
    private static func oneLine(_ text: String, limit: Int) -> String {
        let flattened = text
            .replacingOccurrences(of: "\r", with: " ")
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: " ⏎ ")
        return flattened.count > limit ? String(flattened.prefix(limit)) + "…" : flattened
    }
}