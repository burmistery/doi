import Foundation
import SteadCore
import QEMUShim

/// Мост к настоящему движку: поднимает QEMU с гостевым образом из бандла
/// и разговаривает с `dockerd` через loopback-порт, который пробрасывает QEMU.
///
/// Пока в сборке нет QEMU, `stead_qemu_is_available()` возвращает 0 и запуск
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
    private let queue = DispatchQueue(label: "dev.stead.engine", qos: .userInitiated)

    /// Каталог с dylib'ами движка — сам бандл приложения.
    private static var libraryDirectory: String {
        Bundle.main.bundlePath
    }

    /// Файл, куда QEMU пишет консоль гостя: по нему видно, дошла ли загрузка
    /// до ядра и что именно случилось.
    static var consoleLogURL: URL? {
        GuestImage.guestDirectory()?.appendingPathComponent("console.log")
    }

    func start(budget: SectionBudget) async throws {
        stead_qemu_set_library_dir(Self.libraryDirectory)

        // Сначала проверяем движок: распаковывать образ среды ради сообщения
        // «движок не вкомпилирован» бессмысленно.
        guard stead_qemu_is_available() == 1 else {
            throw HostError.startFailed(String(cString: stead_qemu_last_error()))
        }

        // Готовим среду: ядро и initramfs из бандла, диск распакуется при
        // первом запуске (один раз, дальше лежит готовым в Application Support).
        let kernel = try GuestImage.kernelURL().path
        let initramfs = try GuestImage.initramfsURL().path
        let disk = try GuestImage.diskURL().path
        let dataDisk = try GuestImage.dataDiskURL().path
        let memory = Int32(budget.guestMemoryMB)
        let port = Int32(dockerPort)

        try await runBlocking { [self] in
            lock.lock()
            defer { lock.unlock() }
            guard instance == nil else { return }
            guard stead_qemu_is_available() == 1 else { throw HostError.engineMissing }

            let console = Self.consoleLogURL?.path ?? "/dev/null"
            guard let started = stead_qemu_start(kernel, initramfs, disk, dataDisk, console, memory, 2, port) else {
                throw HostError.startFailed(String(cString: stead_qemu_last_error()))
            }
            if stead_qemu_wait_ready(started, 90_000) != 0 {
                let message = String(cString: stead_qemu_last_error())
                stead_qemu_stop(started)
                throw HostError.notReady(message)
            }
            instance = started
            client = DockerClient(
                transport: LoggingDockerTransport(
                    inner: LoopbackDockerTransport(port: dockerPort),
                    fileURL: LoggingDockerTransport.logURL()
                )
            )
        }
    }

    func stop() async throws {
        try await runBlocking { [self] in
            lock.lock()
            defer { lock.unlock() }
            if let instance {
                stead_qemu_stop(instance)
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
        try await runBlocking { [self] in
            lock.lock()
            defer { lock.unlock() }
            guard let instance else { throw HostError.engineMissing }
            if stead_qemu_add_hostfwd(instance, rule) != 0 {
                throw HostError.startFailed(String(cString: stead_qemu_last_error()))
            }
        }
    }

    /// Пробрасывает порт гостя в loopback приложения.
    ///
    /// `localPort` — порт на телефоне (его открывает QEMU), `guestPort` — порт,
    /// который docker слушает **внутри гостя**. Для `-p 8080:80` это 8080, а не
    /// 80: docker биндит гостевой 8080 и уже оттуда делает DNAT в контейнер.
    /// Проброс на 80 молча не работает — в госте на нём никто не слушает.
    func publish(localPort: Int, guestPort: Int) async throws {
        // Слушаем на всех интерфейсах, а не только в loopback: иначе сервис
        // виден лишь с телефона, и проверить его с ноутбука нельзя.
        try await publish(rule: "tcp:0.0.0.0:\(localPort)-:\(guestPort)")
    }

    /// Создаёт и запускает контейнер с опубликованными портами.
    ///
    /// Порты публикуются дважды и по-разному: `-p` внутри гостя (docker делает
    /// DNAT на eth0 гостя) и `hostfwd` в QEMU (loopback телефона → порт гостя).
    /// Одно без другого не работает: без `-p` гость не слушает порт, без
    /// `hostfwd` до гостя не добраться с телефона.
    func startService(
        image: String,
        name: String,
        ports: [PortMapping],
        volumes: [String],
        environment: [String: String],
        memoryMB: Int,
        serviceID: String
    ) async throws -> String {
        let client = try await connectedClient()

        // `docker create` не тянет образ сам — он отвечает 404. Проверяем список
        // и скачиваем только если образа нет: повторный pull на каждой кнопке
        // «Запустить» зря дёргал бы реестр через эмуляцию.
        let images = (try? await client.listImages()) ?? []
        let hasImage = images.contains { summary in
            summary.repoTags.contains(image) || summary.repoTags.contains("\(image):latest")
        }
        var pullError: Error?
        if !hasImage {
            // Скачивание не должно валить запуск: образ мог уже лежать в госте
            // (список не успел ответить после перезапуска приложения), а
            // `docker create` сам скажет, если его правда нет.
            do {
                try await client.pullImage(reference: image)
            } catch {
                pullError = error
            }
        }
        var bindings: [String: [CreateContainerRequest.HostConfig.PortBinding]] = [:]
        var exposed: [String: [String: String]] = [:]
        for mapping in ports where mapping.proto == .tcp {
            let key = "\(mapping.containerPort)/tcp"
            bindings[key] = [.init(hostIP: "", hostPort: "\(mapping.hostPort)")]
            exposed[key] = [:]
        }
        let config = CreateContainerRequest(
            image: image,
            environment: environment.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" },
            exposedPorts: exposed,
            hostConfig: .init(
                memoryBytes: memoryMB > 0 ? Int64(memoryMB) * 1_000_000 : nil,
                portBindings: bindings,
                binds: volumes
            ),
            labels: ["stead.service": serviceID]
        )
        // Контейнер с тем же именем от прошлой попытки (или от прошлой сборки)
        // заставит docker ответить 409. Убираем его, чтобы «Запустить» работало
        // повторно, а не только с первого раза.
        if let existing = (try? await client.listContainers())?.first(where: { $0.displayName == name }) {
            try? await client.stopContainer(id: existing.id)
            try? await client.removeContainer(id: existing.id, force: true)
        }
        let id: String
        do {
            id = try await createWithRetry(client: client, config: config, name: name)
        } catch {
            if let pullError {
                throw HostError.startFailed("образ \(image) не скачался: \(pullError)")
            }
            throw error
        }
        do {
            try await client.startContainer(id: id)
        } catch {
            if Self.isConnectionLost(error) {
                try? await Task.sleep(for: .seconds(3))
                try await client.startContainer(id: id)
            } else {
                throw error
            }
        }
        return id
    }

    /// `-1005 network connection was lost` — нормальный ответ QEMU, пока гость
    /// ещё поднимает агента: hostfwd принимает TCP и сразу рвёт. Повторяем один
    /// раз, а не показываем пользователю ошибку сети.
    private static func isConnectionLost(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorNetworkConnectionLost
    }

    private func createWithRetry(
        client: DockerClient,
        config: CreateContainerRequest,
        name: String
    ) async throws -> String {
        do {
            return try await client.createContainer(config, name: name)
        } catch {
            guard Self.isConnectionLost(error) else { throw error }
            try? await Task.sleep(for: .seconds(3))
            return try await client.createContainer(config, name: name)
        }
    }

    private func connectedClient() async throws -> DockerClient {
        let value: DockerClient? = await withCheckedContinuation { continuation in
            queue.async { [self] in
                lock.lock()
                let current = client
                lock.unlock()
                continuation.resume(returning: current)
            }
        }
        guard let value else { throw HostError.engineMissing }
        return value
    }

    /// Останавливает и удаляет контейнер сервиса.
    func removeService(containerID: String) async throws {
        let client = try await connectedClient()
        // Остановка может ответить 304 (уже стоит) или 409 (идёт удаление) —
        // это не повод не удалять. Раньше `try` на stop обрывал всю операцию, и
        // контейнеры без сервиса оставались жить.
        try? await client.stopContainer(id: containerID)
        do {
            try await client.removeContainer(id: containerID, force: true)
        } catch {
            // 409/500 «removal already in progress» — дать демону секунду и повторить.
            try? await Task.sleep(for: .seconds(2))
            try await client.removeContainer(id: containerID, force: true)
        }
    }

    /// Образы, уже лежащие в госте.
    func images() async throws -> [ImageSummary] {
        let client = try await connectedClient()
        return try await client.listImages()
    }

    /// Скачивает образ в гостя.
    func pullImage(reference: String) async throws {
        let client = try await connectedClient()
        try await client.pullImage(reference: reference)
    }

    /// Удаляет образ из гостя.
    func removeImage(id: String) async throws {
        let client = try await connectedClient()
        try await client.removeImage(id: id)
    }

    /// Логи контейнера: то, что сервис печатает в stdout/stderr.
    func logs(containerID: String, tail: Int) async throws -> String {
        let client = try await connectedClient()
        return try await client.logs(id: containerID, tail: tail)
    }

    /// Просит QEMU сохранить состояние машины для быстрого следующего старта.
    func saveSnapshot() async throws {
        try await runBlocking { [self] in
            lock.lock()
            defer { lock.unlock() }
            guard let instance else { throw HostError.engineMissing }
            if stead_qemu_savevm(instance) != 0 {
                throw HostError.startFailed(String(cString: stead_qemu_last_error()))
            }
        }
    }

    // MARK: - Helpers

    private func runBlocking(_ work: @escaping @Sendable () throws -> Void) async throws {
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