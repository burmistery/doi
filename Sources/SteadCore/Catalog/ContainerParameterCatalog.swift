// SPDX-License-Identifier: GPL-2.0-only OR MIT
// Copyright (C) 2026 Stead contributors

import Foundation

/// Один пункт формы и статьи `docs/docker-params.md`.
///
/// Один источник текстов: и расширенный блок формы, и документация берут
/// название и объяснение отсюда, поэтому «?» в приложении и файл в `docs/`
/// не расходятся.
public struct ContainerParameter: Identifiable, Equatable, Sendable {
    public enum Group: String, CaseIterable, Codable, Sendable {
        case basic
        case network
        case security
        case process
        case health
        case resources
        case storage
        /// Переменные среды и интерактивный режим: не параметры `docker run`,
        /// а поля формы, которые владелец попросил убрать в список параметров.
        case runtime

        /// Заголовок группы в форме.
        public var title: String {
            switch self {
            case .basic: return "Основное"
            case .network: return "Сеть"
            case .security: return "Права и безопасность"
            case .process: return "Процесс"
            case .health: return "Здоровье"
            case .resources: return "Ресурсы"
            case .storage: return "Хранилище"
            case .runtime: return "Запуск и режим"
            }
        }
    }

    /// Поле формы, которое не является параметром `docker run`.
    ///
    /// Переменные среды, память и интерактивный режим жили отдельными блоками
    /// базового экрана; теперь они добавляются из того же списка, что и
    /// параметры docker, и в форме видны только добавленные.
    public enum Field: String, CaseIterable, Sendable {
        case environment
        case memory
        case interactive
    }

    /// Идентификатор: для расширенного пункта — ``ContainerOptions/Key``,
    /// для базового — имя поля формы.
    public var id: String
    public var group: Group
    /// Человеческое название: не `--cap-add`, а «Добавить права».
    public var title: String
    /// Текст «?»: что делает параметр и чем рискует.
    public var help: String
    /// Пример значения для подсказки в поле.
    public var example: String
    /// Параметр опасен: помечаем в форме и в карточке, но не запрещаем.
    public var risky: Bool
    /// Базовый блок виден без раскрытия.
    public var isBasic: Bool
    /// Поле ``ContainerOptions`` для расширенного пункта; nil — базовое поле формы.
    public var key: ContainerOptions.Key?
    /// Поле формы вне ``ContainerOptions``: переменные среды, память, интерактив.
    /// nil — обычный пункт, у которого есть ``key``.
    public var field: Field?

    /// Текст «?» для расширенного параметра: первая строка — «Обычно не нужно».
    ///
    /// Так человек до чтения подробностей видит, что это редкая настройка, и не
    /// принимает её за обязательную. Собирается из ``help``, чтобы текст не
    /// разъезжался с документацией.
    public var helpWithHint: String {
        guard !isBasic else { return help }
        return "Обычно не нужно.\n" + help
    }

    public init(
        id: String,
        group: Group,
        title: String,
        help: String,
        example: String = "",
        risky: Bool = false,
        isBasic: Bool = false,
        key: ContainerOptions.Key? = nil,
        field: Field? = nil
    ) {
        self.id = id
        self.group = group
        self.title = title
        self.help = help
        self.example = example
        self.risky = risky
        self.isBasic = isBasic
        self.key = key
        self.field = field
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
            title: "Образ",
            help: "Что запускаем: имя образа из реестра, например nginx:alpine.",
            example: "nginx:alpine",
            isBasic: true
        ),
        ContainerParameter(
            id: "name",
            group: .basic,
            title: "Имя контейнера",
            help: "Как контейнер называется в docker. Пусто — приложение придумает само.",
            example: "my-nginx",
            isBasic: true
        ),
        ContainerParameter(
            id: "ports",
            group: .basic,
            title: "Порты",
            help: "Что открыть наружу: порт на телефоне и порт внутри контейнера.",
            example: "8082:80",
            isBasic: true
        ),
        ContainerParameter(
            id: "volumes",
            group: .basic,
            title: "Тома",
            help: "Постоянные данные: имя тома и путь внутри контейнера.",
            example: "data:/var/lib/data",
            isBasic: true
        )
    ]

    /// Расширенный блок: 24 параметра под раскрытием «Расширенные».
    public static let advanced: [ContainerParameter] = [
        // Сеть
        ContainerParameter(
            id: ContainerOptions.Key.hostname.rawValue,
            group: .network,
            title: "Имя хоста внутри контейнера",
            help: "Как контейнер видит сам себя: имя в `hostname` и в приглашении оболочки. Нужно, когда сервис подписывает письма или строит ссылки на себя.",
            example: "mail.local",
            key: .hostname
        ),
        ContainerParameter(
            id: ContainerOptions.Key.dns.rawValue,
            group: .network,
            title: "DNS-серверы",
            help: "Какие серверы имён использовать вместо выданных средой. Полезно, если локальные имена не находятся; можно указать несколько.",
            example: "1.1.1.1",
            key: .dns
        ),
        ContainerParameter(
            id: ContainerOptions.Key.dnsSearch.rawValue,
            group: .network,
            title: "Домены поиска DNS",
            help: "Короткие имена достраиваются этими доменами: `nas` станет `nas.example.local`. Несколько значений — по одному в строке.",
            example: "example.local",
            key: .dnsSearch
        ),
        ContainerParameter(
            id: ContainerOptions.Key.dnsOptions.rawValue,
            group: .network,
            title: "Параметры DNS",
            help: "Тонкости работы с серверами имён: например, `ndots:2` велит сначала пробовать короткое имя, потом полное.",
            example: "ndots:2",
            key: .dnsOptions
        ),
        ContainerParameter(
            id: ContainerOptions.Key.extraHosts.rawValue,
            group: .network,
            title: "Свои записи hosts",
            help: "Дополнительные пары «имя:адрес» в /etc/hosts контейнера. Нужно, когда сервис должен обращаться к устройству по имени, а не по адресу; `host-gateway` указывает на саму среду.",
            example: "db:192.168.1.10",
            key: .extraHosts
        ),

        // Права и безопасность
        ContainerParameter(
            id: ContainerOptions.Key.capAdd.rawValue,
            group: .security,
            title: "Добавить права",
            help: "Разрешить контейнеру больше, чем по умолчанию, например управлять сетью (NET_ADMIN). Права, которых нет в образе по умолчанию, дают только здесь.",
            example: "NET_ADMIN",
            risky: true,
            key: .capAdd
        ),
        ContainerParameter(
            id: ContainerOptions.Key.capDrop.rawValue,
            group: .security,
            title: "Убрать права",
            help: "Запретить контейнеру часть прав из обычного набора. Так сервис становится менее опасным, если ему не нужен, например, NET_RAW.",
            example: "NET_RAW",
            key: .capDrop
        ),
        ContainerParameter(
            id: ContainerOptions.Key.privileged.rawValue,
            group: .security,
            title: "Привилегированный режим",
            help: "Контейнер получает почти неограниченный доступ к среде. Это нужно редким сервисам вроде VPN, и это же снимает почти всю защиту: включай, только если без этого сервис не работает.",
            risky: true,
            key: .privileged
        ),
        ContainerParameter(
            id: ContainerOptions.Key.securityOpt.rawValue,
            group: .security,
            title: "Правила безопасности",
            help: "Ужесточить или ослабить защиту: например, `no-new-privileges` запрещает процессам получать новые права. Значение — как у `docker run --security-opt`.",
            example: "no-new-privileges",
            risky: true,
            key: .securityOpt
        ),
        ContainerParameter(
            id: ContainerOptions.Key.readOnlyRootfs.rawValue,
            group: .security,
            title: "Корень только для чтения",
            help: "Файловая система контейнера не меняется: случайная запись в образ невозможна. Сервисам, которые пишут в свой каталог, нужны тома или tmpfs, иначе они упадут.",
            risky: true,
            key: .readOnlyRootfs
        ),
        ContainerParameter(
            id: ContainerOptions.Key.user.rawValue,
            group: .security,
            title: "Пользователь контейнера",
            help: "От чьего имени работать внутри контейнера: номер или имя, можно с группой. Пусто — как указано в образе.",
            example: "1000",
            key: .user
        ),
        ContainerParameter(
            id: ContainerOptions.Key.sysctls.rawValue,
            group: .security,
            title: "Параметры ядра",
            help: "Настройки ядра только для этого контейнера: например, `net.ipv4.ip_forward=1`. Движок может отказать, если параметр не позволено менять внутри контейнера.",
            example: "net.ipv4.ip_forward=1",
            risky: true,
            key: .sysctls
        ),

        // Процесс
        ContainerParameter(
            id: ContainerOptions.Key.workdir.rawValue,
            group: .process,
            title: "Рабочий каталог",
            help: "Каталог, с которого начнётся процесс контейнера. Относительные пути в команде считаются от него.",
            example: "/app",
            key: .workdir
        ),
        ContainerParameter(
            id: ContainerOptions.Key.entrypoint.rawValue,
            group: .process,
            title: "Точка входа",
            help: "Программа, которая запускается вместо указанной в образе. Обычно трогать не нужно; поле для случаев вроде своего сервера в чужом образе.",
            example: "/docker-entrypoint.sh",
            key: .entrypoint
        ),
        ContainerParameter(
            id: ContainerOptions.Key.cmd.rawValue,
            group: .process,
            title: "Команда",
            help: "Аргументы запуска — то, что в `docker run` пишут после образа. Заменяет команду из образа.",
            example: "nginx -g 'daemon off;'",
            key: .cmd
        ),
        ContainerParameter(
            id: ContainerOptions.Key.initProcess.rawValue,
            group: .process,
            title: "Свой init",
            help: "Маленький процесс первым в контейнере: подбирает завершённые дочерние процессы и передаёт сигналы. Помогает сервисам, которые не умеют быть первыми в контейнере, корректно останавливаться.",
            key: .initProcess
        ),
        ContainerParameter(
            id: ContainerOptions.Key.stopSignal.rawValue,
            group: .process,
            title: "Сигнал остановки",
            help: "Чем просить контейнер завершиться. По умолчанию SIGTERM; некоторым сервисам нужен, например, SIGINT.",
            example: "SIGINT",
            key: .stopSignal
        ),

        // Здоровье
        ContainerParameter(
            id: ContainerOptions.Key.health.rawValue,
            group: .health,
            title: "Проверка здоровья",
            help: "Движок сам проверяет, что сервис жив, и отмечает контейнер больным, когда проверка перестала проходить. Команда выполняется внутри контейнера; интервал и таймаут — со `s` и `m`.",
            example: "curl -f http://localhost/",
            key: .health
        ),

        // Ресурсы
        ContainerParameter(
            id: ContainerOptions.Key.cpus.rawValue,
            group: .resources,
            title: "Лимит процессора",
            help: "Сколько ядер может занять контейнер: 0.5 — половина одного ядра. Ограничение действует как потолок, а не как резерв.",
            example: "0.5",
            key: .cpus
        ),
        ContainerParameter(
            id: ContainerOptions.Key.pidsLimit.rawValue,
            group: .resources,
            title: "Лимит процессов",
            help: "Сколько процессов разрешено внутри контейнера. Защищает среду от сервиса, который плодит процессы и съедает память.",
            example: "200",
            key: .pidsLimit
        ),
        ContainerParameter(
            id: ContainerOptions.Key.shmSize.rawValue,
            group: .resources,
            title: "Размер /dev/shm",
            help: "Память под общий каталог /dev/shm: по умолчанию 64 МБ, а базам данных и браузерам внутри контейнера бывает нужно больше.",
            example: "256m",
            key: .shmSize
        ),
        ContainerParameter(
            id: ContainerOptions.Key.ulimits.rawValue,
            group: .resources,
            title: "Лимиты ресурсов процесса",
            help: "Системные пределы вроде числа открытых файлов. Вид `имя=мягкий:жёсткий`, например `nofile=1024:2048`.",
            example: "nofile=1024:2048",
            key: .ulimits
        ),
        ContainerParameter(
            id: ContainerOptions.Key.restart.rawValue,
            group: .resources,
            title: "Перезапуск при падении",
            help: "`no` — не перезапускать. `on-failure` — поднимать после аварийного завершения, можно с числом попыток (`on-failure:3`). Перезапуск после выключения среды не поддерживаем: приложение не знало бы о таком контейнере.",
            example: "on-failure:3",
            key: .restart
        ),

        // Хранилище
        ContainerParameter(
            id: ContainerOptions.Key.tmpfs.rawValue,
            group: .storage,
            title: "Временные каталоги в памяти",
            help: "Каталог, который живёт в памяти и исчезает вместе с контейнером. Полезно для кешей и временных файлов; размер можно ограничить: `/tmp:size=64m`.",
            example: "/tmp:size=64m",
            key: .tmpfs
        )
    ]

    /// «Свои» поля формы: переменные среды, память и интерактивный режим.
    ///
    /// Владелец просил убрать их с базового экрана в тот же список добавления
    /// параметров: базовый экран — только имя, образ, порт и папка. Это не
    /// параметры `docker run`, а поля записи сервиса, поэтому они отдельным
    /// списком: у них нет ``ContainerOptions/Key``.
    public static let formFields: [ContainerParameter] = [
        ContainerParameter(
            id: ContainerParameter.Field.environment.rawValue,
            group: .runtime,
            title: "Переменные среды",
            help: "Настройки, которые контейнер видит изнутри: часовой пояс, адрес базы, логин. По паре «ключ=значение» в строке, например `TZ=Europe/Moscow`; значений может быть сколько угодно.",
            example: "KEY=VALUE",
            field: .environment
        ),
        ContainerParameter(
            id: ContainerParameter.Field.memory.rawValue,
            group: .resources,
            title: "Ограничение памяти",
            help: "Сколько памяти контейнеру разрешено занять. Больше лимита он не возьмёт: при нехватке движок завершит процесс, а не отдаст ему память других сервисов. Пока пункт не добавлен, действует обычный лимит — 256 МБ.",
            example: "512 МБ",
            field: .memory
        ),
        ContainerParameter(
            id: ContainerParameter.Field.interactive.rawValue,
            group: .runtime,
            title: "Интерактивный режим",
            help: "Включает окно терминала у контейнера: команды выполняются в оболочке образа, по одной. Нужно для образов вроде busybox, с которыми работают из шелла. Если оболочки в образе нет, терминал не поможет.",
            example: "-i -t",
            field: .interactive
        )
    ]

    /// Все пункты: сначала базовые, потом расширенные, потом «свои» поля формы.
    public static let all: [ContainerParameter] = basic + advanced + formFields

    /// Пункты по идентификатору.
    public static func parameter(id: String) -> ContainerParameter? {
        all.first { $0.id == id }
    }

    /// Название для человека по полю модели: в ошибках и в карточке.
    public static func title(for key: ContainerOptions.Key) -> String {
        parameter(id: key.rawValue)?.title ?? key.rawValue
    }

    /// Пункты выбранной группы в порядке каталога.
    public static func parameters(in group: ContainerParameter.Group) -> [ContainerParameter] {
        all.filter { $0.group == group }
    }
}
