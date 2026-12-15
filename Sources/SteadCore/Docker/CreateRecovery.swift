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

    public init(
        maxNameAttempts: Int = ContainerCreateRecovery.maxNameAttempts,
        createTimeout: TimeInterval = DockerCallLimits.create,
        startTimeout: TimeInterval = DockerCallLimits.start,
        stopTimeout: TimeInterval = DockerCallLimits.list,
        pause: @escaping @Sendable (Duration) async -> Void = { try? await Task.sleep(for: $0) }
    ) {
        self.maxNameAttempts = max(1, maxNameAttempts)
        self.createTimeout = createTimeout
        self.startTimeout = startTimeout
        self.stopTimeout = stopTimeout
        self.pause = pause
    }

    /// Убирает свой остаток с именем `name`, создаёт контейнер и запускает его.
    public func createAndStart(
        client: DockerClient,
        request: CreateContainerRequest,
        name: String,
        serviceID: String,
        replaceContainerID: String?
    ) async throws -> String {
        await removeOwned(
            client: client,
            name: name,
            serviceID: serviceID,
            replaceContainerID: replaceContainerID
        )

        var lastError: Error?
        for attempt in 1...maxNameAttempts {
            let id: String
            do {
                id = try await createWithConnectionRetry(client: client, request: request, name: name)
            } catch {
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
    ) async {
        guard let containers = try? await client.listContainers(deadline: stopTimeout) else { return }
        let owned = containers.filter {
            Self.owns($0, name: name, serviceID: serviceID, replaceContainerID: replaceContainerID)
        }
        guard !owned.isEmpty else { return }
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
    }

    private func createWithConnectionRetry(
        client: DockerClient,
        request: CreateContainerRequest,
        name: String
    ) async throws -> String {
        var last: Error?
        for attempt in 1...Self.maxConnectionAttempts {
            do {
                return try await client.createContainer(request, name: name, deadline: createTimeout)
            } catch {
                last = error
                guard Self.isConnectionLost(error), attempt < Self.maxConnectionAttempts else { throw error }
                await pause(Self.pauseAfterConnectionLost)
            }
        }
        throw last ?? DockerClientError.emptyResponse
    }

    private func startWithConnectionRetry(client: DockerClient, id: String) async throws {
        var last: Error?
        for attempt in 1...Self.maxConnectionAttempts {
            do {
                try await client.startContainer(id: id, deadline: startTimeout)
                return
            } catch {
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
