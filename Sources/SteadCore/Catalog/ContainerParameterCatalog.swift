// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Один пункт формы и статьи `docs/docker-params.md`.
///
/// Один источник текстов: и расширенный блок формы, и документация берут
/// название и объяснение отсюда, поэтому «?» в приложении и файл в `docs/`
/// не расходятся.
///
/// Текст — не строка, а ``LocalizedMessage``: название и объяснение живут в
/// каталоге строк (`container.param.<id>.title` / `.help`), а язык выбирает
/// приложение в момент показа. Так форма сервиса говорит на языке человека, а
/// тест ядра держит ключи, а не формулировку.
public struct ContainerParameter: Identifiable, Equatable, Sendable {
    public enum Group: String, CaseIterable, Codable, Sendable {
        case basic
        case network
        case security
        case process
        case health
        case resources
        case storage

        /// Заголовок группы в форме.
        public var title: LocalizedMessage {
            switch self {
            case .basic: return .text("container.param.group.basic.title")
            case .network: return .text("container.param.group.network.title")
            case .security: return .text("container.param.group.security.title")
            case .process: return .text("container.param.group.process.title")
            case .health: return .text("container.param.group.health.title")
            case .resources: return .text("container.param.group.resources.title")
            case .storage: return .text("container.param.group.storage.title")
            }
        }
    }

    /// Идентификатор: для расширенного пункта — ``ContainerOptions/Key``,
    /// для базового — имя поля формы.
    public var id: String
    public var group: Group
    /// Человеческое название: не `--cap-add`, а «Добавить права».
    public var title: LocalizedMessage
    /// Текст «?»: что делает параметр и чем рискует.
    public var help: LocalizedMessage
    /// Пример значения для подсказки в поле. Не переводится: это образец
    /// значения, а не текст для человека.
    public var example: String
    /// Параметр опасен: помечаем в форме и в карточке, но не запрещаем.
    public var risky: Bool
    /// Базовый блок виден без раскрытия.
    public var isBasic: Bool
    /// Поле ``ContainerOptions`` для расширенного пункта; nil — базовое поле формы.
    public var key: ContainerOptions.Key?

    /// Текст «?» для расширенного параметра: первая строка — «Обычно не нужно».
    ///
    /// Так человек до чтения подробностей видит, что это редкая настройка, и не
    /// принимает её за обязательную. Собирается из ``help`` вложенным сообщением,
    /// чтобы текст не разъезжался с документацией, а перевод решал, где стоит
    /// приписка.
    public var helpWithHint: LocalizedMessage {
        guard !isBasic else { return help }
        return LocalizedMessage("container.param.extraHint", .message(help))
    }

    public init(
        id: String,
        group: Group,
        title: LocalizedMessage,
        help: LocalizedMessage,
        example: String = "",
        risky: Bool = false,
        isBasic: Bool = false,
        key: ContainerOptions.Key? = nil
    ) {
        self.id = id
        self.group = group
        self.title = title
        self.help = help
        self.example = example
        self.risky = risky
        self.isBasic = isBasic
        self.key = key
    }
}

/// Каталог параметров: что показываем в форме и что объясняем в документации.
///
/// Здесь только проверенные на устройстве параметры API: чего движок не
/// принимает, того нет и в форме — вместо молчаливого «применилось» человек
/// получает отказ движка с именем параметра (`QEMUEngineHost.friendly`).
public enum ContainerParameterCatalog {
    /// Базовый блок: виден без раскрытия. Четыре поля, без которых не обойтись:
    /// имя, образ, порт и папка. Переменные среды и память — в расширенных:
    /// владелец просил минимальный экран создания.
    public static let basic: [ContainerParameter] = [
        ContainerParameter(
            id: "image",
            group: .basic,
            title: .text("container.param.image.title"),
            help: .text("container.param.image.help"),
            example: "nginx:alpine",
            isBasic: true
        ),
        ContainerParameter(
            id: "name",
            group: .basic,
            title: .text("container.param.name.title"),
            help: .text("container.param.name.help"),
            example: "my-nginx",
            isBasic: true
        ),
        ContainerParameter(
            id: "ports",
            group: .basic,
            title: .text("container.param.ports.title"),
            help: .text("container.param.ports.help"),
            example: "8082:80",
            isBasic: true
        ),
        ContainerParameter(
            id: "volumes",
            group: .basic,
            title: .text("container.param.volumes.title"),
            help: .text("container.param.volumes.help"),
            example: "data:/var/lib/data",
            isBasic: true
        )
    ]

    /// Расширенный блок: 25 параметров под раскрытием «Расширенные».
    public static let advanced: [ContainerParameter] = [
        // Сеть
        ContainerParameter(
            id: ContainerOptions.Key.network.rawValue,
            group: .network,
            title: .text("container.param.network.title"),
            help: .text("container.param.network.help"),
            example: "host",
            key: .network
        ),
        ContainerParameter(
            id: ContainerOptions.Key.hostname.rawValue,
            group: .network,
            title: .text("container.param.hostname.title"),
            help: .text("container.param.hostname.help"),
            example: "mail.local",
            key: .hostname
        ),
        ContainerParameter(
            id: ContainerOptions.Key.dns.rawValue,
            group: .network,
            title: .text("container.param.dns.title"),
            help: .text("container.param.dns.help"),
            example: "1.1.1.1",
            key: .dns
        ),
        ContainerParameter(
            id: ContainerOptions.Key.dnsSearch.rawValue,
            group: .network,
            title: .text("container.param.dns-search.title"),
            help: .text("container.param.dns-search.help"),
            example: "example.local",
            key: .dnsSearch
        ),
        ContainerParameter(
            id: ContainerOptions.Key.dnsOptions.rawValue,
            group: .network,
            title: .text("container.param.dns-option.title"),
            help: .text("container.param.dns-option.help"),
            example: "ndots:2",
            key: .dnsOptions
        ),
        ContainerParameter(
            id: ContainerOptions.Key.extraHosts.rawValue,
            group: .network,
            title: .text("container.param.add-host.title"),
            help: .text("container.param.add-host.help"),
            example: "db:192.168.1.10",
            key: .extraHosts
        ),

        // Права и безопасность
        ContainerParameter(
            id: ContainerOptions.Key.capAdd.rawValue,
            group: .security,
            title: .text("container.param.cap-add.title"),
            help: .text("container.param.cap-add.help"),
            example: "NET_ADMIN",
            risky: true,
            key: .capAdd
        ),
        ContainerParameter(
            id: ContainerOptions.Key.capDrop.rawValue,
            group: .security,
            title: .text("container.param.cap-drop.title"),
            help: .text("container.param.cap-drop.help"),
            example: "NET_RAW",
            key: .capDrop
        ),
        ContainerParameter(
            id: ContainerOptions.Key.privileged.rawValue,
            group: .security,
            title: .text("container.param.privileged.title"),
            help: .text("container.param.privileged.help"),
            risky: true,
            key: .privileged
        ),
        ContainerParameter(
            id: ContainerOptions.Key.securityOpt.rawValue,
            group: .security,
            title: .text("container.param.security-opt.title"),
            help: .text("container.param.security-opt.help"),
            example: "no-new-privileges",
            risky: true,
            key: .securityOpt
        ),
        ContainerParameter(
            id: ContainerOptions.Key.readOnlyRootfs.rawValue,
            group: .security,
            title: .text("container.param.read-only.title"),
            help: .text("container.param.read-only.help"),
            risky: true,
            key: .readOnlyRootfs
        ),
        ContainerParameter(
            id: ContainerOptions.Key.user.rawValue,
            group: .security,
            title: .text("container.param.user.title"),
            help: .text("container.param.user.help"),
            example: "1000",
            key: .user
        ),
        ContainerParameter(
            id: ContainerOptions.Key.sysctls.rawValue,
            group: .security,
            title: .text("container.param.sysctl.title"),
            help: .text("container.param.sysctl.help"),
            example: "net.ipv4.ip_forward=1",
            risky: true,
            key: .sysctls
        ),

        // Процесс
        ContainerParameter(
            id: ContainerOptions.Key.workdir.rawValue,
            group: .process,
            title: .text("container.param.workdir.title"),
            help: .text("container.param.workdir.help"),
            example: "/app",
            key: .workdir
        ),
        ContainerParameter(
            id: ContainerOptions.Key.entrypoint.rawValue,
            group: .process,
            title: .text("container.param.entrypoint.title"),
            help: .text("container.param.entrypoint.help"),
            example: "/docker-entrypoint.sh",
            key: .entrypoint
        ),
        ContainerParameter(
            id: ContainerOptions.Key.cmd.rawValue,
            group: .process,
            title: .text("container.param.cmd.title"),
            help: .text("container.param.cmd.help"),
            example: "nginx -g 'daemon off;'",
            key: .cmd
        ),
        ContainerParameter(
            id: ContainerOptions.Key.initProcess.rawValue,
            group: .process,
            title: .text("container.param.init.title"),
            help: .text("container.param.init.help"),
            key: .initProcess
        ),
        ContainerParameter(
            id: ContainerOptions.Key.stopSignal.rawValue,
            group: .process,
            title: .text("container.param.stop-signal.title"),
            help: .text("container.param.stop-signal.help"),
            example: "SIGINT",
            key: .stopSignal
        ),

        // Здоровье
        ContainerParameter(
            id: ContainerOptions.Key.health.rawValue,
            group: .health,
            title: .text("container.param.health.title"),
            help: .text("container.param.health.help"),
            example: "curl -f http://localhost/",
            key: .health
        ),

        // Ресурсы
        ContainerParameter(
            id: ContainerOptions.Key.cpus.rawValue,
            group: .resources,
            title: .text("container.param.cpus.title"),
            help: .text("container.param.cpus.help"),
            example: "0.5",
            key: .cpus
        ),
        ContainerParameter(
            id: ContainerOptions.Key.pidsLimit.rawValue,
            group: .resources,
            title: .text("container.param.pids-limit.title"),
            help: .text("container.param.pids-limit.help"),
            example: "200",
            key: .pidsLimit
        ),
        ContainerParameter(
            id: ContainerOptions.Key.shmSize.rawValue,
            group: .resources,
            title: .text("container.param.shm-size.title"),
            help: .text("container.param.shm-size.help"),
            example: "256m",
            key: .shmSize
        ),
        ContainerParameter(
            id: ContainerOptions.Key.ulimits.rawValue,
            group: .resources,
            title: .text("container.param.ulimit.title"),
            help: .text("container.param.ulimit.help"),
            example: "nofile=1024:2048",
            key: .ulimits
        ),
        ContainerParameter(
            id: ContainerOptions.Key.restart.rawValue,
            group: .resources,
            title: .text("container.param.restart.title"),
            help: .text("container.param.restart.help"),
            example: "on-failure:3",
            key: .restart
        ),

        // Хранилище
        ContainerParameter(
            id: ContainerOptions.Key.tmpfs.rawValue,
            group: .storage,
            title: .text("container.param.tmpfs.title"),
            help: .text("container.param.tmpfs.help"),
            example: "/tmp:size=64m",
            key: .tmpfs
        )
    ]

    /// Все пункты: сначала базовые, потом расширенные.
    public static let all: [ContainerParameter] = basic + advanced

    /// Пункты по идентификатору.
    public static func parameter(id: String) -> ContainerParameter? {
        all.first { $0.id == id }
    }

    /// Название для человека по полю модели: в ошибках и в карточке.
    public static func title(for key: ContainerOptions.Key) -> LocalizedMessage {
        parameter(id: key.rawValue)?.title ?? LocalizedMessage(key.rawValue)
    }

    /// Пункты выбранной группы в порядке каталога.
    public static func parameters(in group: ContainerParameter.Group) -> [ContainerParameter] {
        all.filter { $0.group == group }
    }
}
