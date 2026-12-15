// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Создание контейнера с именем, которое могло остаться от прошлой попытки.
///
/// `docker create` отвечает 409 Conflict, если контейнер с таким именем уже
/// есть. Раньше хост удалял старый контейнер только по id из привязки:
/// потерянная привязка или таймаут `create` оставляли контейнер-сироту, и
/// каждый следующий запуск получал тот же 409 (`t_32e7f65c`).
///
/// Здесь одно место, где это лечится:
/// 1. перед созданием убирается свой контейнер с этим именем (по id из
///    привязки или по имени и метке `stead.service`);
/// 2. при 409 конфликтующий контейнер удаляется по имени и `create`
///    повторяется — не больше `maxNameAttempts` попыток;
/// 3. таймаут `create` (20 с) мог оставить контейнер полу-созданным на стороне
///    демона: перед повтором он тоже убирается по имени, а `create` идёт с тем
///    же именем;
/// 4. короткая пауза после удаления — демону нужно закрыть слот имени.
///
/// Пауза и сроки вынесены в параметры, чтобы проверки не спали по-настоящему.
public struct ContainerCreateRecovery: Sendable {
    /// Сколько раз пробовать `create` при 409/таймауте.
    public static let maxNameAttempts = 3
    /// Сколько раз пробовать при обрыве связи (hostfwd под TCI).
    public static let maxConnectionAttempts = 5
    /// Пауза после удаления конфликтующего контейнера.
    public static let pauseAfterRemoval: Duration = .milliseconds(300)
    /// Пауза перед повтором после обрыва связи.
    public static let pauseAfterConnectionLost: Duration = .seconds(3)

    public var maxNameAttempts: Int
    public var createTimeout: TimeInterval
    public var startTimeout: TimeInterval
    public var stopTimeout: TimeInterval
    private let pause: @Sendable (Duration) async -> Void
    private let gate: ContainerNameGate

    public init(
        maxNameAttempts: Int = ContainerCreateRecovery.maxNameAttempts,
        createTimeout: TimeInterval = DockerCallLimits.create,
        startTimeout: TimeInterval = DockerCallLimits.start,
        stopTimeout: TimeInterval = DockerCallLimits.list,
        pause: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) },
        gate: ContainerNameGate = .shared
    ) {
        self.maxNameAttempts = max(1, maxNameAttempts)
        self.createTimeout = createTimeout
        self.startTimeout = startTimeout
        self.stopTimeout = stopTimeout
        self.pause = pause
        self.gate = gate
    }

    /// Убирает свой остаток с именем `name`, создаёт контейнер и запускает его.
    ///
    /// Операции с одним именем идут по очереди: пока идёт create/remove,
    /// второй запуск того же имени ждёт, а не создаёт гонку.
    public func createAndStart(
        client: DockerClient,
        request: CreateContainerRequest,
        name: String,
        serviceID: String,
        replaceContainerID: String?
    ) async throws -> String {
        await gate.acquire(name)
        do {
            let id = try await createAndStartSerialized(
                client: client,
                request: request,
                name: name,
                serviceID: serviceID,
                replaceContainerID: replaceContainerID
            )
            await gate.release(name)
            return id
        } catch {
            await gate.release(name)
            throw error
        }
    }

    private func createAndStartSerialized(
        client: DockerClient,
        request: CreateContainerRequest,
        name: String,
        serviceID: String,
        replaceContainerID: String?
    ) async throws -> String {
        let staleIDs = await removeOwned(
            client: client,
            name: name,
            serviceID: serviceID,
            replaceContainerID: replaceContainerID
        )

        // Идемпотентность до create: контейнер с этим именем уже может быть.
        // Свой (не из прежнего списка остатков) переиспользуем, чужой — не
        // трогаем и отдаём понятную ошибку.
        if let existing = await findByName(client: client, name: name) {
            guard Self.owns(
                existing,
                name: name,
                serviceID: serviceID,
                replaceContainerID: replaceContainerID
            ) else {
                throw ContainerNameConflict(name: name)
            }
            if let staleIDs, !staleIDs.contains(existing.id) {
                try await startWithConnectionRetry(client: client, id: existing.id)
                return existing.id
            }
            if staleIDs == nil {
                _ = try? await remove(id: existing.id, client: client)
            }
        }

        var lastError: Error?
        for attempt in 1...maxNameAttempts {
            let id: String
            do {
                id = try await createOrRecover(
                    client: client,
                    request: request,
                    name: name,
                    serviceID: serviceID,
                    replaceContainerID: replaceContainerID,
                    staleIDs: staleIDs
                )
            } catch {
                guard !(error is ContainerNameConflict) else { throw error }
                guard Self.isNameConflict(error) || Self.isCreateTimeout(error) else { throw error }
                lastError = error
                // Имя занято или `create` отвалился по сроку уже после того,
                // как демон создал контейнер: убираем его по имени перед повтором.
                try? await remove(id: name, client: client)
                guard attempt < maxNameAttempts else { break }
                await pause(Self.pauseAfterRemoval)
                continue
            }
            try await startWithConnectionRetry(client: client, id: id)
            return id
        }
        throw lastError ?? DockerClientError.emptyResponse
    }

    /// Одна попытка `create` с восстановлением потерянного ответа.
    ///
    /// Если ответ потерян (-1005/таймаут), демон мог контейнер уже создать:
    /// ищем его по имени и переиспользуем вместо повторного `create`.
    private func createOrRecover(
        client: DockerClient,
        request: CreateContainerRequest,
        name: String,
        serviceID: String,
        replaceContainerID: String?,
        staleIDs: Set<String>?
    ) async throws -> String {
        var last: Error?
        for attempt in 1...Self.maxConnectionAttempts {
            do {
                return try await client.createContainer(request, name: name, deadline: createTimeout)
            } catch {
                last = error
                if Self.isNameConflict(error) {
                    if let existing = await findByName(client: client, name: name) {
                        guard Self.owns(
                            existing,
                            name: name,
                            serviceID: serviceID,
                            replaceContainerID: replaceContainerID
                        ) else {
                            throw ContainerNameConflict(name: name)
                        }
                        if let staleIDs, !staleIDs.contains(existing.id) {
                            return existing.id
                        }
                    }
                    throw error
                }
                guard Self.isConnectionLost(error) || Self.isCreateTimeout(error) else { throw error }
                if let existing = await findByName(client: client, name: name) {
                    guard Self.owns(
                        existing,
                        name: name,
                        serviceID: serviceID,
                        replaceContainerID: replaceContainerID
                    ) else {
                        throw ContainerNameConflict(name: name)
                    }
                    if let staleIDs, !staleIDs.contains(existing.id) {
                        return existing.id
                    }
                    // Старый остаток ещё жив — внешний цикл уберёт его по имени.
                    throw error
                }
                guard Self.isConnectionLost(error), attempt < Self.maxConnectionAttempts else { throw error }
                await pause(Self.pauseAfterConnectionLost)
            }
        }
        throw last ?? DockerClientError.emptyResponse
    }

    /// Конфликт имени: 409 от демона или тот же текст в ошибке.
    public static func isNameConflict(_ error: Error) -> Bool {
        if case DockerClientError.unexpectedStatus(let code, let message) = error {
            if code == 409 { return true }
            return message.lowercased().contains("is already in use by container")
        }
        let text = String(describing: error).lowercased()
        return text.contains("is already in use by container")
            || text.contains("conflict. the container name")
    }

    /// Таймаут `create`: наши часы или таймаут URLSession.
    public static func isCreateTimeout(_ error: Error) -> Bool {
        if error is CallTimeout { return true }
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain, ns.code == NSURLErrorTimedOut { return true }
        return String(describing: error).contains("docker call deadline")
    }

    /// Чей это контейнер: id из привязки или имя и метка нашего сервиса.
    public static func owns(
        _ container: ContainerSummary,
        name: String,
        serviceID: String,
        replaceContainerID: String?
    ) -> Bool {
        if let replaceContainerID, container.id == replaceContainerID { return true }
        guard container.labels["stead.service"] == serviceID else { return false }
        return matchesName(container, name: name)
    }

    public static func matchesName(_ container: ContainerSummary, name: String) -> Bool {
        if container.displayName == name { return true }
        return container.names.contains { raw in
            raw == name || raw == "/" + name
        }
    }

    /// Удаление идёт (409/500 `removal ... in progress`) или связь оборвалась.
    public static func isRemovalRetryable(_ error: Error) -> Bool {
        if isConnectionLost(error) { return true }
        let text = String(describing: error).lowercased()
        if text.contains("removal of container") || text.contains("already in progress") {
            return true
        }
        if case DockerClientError.unexpectedStatus(let code, _) = error, code == 409 {
            return true
        }
        return false
    }

    public static func isConnectionLost(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorNetworkConnectionLost
    }

    // MARK: - Внутреннее

    private func removeOwned(
        client: DockerClient,
        name: String,
        serviceID: String,
        replaceContainerID: String?
    ) async -> Set<String>? {
        guard let containers = await listWithConnectionRetry(client: client) else { return nil }
        let owned = containers.filter {
            Self.owns($0, name: name, serviceID: serviceID, replaceContainerID: replaceContainerID)
        }
        guard !owned.isEmpty else { return [] }
        for container in owned {
            // Сначала мягкая остановка: force-удаление убивает и так, но
            // корректный путь — stop → rm, как в `docker rm -f`.
            _ = try? await client.stopContainer(
                id: container.id,
                timeoutSeconds: 1,
                deadline: stopTimeout
            )
            _ = try? await remove(id: container.id, client: client)
        }
        await pause(Self.pauseAfterRemoval)
        return Set(owned.map(\.id))
    }

    /// Контейнер с именем `name`, если он есть: `inspect by name` через
    /// список (список уже разбирает имена и метки, устойчив к `-1005`).
    private func findByName(client: DockerClient, name: String) async -> ContainerSummary? {
        guard let containers = await listWithConnectionRetry(client: client) else { return nil }
        return containers.first { Self.matchesName($0, name: name) }
    }

    private func listWithConnectionRetry(client: DockerClient) async -> [ContainerSummary]? {
        for attempt in 1...Self.maxConnectionAttempts {
            do {
                return try await client.listContainers(deadline: stopTimeout)
            } catch {
                guard Self.isConnectionLost(error), attempt < Self.maxConnectionAttempts else { return nil }
                await pause(Self.pauseAfterConnectionLost)
            }
        }
        return nil
    }

    private func startWithConnectionRetry(client: DockerClient, id: String) async throws {
        var last: Error?
        for attempt in 1...Self.maxConnectionAttempts {
            do {
                try await client.startContainer(id: id, deadline: startTimeout)
                return
            } catch {
                // 304: контейнер уже запущен (ответ на прошлый `start` потерян).
                if case DockerClientError.unexpectedStatus(let code, _) = error, code == 304 {
                    return
                }
                last = error
                guard Self.isConnectionLost(error), attempt < Self.maxConnectionAttempts else { throw error }
                await pause(Self.pauseAfterConnectionLost)
            }
        }
        throw last ?? DockerClientError.emptyResponse
    }

    /// `DELETE /containers/{id}?force=1`, где id может быть и именем.
    private func remove(id: String, client: DockerClient) async throws {
        var last: Error?
        for attempt in 1...3 {
            do {
                try await client.removeContainer(
                    id: id,
                    force: true,
                    volumes: false,
                    deadline: stopTimeout
                )
                return
            } catch {
                if case DockerClientError.unexpectedStatus(let code, _) = error, code == 404 {
                    return
                }
                if String(describing: error).lowercased().contains("no such container") {
                    return
                }
                last = error
                guard attempt < 3, Self.isRemovalRetryable(error) else { throw error }
                await pause(Self.pauseAfterRemoval)
            }
        }
        throw last ?? DockerClientError.emptyResponse
    }
}

/// Имя контейнера занято контейнером, который создал не Stead.
///
/// Такой контейнер не удаляется: карточка запуска говорит «имя занято»
/// понятным текстом, а не сырым ответом демона.
public struct ContainerNameConflict: Error, Equatable, Sendable, CustomStringConvertible {
    public let name: String

    public init(name: String) {
        self.name = name
    }

    public var description: String {
        "container name \"\(name)\" is taken by another container"
    }
}

/// Очередь операций с одним именем контейнера: create/remove одного имени
/// идут по одному, разные имена не ждут друг друга.
public actor ContainerNameGate {
    public static let shared = ContainerNameGate()

    private var busy: Set<String> = []
    private var waiters: [(name: String, continuation: CheckedContinuation<Void, Never>)] = []

    public init() {}

    public func acquire(_ name: String) async {
        if !busy.contains(name) {
            busy.insert(name)
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append((name: name, continuation: continuation))
        }
    }

    public func release(_ name: String) {
        if let index = waiters.firstIndex(where: { $0.name == name }) {
            let waiter = waiters.remove(at: index)
            waiter.continuation.resume()
        } else {
            busy.remove(name)
        }
    }
}
