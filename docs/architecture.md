# Архитектура

Слой за слоем, снизу вверх. Всё ниже прочитано из дерева репозитория, а не
пересказано по памяти: путь к файлу под каждым утверждением. Требования — в
`openspec/changes/add-ios-container-runtime/`.

```
┌──────────────────────────────────────────────┐
│ SwiftUI: каталог, сервис, группы, терминал    │  App/Sources/Stead
├──────────────────────────────────────────────┤
│ Обёртки приложения: движок, Safari-окно,     │  App/Sources/Stead/QEMUEngineHost.swift,
│ хранилища                                     │  EngineHosting.swift, SafariView.swift
├──────────────────────────────────────────────┤
│ SteadCore: compose, docker, движок, бюджет,   │  Sources/SteadCore (только Foundation)
│ снапшоты, группы, реестр образов (OCI)        │  Sources/SteadCore/OCI
├──────────────────────────────────────────────┤
│ Store: образы на iPhone (OCI image layout)    │  Application Support/Store,
│ и тома каталогами                             │  App/Sources/Stead/ImageStore.swift
├──────────────────────────────────────────────┤
│ QEMUShim: C-интерфейс к QEMU                  │  App/Sources/QEMUShim
├──────────────────────────────────────────────┤
│ QEMU virt + гостевая Alpine + dockerd         │  guest/build.sh
└──────────────────────────────────────────────┘
```

## Правило слоёв (проверяется одной командой)

`SteadCore` знает **только Foundation**: `grep -rh '^import' Sources/SteadCore | sort -u`
даёт единственную строку `import Foundation`. Ни SwiftUI, ни UIKit, ни WebKit, ни
QEMUShim там нет и быть не может — иначе ядро перестаёт собираться и тестироваться
на Linux (`swift test` в CI-контейнере) и теряет весь смысл.

Обратное направление разрешено и обязательно: приложение зависит от ядра
(`import SteadCore` — 14 файлов в `App/Sources/Stead`).

## Хранилище на телефоне

Данные, которые не обязаны жить в виртуалке, лежат в песочнице приложения —
рядом с каталогом среды, но отдельно от него
(`App/Sources/Stead/ImageStore.swift`):

```
Application Support/Store/
  oci/oci-layout          {"imageLayoutVersion": "1.0.0"}
  oci/index.json          дескриптор на образ: ссылка, digest, размер, платформа
  oci/blobs/sha256/<hex>  конфиги и слои как пришли из реестра, дедуп по digest
  oci/tmp/                недокачанные слои; вычищается при старте приложения
  images.json             плоский список для вкладки «Образы»
  volumes/<имя>/          данные томов каталогами (этап 3)
```

Образ качается не через `dockerd`, а напрямую по OCI Distribution API
(`Sources/SteadCore/OCI/RegistryClient.swift`): токен → манифест (`linux/arm64`
из манифест-листа) → слои потоком с SHA-256 по ходу. Поэтому «Скачать» работает
при выключенном движке, а в движок образ попадает при старте среды
(`POST /images/load`, этап 4). `docker-data.img` остаётся служебным состоянием
docker — сюда не пишем.

## Ключевые решения

**Интерпретатор, а не JIT.** JIT недоступен в App Store, гипервизор закрыт приватным
entitlement. QEMU TCI — единственный путь, проходящий ревью по правилу 2.5.2
(код в VM/интерпретаторе выведен из запрета на динамический код). Цена измерена:
21–22 Мбит/с на nginx, холодная загрузка 1 мин 50 с.

**Docker по требованию, без автозапуска.** Приложение открывается, не поднимая ВМ:
списки берутся из хранилища iPhone, строка состояния говорит «Docker не
запущен». ВМ поднимается первым контейнером (или кнопкой «Запустить Docker»), а
через `EngineDemand.idleStopDelay` (60 с) после остановки последнего контейнера
выключается со снятием состояния — следующий подъём идёт из снимка, а не
холодной загрузкой. На первом запуске после установки сверху висит баннер
настройки (первая загрузка Docker и базовая точка отката). Одна строка состояния
(`EngineStatus`) показывается на всех вкладках и отражает ответ демона, а не
намерение интерфейса (`Sources/SteadCore/Engine/EngineDemand.swift`).

**Снапшот как основной путь запуска.** 1,5 с против 1 мин 50 с. Снапшот привязан к
конфигурации машины, поэтому смена памяти или ядер требует холодной загрузки —
интерфейс предупреждает об этом заранее (`Sources/SteadCore/Engine/Snapshot.swift`,
`MemoryBudget.swift`).

**Готовый `dockerd`, без своего рантайма.** Контейнеры, образы, сети и тома — штатные
docker-сущности. Приложение не изобретает формат образов и не реализует OCI
(`Sources/SteadCore/Docker/Client.swift` — тонкий HTTP-клиент к сокету докера
внутри гостя).

**Доступ только к контейнерам.** Гостевая система скрыта: нет оболочки хоста, нет
файловых путей, нет выбора дистрибутива. Пользователь видит сервисы и ресурсы.

**Память считается, а не угадывается.** `DeviceProfile` даёт потолок по модели,
`SectionBudget` — сколько остаётся контейнерам, `BudgetCalculator` не даёт запустить
набор, который не поместится.

**Страница сервиса открывается системным Safari, а не своим `WKWebView`.** Движок
QEMU поднимается в процессе приложения (`dlopen` + `qemu_main_loop` в
`App/Sources/QEMUShim/shim.c`), поэтому фон для него — пауза: iOS
приостанавливает всё приложение. Уход в системный Safari означает сворачивание, то
есть остановку сервиса, поэтому страницу показывает `SFSafariViewController`
(`App/Sources/Stead/SafariView.swift`) — тот же Safari, но поверх приложения.
Своего окна с адресной строкой нет: поведение Safari (авторизация, cookies,
autofill, «Поделиться», читалка) нельзя повторить руками без расхождений, и на
другом устройстве этих обвязок всё равно не будет. Адрес один — `http://<ip
телефона>:<порт>`, при отсутствии сети loopback `http://127.0.0.1:<порт>`. Уход в
фон помечает среду как приостановленную: показывать «работает» после этого нельзя.

## Где что лежит

| Путь | Роль |
|---|---|
| `Sources/SteadCore/Compose/` | модель compose, загрузчик, подстановка переменных, порты |
| `Sources/SteadCore/Docker/` | модели API, клиент, демультиплексор логов, маскировка (`LogMasking.swift`, `LogScrubber.swift`), архитектура образа (`ImagePlatform.swift`), удаление (`ContainerRemoval.swift`) |
| `Sources/SteadCore/Engine/` | состояние движка, загрузка и пауза (`BootResume`, `EngineStop`, `ScenePark`), сторож зависаний (`BootWatch`, `BootFailure`), снапшоты, бюджет памяти, лог прогона |
| `Sources/SteadCore/OCI/` | хранилище образов на iPhone: OCI image layout (`ImageLayout`), клиент реестра (`RegistryClient`, `RegistryTransport`), список для интерфейса (`ImageCatalog`), SHA-256 без внешних зависимостей |
| `Sources/SteadCore/Catalog/` | каталог сервисов, черновик сервиса и проверка архитектуры образа, подсказки образов, принадлежность контейнера |
| `Sources/SteadCore/Groups/` | группы сервисов (`ServiceGroup.swift`) |
| `Sources/SteadCore/YAML/` | минимальный разборщик YAML (`MiniYAML.swift`) — без внешних зависимостей |
| `Sources/SteadCore/ServiceAddress.swift` | loopback-адрес сервиса и адрес для другого устройства |
| `App/Sources/Stead/` | экраны (`Views.swift`, `AddServiceView.swift`, `GroupViews.swift`, `LogScreens.swift`), `AppModel.swift`, системный Safari поверх приложения (`SafariView.swift`), движок (`QEMUEngineHost.swift`, `EngineHosting.swift`), хранилища (`CustomServiceStore.swift`, `ServiceGroupStore.swift`), хранилище образов на телефоне (`ImageStore.swift`) и сеть реестра (`URLSessionRegistryTransport.swift`) |
| `App/Sources/QEMUShim/` | C-шов к QEMU: `include/QEMUShim.h`, `shim.c` |
| `App/Sources/CZlib/` | zlib отдельным модулем (распаковка гостевого образа) |
| `guest/build.sh` | сборка гостевого образа |
| `scripts/fetch-frameworks.sh` | сборка QEMU для iOS (macOS) |
| `Tests/SteadCoreTests/` | 23 файла тестов ядра — поведение, а не «компилируется» |
| `scripts/` | сборка, установка и проверки: `test.sh`, `ios.sh`, `install.sh`, `a11y-labels.py`, `l10n-audit.py` |

## Чего нельзя

1. **Импортировать в `SteadCore` что-либо, кроме Foundation** (SwiftUI, UIKit,
   WebKit, QEMUShim, CZlib). Проверка — команда из раздела «Правило слоёв».
2. **Ходить в docker мимо `Docker/Client.swift`** — никаких своих `URLSession` к
   сокету из экранов и обёрток приложения. Реестр образов — не docker: сеть к нему
   идёт через `RegistryTransport`/`RegistryClient` в `SteadCore/OCI`, и это правило
   не обходит.
3. **Держать состояние среды в экранах.** Источник истины — `EngineState`/`AppModel`;
   вьюха рисует состояние, а не решает, работает ли гость.
4. **Тянуть внешние зависимости в ядро.** Пакет специально без зависимостей: YAML и
   разбор compose — свои (`YAML/MiniYAML.swift`), а не SwiftPM-пакеты.
5. **Писать в файлы пользователя и в `catalog.yaml` из UI напрямую** — только через
   `CustomServiceStore` и каталог.
6. **Логировать секреты и значения переменных окружения** — на это есть
   `LogMasking.swift` и `LogScrubber.swift`; обход этих двух файлов недопустим.
7. **Класть фреймворки и гостевые образы в git** — их там нет (`.gitignore`),
   собираются `scripts/fetch-engine.sh` и `guest/build.sh`.

Нарушение слоя — повод вернуть правку на исправление до push в `develop`, а не
«долг на потом»: правило, нарушенное однажды, перестаёт быть правилом.

## Как этот документ живёт

Ведёт роль `architect`. Меняется вместе с кодом, отдельной небольшой правкой прямо
в `develop` (без PR), а не «догоню потом»: документ, который врёт, хуже
отсутствующего — на него ссылаются все остальные роли (`README.md`,
`docs/scenarios.md`).
