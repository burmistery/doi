import Foundation
import DoICore
import QEMUShim

/// Мост к настоящему движку: поднимает QEMU с гостевым образом из бандла
/// и разговаривает с `dockerd` через loopback-порт, который пробрасывает QEMU.
///
/// Пока в сборке нет QEMU, `doi_qemu_is_available()` возвращает 0 и запуск
/// честно падает с объяснением — приложение при этом собирается и работает.
///
/// Все вызовы в C блокирующие (ожидание `dockerd` длится десятки секунд),
/// поэтому они уходят на отдельную очередь, а UI получает результат через await.
final class QEMUEngineHost: EngineHosting, @unchecked Sendable {
    enum HostError: Error, CustomStringConvertible {
        case engineMissing
        case guestImageMissing(String)
        case startFailed(String)
        case notReady(String)

        var description: String {
            switch self {
            case .engineMissing:
                return "движок не вкомпилирован: нужен QEMU.xcframework"
            case .guestImageMissing(let name):
                return "в бандле нет \(name)"
            case .startFailed(let message):
                return "движок не запустился: \(message)"
            case .notReady(let message):
                return "среда не готова: \(message)"
            }
        }
    }

    /// Порт, на котором приложение видит Docker API гостя.
    private let dockerPort = 23750
    private let lock = NSLock()
    private var instance: OpaquePointer?
    private var client: DockerClient?
    private let queue = DispatchQueue(label: "dev.doi.engine", qos: .userInitiated)

    func start(budget: SectionBudget) async throws {
        let kernel = try imagePath("vmlinuz")
        let disk = try imagePath("guest.qcow2")
        let memory = Int32(budget.guestMemoryMB)
        let port = Int32(dockerPort)

        try await run { [self] in
            lock.lock()
            defer { lock.unlock() }
            guard instance == nil else { return }
            guard doi_qemu_is_available() == 1 else { throw HostError.engineMissing }

            guard let started = doi_qemu_start(kernel, disk, memory, 2, port) else {
                throw HostError.startFailed(String(cString: doi_qemu_last_error()))
            }
            if doi_qemu_wait_ready(started, 90_000) != 0 {
                let message = String(cString: doi_qemu_last_error())
                doi_qemu_stop(started)
                throw HostError.notReady(message)
            }
            instance = started
            client = DockerClient(transport: LoopbackDockerTransport(port: dockerPort))
        }
    }

    func stop() async throws {
        try await run { [self] in
            lock.lock()
            defer { lock.unlock() }
            if let instance {
                doi_qemu_stop(instance)
            }
            instance = nil
            client = nil
        }
    }

    func restart(budget: SectionBudget, cpus: Int) async throws {
        try await stop()
        try await start(budget: budget)
    }

    func containers() async throws -> [ContainerSummary] {
        let current: DockerClient? = await withCheckedContinuation { continuation in
            queue.async { [self] in
                lock.lock()
                let value = client
                lock.unlock()
                continuation.resume(returning: value)
            }
        }
        guard let current else { return [] }
        return try await current.listContainers()
    }

    /// Пробрасывает порт контейнера в loopback приложения.
    func publish(rule: String) async throws {
        try await run { [self] in
            lock.lock()
            defer { lock.unlock() }
            guard let instance else { throw HostError.engineMissing }
            if doi_qemu_add_hostfwd(instance, rule) != 0 {
                throw HostError.startFailed(String(cString: doi_qemu_last_error()))
            }
        }
    }

    /// Просит QEMU сохранить состояние машины для быстрого следующего старта.
    func saveSnapshot() async throws {
        try await run { [self] in
            lock.lock()
            defer { lock.unlock() }
            guard let instance else { throw HostError.engineMissing }
            if doi_qemu_savevm(instance) != 0 {
                throw HostError.startFailed(String(cString: doi_qemu_last_error()))
            }
        }
    }

    // MARK: - Helpers

    private func imagePath(_ name: String) throws -> String {
        let url: URL?
        if name.contains(".") {
            let parts = name.split(separator: ".", maxSplits: 1).map(String.init)
            url = Bundle.main.url(forResource: parts[0], withExtension: parts[1])
        } else {
            url = Bundle.main.url(forResource: name, withExtension: nil)
        }
        guard let url else { throw HostError.guestImageMissing(name) }
        return url.path
    }

    private func run(_ work: @escaping @Sendable () throws -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do {
                    try work()
                    continuation.resume()
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
