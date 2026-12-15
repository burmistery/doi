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
        /// Движок в этом процессе не запущен: ещё не стартовали или уже
        /// остановили. Текст говорит ровно это — «чего не хватает в сборке» не
        /// вопрос пользователя: без dylib QEMU приложение не выпускается вовсе
        /// (`scripts/check-engine.sh` падает до упаковки бандла).
        case engineNotStarted
        case guestImageMissing(String)
        case startFailed(String)
        case notReady(String)

        var description: String {
            switch self {
            case .engineNotStarted:
                return L("engine.not.running")
            case .guestImageMissing(let name):
                return L("engine.bundle.missing", name)
            case .startFailed(let message):
                // Текст уже содержит ответ «что делать»: префикс «движок не
                // запустился» только путал, когда дело было в образе.
                return message
            case .notReady(let message):
                return L("engine.not.ready", message)
            }
        }
    }

    /// Порт, на котором приложение видит Docker API гостя.
    private let dockerPort = PortPicker.appDockerAPI
    private let lock = NSLock()
    private var instance: OpaquePointer?
    private var client: DockerClient?
    private let queue = DispatchQueue(label: "dev.stead.engine", qos: .userInitiated)
    /// Отдельная очередь для гостевого control-канала: команда `snapshots`
    /// идёт десятки секунд, и держать на ней же `query-status`/`stop` нельзя.
    private let controlQueue = DispatchQueue(label: "dev.stead.guest-control", qos: .userInitiated)

    /// Каталог с dylib'ами движка — сам бандл приложения.
    private static var libraryDirectory: String {
        Bundle.main.bundlePath
    }

    /// Файл, куда QEMU пишет консоль гостя: по нему видно, дошла ли загрузка
    /// до ядра и что именно случилось.
    static var consoleLogURL: URL? {
        GuestImage.guestDirectory()?.appendingPathComponent("console.log")
    }

    func start(budget: SectionBudget, cpus: Int, restoreFrom stateURL: URL?) async throws {
        stead_qemu_set_library_dir(Self.libraryDirectory)

        // Сначала проверяем движок: распаковывать образ среды ради отказа
        // загрузки библиотеки бессмысленно. Причина — от шва, словами dlopen.
        guard stead_qemu_is_available() == 1 else {
            throw HostError.startFailed(String(cString: stead_qemu_last_error()))
        }

        // Файл состояния проверяем до запуска: `-incoming` с посторонним
        // файлом QEMU не отвергает словами, а вызывает `exit()` — приложение
        // исчезло бы без строки на экране.
        if let stateURL, stead_qemu_state_file_valid(stateURL.path) == 0 {
            throw HostError.startFailed(
                L("engine.state.incompatible", String(cString: stead_qemu_last_error()))
            )
        }

        // Готовим среду: ядро и initramfs из бандла, диск распакуется при
        // первом запуске (один раз, дальше лежит готовым в Application Support).
        let kernel = try GuestImage.kernelURL().path
        let initramfs = try GuestImage.initramfsURL().path
        let disk = try GuestImage.diskURL().path
        let dataDisk = try GuestImage.dataDiskURL().path
        let memory = Int32(budget.guestMemoryMB)
        let cpus = Int32(max(budget.cpuCount, GuestResources.minimumCPUCount))
        let port = Int32(dockerPort)

        try await runBlocking { [self] in
            lock.lock()
            defer { lock.unlock() }
            guard instance == nil else {
                throw HostError.startFailed(L("engine.already.running"))
            }
            guard stead_qemu_is_available() == 1 else { throw HostError.engineNotStarted }

            // Путь к состоянию ставится до запуска: `-incoming` читается
            // `qemu_init` один раз и только в момент старта.
            if let stateURL {
                stead_qemu_set_restore_source(stateURL.path)
            } else {
                stead_qemu_clear_restore_source()
            }
            defer { stead_qemu_clear_restore_source() }

            // OCI-склад с iPhone — гостю ro через virtio-blk: ISO 9660
            // `Store/oci.iso` собирается здесь, пока ВМ ещё не запущена.
            // 9p (`-virtfs`) не используется: он запрещает снимки QEMU.
            let isoPath = ImageStore.imageISOForEngine()?.path
            stead_qemu_set_image_iso(isoPath)
            defer { stead_qemu_set_image_iso(nil) }

            let console = Self.consoleLogURL?.path ?? "/dev/null"
            guard let started = stead_qemu_start(kernel, initramfs, disk, dataDisk, console, memory, Int32(cpus), port) else {
                throw HostError.startFailed(String(cString: stead_qemu_last_error()))
            }
            // Готовность здесь НЕ ждём: прежний `stead_qemu_wait_ready(90_000)`
            // держал очередь движка до полутора минут, и всё это время приложение
            // не могло ни спросить «жив ли движок», ни заметить, что он умер.
            // Ожидание ведёт сторож подъёма в `AppModel`: он опрашивает демон,
            // консоль, лог и живость процесса, поэтому видит и прогресс, и отказ.
            instance = started
            engineInitialised = true
            client = DockerClient(
                transport: LoggingDockerTransport(
                    inner: LoopbackDockerTransport(port: dockerPort),
                    fileURL: LoggingDockerTransport.logURL()
                )
            )
        }
    }

    func engineLiveness() async -> EngineLiveness {
        let snapshot: (OpaquePointer?, UInt64?, Bool) = await withCheckedContinuation { continuation in
            queue.async { [self] in
                lock.lock()
                let current = instance
                let initialised = engineInitialised
                lock.unlock()
                let size = Self.engineLogSize()
                continuation.resume(returning: (current, size, initialised))
            }
        }
        guard let current = snapshot.0 else {
            return EngineLiveness(alive: nil, logSize: snapshot.1, everStarted: snapshot.2)
        }
        return EngineLiveness(
            alive: stead_qemu_is_alive(current) == 1,
            logSize: snapshot.1,
            everStarted: snapshot.2
        )
    }

    /// Движок уже загружался в этом процессе. Второй `qemu_init` в той же
    /// библиотеке QEMU не переживает: статические таблицы (drive_config_groups)
    /// рассчитаны на один запуск, и повторный зовёт `abort()` — крэш 13.12
    /// 12:26 при нажатии «Перезапустить среду» после смерти движка.
    private var engineInitialised = false

    /// Размер `qemu.log`: движок пишет туда свои шаги, а перед фатальным
    /// `exit()` — причину.
    static func engineLogSize() -> UInt64? {
        guard let url = GuestImage.guestDirectory()?.appendingPathComponent("qemu.log"),
              let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let size = values.fileSize, size >= 0 else { return nil }
        return UInt64(size)
    }

    /// Хвост `qemu.log` для разбора причины. Читается только последнее окно
    /// файла: журнал дописывается, и `String(contentsOf:)` целиком давал бы пик
    /// памяти тогда, когда он и так дорог.
    static func engineLogTail(lines: Int = 40) -> [String] {
        guard let url = GuestImage.guestDirectory()?.appendingPathComponent("qemu.log") else {
            return []
        }
        return FileTail.lines(of: url, lines: lines)
    }

    /// Перезагружает гостя, не пересоздавая движок: `system_reset`.
    /// Живой движок после отказа (зависшая загрузка, отказ в госте) — это
    /// единственный способ начать заново: второй `qemu_init` в том же процессе
    /// QEMU завершает abort()'ом.
    func reset() async throws {
        try await runBlocking { [self] in
            lock.lock()
            defer { lock.unlock() }
            guard let instance else { throw HostError.engineNotStarted }
            if stead_qemu_reset(instance) != 0 {
                throw HostError.startFailed(String(cString: stead_qemu_last_error()))
            }
        }
    }

    func stop() async throws {
        try await runBlocking { [self] in
            lock.lock()
            defer { lock.unlock() }
            if let instance {
                // Остановка ограничена по времени: движок, который не ответил
                // `quit` и не вышел, бросаем (переиспользовать его нельзя —
                // второй QEMU в том же процессе занял бы те же порты), а не
                // ждём вечно, заклинив очередь движка.
                if stead_qemu_stop(instance) != 0 {
                    let message = String(cString: stead_qemu_last_error())
                    self.instance = nil
                    client = nil
                    throw HostError.startFailed(
                        message.isEmpty ? coreText(EngineStop.timeoutMessage()) : message
                    )
                }
            }
            instance = nil
            client = nil
        }
    }

    /// Останавливает VCPU гостя через QMP (`stop`). Память, диски и
    /// запущенные контейнеры остаются как были — `resume` продолжит с того же
    /// места, без холодной загрузки.
    func pause() async throws {
        try await runBlocking { [self] in
            lock.lock()
            defer { lock.unlock() }
            guard let instance else { throw HostError.engineNotStarted }
            if stead_qemu_pause(instance) != 0 {
                throw HostError.startFailed(String(cString: stead_qemu_last_error()))
            }
        }
    }

    /// Снимает паузу (`cont`).
    func resume() async throws {
        try await runBlocking { [self] in
            lock.lock()
            defer { lock.unlock() }
            guard let instance else { throw HostError.engineNotStarted }
            if stead_qemu_resume(instance) != 0 {
                throw HostError.startFailed(String(cString: stead_qemu_last_error()))
            }
        }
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
        // Срок обязателен: по этому вызову обновляется список карточек. Зависший
        // демон не должен держать экран десять минут (`t_94b07ddc`).
        return try await current.listContainers(deadline: Self.statusCallTimeout)
    }

    /// Создаёт сеть группы, если её нет.
    ///
    /// Сеть группы — только для участников и только по включённой настройке: без
    /// неё контейнеры видят друг друга лишь по IP, а он меняется при пересоздании.
    func prepareNetwork(name: String) async throws {
        let client = try await connectedClient()
        try await client.ensureNetwork(name: name)
    }

    func removeNetwork(name: String) async throws {
        let client = try await connectedClient()
        try await client.removeNetwork(name: name)
    }

    /// Пробрасывает порт контейнера в loopback приложения.
    func publish(rule: String) async throws {
        try await runBlocking { [self] in
            lock.lock()
            defer { lock.unlock() }
            guard let instance else { throw HostError.engineNotStarted }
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

    /// Снимает проброс порта с телефона.
    ///
    /// Удалённый контейнер не должен держать номер: слушает его QEMU, а не
    /// Docker, и новый сервис на 5230 получал бы «порт занят» при пустом
    /// `docker ps` (`t_b2002cb4`). Гостевая часть в правиле не нужна —
    /// `hostfwd_remove` ищет проброс по адресу на телефоне.
    func unpublish(localPort: Int) async throws {
        try await runBlocking { [self] in
            lock.lock()
            defer { lock.unlock() }
            guard let instance else { throw HostError.engineNotStarted }
            if stead_qemu_remove_hostfwd(instance, "tcp:0.0.0.0:\(localPort)") != 0 {
                throw HostError.startFailed(String(cString: stead_qemu_last_error()))
            }
        }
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
        serviceID: String,
        imagePresent: Bool,
        replaceContainerID: String?,
        groupNetwork: String?,
        options: ContainerOptions?
    ) async throws -> String {
        let client = try await connectedClient()

        // Сеть группы до контейнера: если её нет, демон ответил бы отказом на
        // `create`. Вызов идемпотентный; для контейнера вне группы — не нужен.
        if let groupNetwork {
            try await client.ensureNetwork(name: groupNetwork)
        }

        // Хост не проверяет и не скачивает образ: `docker create` сам отвечает
        // `No such image`, если его нет. Решение «скачать» принимает приложение,
        // где есть и кэш имён, и карточка прогресса.
        _ = imagePresent
        // Тело запроса собирает ядро (`ContainerCreateSpec`): там же живут
        // порты, память и параметры `docker run`. Хост только отправляет.
        let config: CreateContainerRequest
        do {
            config = try ContainerCreateSpec(
                image: image,
                // Имя — это же DNS-имя внутри сети группы: по нему контейнер
                // находят соседи.
                name: name,
                groupNetwork: groupNetwork,
                environment: environment,
                ports: ports,
                volumes: volumes,
                memoryMB: memoryMB,
                options: options,
                labels: ["stead.service": serviceID]
            ).request()
        } catch {
            // Кривое значение параметра: ошибка с именем параметра, до демона
            // запрос не уходит.
            throw Self.friendly(error, image: image, options: options)
        }
        // Перед созданием убираем свой остаток с тем же именем, при 409 —
        // конфликтующий контейнер по имени, при таймауте — полу-созданный;
        // `create` повторяется с тем же именем не больше трёх раз
        // (`ContainerCreateRecovery`, `t_32e7f65c`).
        do {
            return try await ContainerCreateRecovery().createAndStart(
                client: client,
                request: config,
                name: name,
                serviceID: serviceID,
                replaceContainerID: replaceContainerID
            )
        } catch {
            throw Self.friendly(error, image: image, options: options)
        }
    }

    /// Понятный текст вместо сырого NSURLError: пользователю нужен ответ
    /// «что делать», а не домен ошибки CFNetwork.
    ///
    /// Когда заданы расширенные параметры, отказ движка называет их: без этого
    /// «движок ответил 400» не говорит, какой из двадцати параметров не принят.
    private static func friendly(_ error: Error, image: String, options: ContainerOptions?) -> Error {
        if isConnectionLost(error) {
            return HostError.startFailed(L("engine.connection.lost"))
        }
        let text = "\(error)"
        if text.contains("No such image") {
            return HostError.startFailed(L("engine.image.missing", image))
        }
        // Значение параметра проверено до демона — сюда доходит только отказ
        // движка. Параметр не выкидываем молча: контейнер не создаётся, а
        // человек видит имена заданных параметров и текст движка.
        if let options, !options.isEmpty, isRejection(error) {
            let names = options.assignedKeys.map(\.rawValue).joined(separator: ", ")
            return HostError.startFailed(
                L("engine.options.rejected", names, text)
            )
        }
        return error
    }

    /// Отказ по содержимому запроса, а не обрыв связи: 400/500 от демона.
    private static func isRejection(_ error: Error) -> Bool {
        guard case DockerClientError.unexpectedStatus(let code, _) = error else { return false }
        return code >= 400
    }

    /// Повторяет операцию, если связь с демоном оборвалась. hostfwd под
    /// эмуляцией рвёт соединение на ровном месте, и одна попытка — лотерея.
    private func retrying<T>(_ attempts: Int = 5, _ body: () async throws -> T) async throws -> T {
        var last: Error?
        for attempt in 1...attempts {
            do {
                return try await body()
            } catch {
                last = error
                guard Self.isConnectionLost(error), attempt < attempts else { throw error }
                // Пауза растёт: под эмуляцией демон занят восстановлением
                // контейнеров, и частые повторы бесполезны.
                try? await Task.sleep(for: .seconds(3))
            }
        }
        throw last ?? HostError.startFailed(L("engine.unknown.error"))
    }

    /// `-1005 network connection was lost` — нормальный ответ QEMU, пока гость
    /// ещё поднимает агента: hostfwd принимает TCP и сразу рвёт. Повторяем один
    /// раз, а не показываем пользователю ошибку сети.
    private static func isConnectionLost(_ error: Error) -> Bool {
        let ns = error as NSError
        return ns.domain == NSURLErrorDomain && ns.code == NSURLErrorNetworkConnectionLost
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
        guard let value else { throw HostError.engineNotStarted }
        return value
    }

    /// Останавливает и удаляет контейнер сервиса.
    func stopOnly(containerID: String, graceSeconds: Int) async throws {
        let client = try await connectedClient()
        try await retrying {
            // Срок — сам грационный срок плюс запас на ответ: `docker stop`
            // добивает контейнер через `t` секунд, и ждать дольше этого срока
            // значит держать кнопку на зависшем демоне.
            try await client.stopContainer(
                id: containerID,
                timeoutSeconds: graceSeconds,
                deadline: TimeInterval(graceSeconds) + Self.stopCallTimeout
            )
        }
    }

    /// Сколько сверх грационного срока ждём ответа на `stop`.
    static let stopCallTimeout: TimeInterval = 10

    /// Убивает контейнер сразу.
    ///
    /// Один вызов, без повторов: принудительная остановка должна отвечать
    /// быстро, а повтор — дело эскалации (`rm -f`, ``ForceStop``). Пять попыток
    /// по сроку вызова держали карточку минутами (`t_94b07ddc`).
    func kill(containerID: String) async throws {
        let client = try await connectedClient()
        try await client.killContainer(id: containerID, deadline: Self.stopCallTimeout)
    }

    /// Мягкая остановка: стоп-сигнал процессам контейнера, без добивания.
    /// `docker stop` сам убил бы контейнер через `t` секунд — тогда человек не
    /// успел бы решить, добивать ли, и вторая ступень кнопки была бы обманом.
    ///
    /// Тоже один вызов со сроком: кнопка ждёт ответа десять секунд, а не
    /// полсотни.
    func signal(containerID: String, signal: String) async throws {
        let client = try await connectedClient()
        try await client.killContainer(id: containerID, signal: signal, deadline: Self.stopCallTimeout)
    }

    /// Удаляет контейнер даже убитым: `docker rm -f`, один вызов.
    ///
    /// Отличается от ``removeService(containerID:dropVolumes:)`` тем, что не
    /// пытается сначала остановить контейнер и не повторяет пять раз: это шаг
    /// эскалации, и его исход нужен сразу.
    func removeContainerForced(containerID: String) async throws {
        let client = try await connectedClient()
        try await client.removeContainer(
            id: containerID,
            force: true,
            volumes: false,
            deadline: Self.stopCallTimeout
        )
    }

    /// Работает ли контейнер: один `docker ps` с коротким сроком.
    ///
    /// `false` — контейнера нет или он стоит: для остановки это одно и то же.
    func isContainerRunning(containerID: String) async throws -> Bool {
        let client = try await connectedClient()
        let containers = try await client.listContainers(deadline: Self.statusCallTimeout)
        guard let container = containers.first(where: { $0.id == containerID }) else { return false }
        return container.state.isRunning
    }

    /// Отвечает ли демон вообще (`GET /_ping`).
    func pingDaemon() async throws {
        let client = try await connectedClient()
        try await client.ping(deadline: Self.statusCallTimeout)
    }

    /// Срок опроса статуса: `docker ps` под TCI отвечает секунды, а зависший
    /// демон не должен подвешивать опрос на десять минут.
    static let statusCallTimeout: TimeInterval = DockerCallLimits.list

    func startExisting(containerID: String) async throws {
        let client = try await connectedClient()
        try await retrying { try await client.startContainer(id: containerID) }
    }

    func removeService(containerID: String, dropVolumes: Bool) async throws {
        let client = try await connectedClient()
        // Остановка может ответить 304 (уже стоит) или 409 (идёт удаление) —
        // это не повод не удалять. Раньше `try` на stop обрывал всю операцию, и
        // контейнеры без сервиса оставались жить.
        try? await retrying { try await client.stopContainer(id: containerID) }
        do {
            try await retrying { try await client.removeContainer(id: containerID, force: true, volumes: dropVolumes) }
        } catch {
            // 409/500 «removal already in progress» — дать демону секунду и повторить.
            try? await Task.sleep(for: .seconds(2))
            try await client.removeContainer(id: containerID, force: true, volumes: dropVolumes)
        }
    }

    /// Тома гостя.
    func volumes() async throws -> [VolumeSummary] {
        let client = try await connectedClient()
        return try await retrying { try await client.listVolumes() }
    }

    func createVolume(name: String, labels: [String: String]) async throws -> VolumeSummary {
        let client = try await connectedClient()
        return try await retrying { try await client.createVolume(name: name, labels: labels) }
    }

    /// Размеры папок с данными: `docker system df`.
    func volumeUsage() async throws -> [String: Int64] {
        let client = try await connectedClient()
        return try await retrying { try await client.volumeUsage() }
    }

    /// Пути `VOLUME` из образа: `docker image inspect`.
    func imageVolumes(reference: String) async throws -> [String] {
        let client = try await connectedClient()
        return try await retrying { try await client.imageVolumes(reference: reference) }
    }

    func removeVolume(name: String) async throws {
        let client = try await connectedClient()
        try await retrying { try await client.removeVolume(name: name, force: true) }
    }

    /// Образы, уже лежащие в госте.
    func images() async throws -> [ImageSummary] {
        let client = try await connectedClient()
        // Как и у списка контейнеров/томов: один отбитый hostfwd под TCI —
        // не приговор, повтор через `retrying` спасает список образов.
        return try await retrying { try await client.listImages() }
    }

    /// Выполняет команду в контейнере (без TTY).
    func exec(containerID: String, command: [String]) async throws -> (output: String, exitCode: Int) {
        let client = try await connectedClient()
        return try await retrying { try await client.exec(containerID: containerID, command: command) }
    }

    /// Импортирует образ из `docker-archive` в гостя: `docker load` и проверка
    /// `docker image inspect`.
    ///
    /// Проверка обязательна: демон отвечает 200 и на неудачную загрузку, а
    /// «статус загружен» при отсутствующем образе — это снова «запустить и
    /// получить предложение скачать».
    ///
    /// `quiet: true` — демон не присылает строки прогресса распаковки: не
    /// тратит время на их сборку и передачу через loopback. Живость `docker
    /// load` видна по байтам архива (`onUpload`) и пробе демона
    /// (`importLivenessProbe`), а полноту подтверждает `hasImage`.
    func importImage(
        archive: URL,
        reference: String,
        onProgress: @escaping @Sendable (ImageLoadProgressEvent) -> Void
    ) async throws -> ImageImportLoadTimings {
        let client = try await connectedClient()
        let transferMark = TransferMark()
        try await client.loadImage(fileAt: archive, quiet: true, onProgress: { event in
            if case .uploading(let sent, let total) = event, total > 0, sent >= total {
                transferMark.markIfNeeded()
            }
            onProgress(event)
        })
        let loadFinishedAt = Date()
        guard try await client.hasImage(reference: reference) else {
            throw DockerClientError.imageNotLoaded(reference: reference)
        }
        return ImageImportLoadTimings(
            transferFinishedAt: transferMark.date,
            loadFinishedAt: loadFinishedAt,
            verifyFinishedAt: Date()
        )
    }

    /// Короткая проба жизни демона во время `docker load`: `/system/df` со
    /// сроком `ImageImportLiveness.probeTimeout`. Успешный ответ — признак
    /// жизни, даже если демон не прислал ни одной строки прогресса (распаковка
    /// молчит минутами). Любой отказ — «не ответил», таймер импорта не сбрасывается.
    func importLivenessProbe() async -> Bool {
        guard let client = try? await connectedClient() else { return false }
        guard let response = try? await client.systemDF(deadline: ImageImportLiveness.probeTimeout) else {
            return false
        }
        return (200..<300).contains(response.status)
    }

    /// Есть ли образ в демоне (`docker image inspect`).
    func hasImage(reference: String) async throws -> Bool {
        let client = try await connectedClient()
        return try await client.hasImage(reference: reference)
    }

    /// Диагностика зависшего `create` (`t_d1bb4b19`): `docker info`, размер
    /// слоёв/диска (`/system/df`) и хвост консоли гостя (dockerd/containerd и
    /// следы ядра/диска). Каждый вопрос — с коротким сроком, чтобы не ждать
    /// тот же зависший демон минутами.
    func createHangReport(seconds: TimeInterval) async -> CreateDiagnosticReport {
        guard let client = try? await connectedClient() else {
            return await StubEngineHost().createHangReport(seconds: seconds)
        }
        return await CreateHangDiagnostics.collect(
            seconds: seconds,
            client: client,
            console: { Self.consoleTail() }
        )
    }

    private static func consoleTail(maxBytes: Int = 128 * 1024) -> String {
        guard let url = consoleLogURL,
              let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        let start = size > UInt64(maxBytes) ? size - UInt64(maxBytes) : 0
        try? handle.seek(toOffset: start)
        let data = (try? handle.readToEnd()) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }

    /// Архитектура образа по данным реестра — до скачивания слоёв.
    func imagePlatform(reference: String) async throws -> ImagePlatformInfo? {
        let client = try await connectedClient()
        return try await client.imagePlatform(reference: reference)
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

    /// Снимает состояние машины в файл: следующий запуск приложения продолжит
    /// с этого места — без загрузки ядра и `dockerd` с нуля.
    ///
    /// Файл пишет сама QEMU (`migrate` в `file:`), приложение только решает,
    /// когда и куда: снимать состояние по ходу работы было бы дорого, а при
    /// убийстве из переключателя приложение сначала уходит в фон — там и
    /// снимаем.
    func saveState(to url: URL) async throws {
        try await runBlocking { [self] in
            lock.lock()
            defer { lock.unlock() }
            guard let instance else {
                throw SnapshotSaveError(.engineGone, detail: L("engine.not.running.in.process"))
            }
            if stead_qemu_save_state(instance, url.path) != 0 {
                // Причину называет движок кодом (`timeout`, `no-space`, …), а не
                // приложение по тексту: формулировки QEMU меняются, коды — нет.
                let token = String(cString: stead_qemu_last_error_code())
                let detail = String(cString: stead_qemu_last_error())
                // Причину называет движок кодом (`timeout`, `no-space`, …), а не
                // приложение по тексту: формулировки QEMU меняются, коды — нет.
                throw SnapshotSaveError(
                    SnapshotSaveFailure(token: token),
                    detail: detail
                )
            }
        }
    }

    /// Снимает паузу, в которой гость приходит из снимка, и подтверждает, что идёт.
    ///
    /// `-incoming` восстанавливает машину вместе с её состоянием, а снимок
    /// снимается с поставленной на паузу машины: `stead_qemu_save_state`
    /// останавливает VCPU, чтобы память не менялась, пока её пишут в файл.
    /// Значит после `loadvm` гость **стоит**: VCPU не запускались, и `dockerd`
    /// не ответит ни через 90, ни через 135 секунд — так и вышло в запуске #104
    /// (13.12: «состояние поднято» в 23:30:24, дальше сплошное «нет ответа»).
    ///
    /// Поэтому здесь цикл «спросить `query-status` → при `paused` послать
    /// `cont` → дождаться `running`». Что делать на каждом ответе, решает
    /// `RestoreResume` в ядре: его поведение проверяется тестами без QEMU и без
    /// телефона, а шов отвечает только за монитор.
    ///
    /// Возвращает, чем кончилось (`running` или `paused→cont`) — это строка
    /// журнала. Не вышел из паузы — бросает с причиной из `RestoreStall`.
    func resumeAfterRestore() async throws -> RestoreResumeReport {
        try await runBlockingResult { [self] in
            lock.lock()
            defer { lock.unlock() }
            guard let instance else { throw HostError.engineNotStarted }
            var resume = RestoreResume()
            while true {
                let verdict = resume.observe(status: guestStatusNow(instance), at: Date())
                switch verdict {
                case .waiting:
                    Thread.sleep(forTimeInterval: resume.limits.pollInterval)
                case .resume:
                    // Отказ команды не решает сам по себе: следующий опрос
                    // покажет, стоит гость по-прежнему или уже пошёл.
                    _ = stead_qemu_resume(instance)
                case .arrived(let report):
                    return report
                case .gaveUp(let stall):
                    throw stall
                }
            }
        }
    }

    /// `query-status` без перехода в очередь: вызывается уже на ней.
    private func guestStatusNow(_ instance: OpaquePointer) -> String? {
        var buffer = [CChar](repeating: 0, count: 64)
        let status = buffer.withUnsafeMutableBufferPointer { pointer in
            stead_qemu_guest_status(instance, pointer.baseAddress, pointer.count)
        }
        guard status == 0 else { return nil }
        return buffer.withUnsafeBufferPointer { pointer in
            pointer.baseAddress.map { String(cString: $0) }
        }
    }

    /// Что движок умеет с состоянием машины — по факту, а не по замыслу.
    ///
    /// Диски QEMU получает в `App/Sources/QEMUShim/shim.c` (`format=raw` у обоих),
    /// состояние снимает миграцией в файл (`stead_qemu_save_state`), а поднимает
    /// `-incoming file:`. Поэтому формат дисков восстановлению не мешает, и в
    /// причинах он появляться не должен: «raw — значит нельзя» было бы неправдой
    /// для этого пути.
    var snapshotCapability: SnapshotCapability {
        SnapshotCapability(
            disks: [
                SnapshotDisk(fileName: GuestImage.diskFileName, format: "raw"),
                SnapshotDisk(fileName: GuestImage.dataFileName, format: "raw"),
            ],
            saveMethod: .fileMigration,
            canRestore: true
        )
    }

    /// Версия QEMU, с которой собран движок: константа QEMU-прослойки,
    /// доступна без запуска ВМ (экран «О программе» при выключенной среде).
    static var qemuVersion: String {
        String(cString: stead_qemu_version())
    }

    /// Отпечаток движка: размер его dylib'а. Подменили QEMU — размер другой,
    /// а снимок от прежнего движка всё равно не загрузится.
    static var engineVersion: String {
        let url = Bundle.main.bundleURL.appendingPathComponent("libqemu-aarch64-softmmu.dylib")
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return "qemu-\(size)"
    }

    /// Просит QEMU сохранить состояние машины для быстрого следующего старта.
    func saveSnapshot() async throws {
        try await runBlocking { [self] in
            lock.lock()
            defer { lock.unlock() }
            guard let instance else { throw HostError.engineNotStarted }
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

    /// То же, но с результатом: часть ответов движка — это данные (чем кончилось
    /// восстановление), а не только «получилось/нет».
    private func runBlockingResult<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
            queue.async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

/// Отметка конца передачи архива из потокового колбэка транспорта.
///
/// Замыкание `onProgress` — `@Sendable` и вызывается с сетевой очереди,
/// поэтому писать в локальную переменную нельзя. Нужна одна дата под замком:
/// первая, когда транспорт сообщил «все байты ушли».
private final class TransferMark: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Date?

    func markIfNeeded(at date: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        if value == nil { value = date }
    }

    var date: Date? {
        lock.lock()
        defer { lock.unlock() }
        return value
    }
}
// MARK: - Быстрая запись слоёв (заморозка ВМ и запись в vdb с iPhone)

extension QEMUEngineHost: OfflineLayerFillHost {
    /// Хост для примитива `OfflineLayerFill`: сам движок.
    func offlineLayerFillHost() -> (any OfflineLayerFillHost)? { self }

    /// Состояние ВМ по QMP. Незапущенный движок — это `stopped`: примитив
    /// умеет офлайн-режим, и поднимать QEMU ради записи слоёв не нужно.
    func vmState() async throws -> VMState {
        try await runBlockingResult { [self] in
            lock.lock()
            defer { lock.unlock() }
            guard let instance else { return .stopped }
            guard let word = guestStatusNow(instance) else {
                throw HostError.startFailed(String(cString: stead_qemu_last_error()))
            }
            switch word {
            case "running":
                return .running
            case "paused":
                return .paused
            default:
                throw HostError.startFailed("гость в неожиданном состоянии: \(word)")
            }
        }
    }

    /// HMP `qemu-io "data" "flush"` после QMP `stop`: кэш диска данных
    /// сбрасывается на файл vdb до того, как в него пишет lwext4.
    func flushDataDisk() async throws {
        try await runBlocking { [self] in
            lock.lock()
            defer { lock.unlock() }
            guard let instance else { throw HostError.engineNotStarted }
            if stead_qemu_flush_data_disk(instance) != 0 {
                throw HostError.startFailed(String(cString: stead_qemu_last_error()))
            }
        }
    }

    /// Одна команда гостевому control-каналу (порт 2376 в госте, у нас —
    /// `dockerPort + 2`). Возвращает строку ответа как есть (`ok`, `err N`).
    func control(_ command: String) async throws -> String {
        let port = dockerPort + 2
        return try await withCheckedThrowingContinuation { continuation in
            controlQueue.async {
                do {
                    let reply = try GuestControlClient(port: port).send(command)
                    continuation.resume(returning: reply)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
