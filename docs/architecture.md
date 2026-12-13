# Архитектура

Слой за слоем, снизу вверх. Всё ниже прочитано из дерева репозитория, а не
пересказано по памяти: путь к файлу под каждым утверждением. Требования — в
`openspec/changes/add-ios-container-runtime/`.

```
┌──────────────────────────────────────────────┐
│ SwiftUI: каталог, сервис, группы, терминал    │  App/Sources/Stead
├──────────────────────────────────────────────┤
│ Обёртки приложения: движок, веб-просмотр,     │  App/Sources/Stead/QEMUEngineHost.swift,
│ хранилища                                     │  EngineHosting.swift, BrowserView.swift
├──────────────────────────────────────────────┤
│ SteadCore: compose, docker, OCI, движок,      │  Sources/SteadCore (только Foundation)
│ бюджет, снапшоты, группы                      │
├──────────────────────────────────────────────┤
│ Store: образы и метаданные на iPhone          │  Library/Application Support/Store
│ (OCI-layout), читается без движка             │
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

## Ключевые решения

**Интерпретатор, а не JIT.** JIT недоступен в App Store, гипервизор закрыт приватным
entitlement. QEMU TCI — единственный путь, проходящий ревью по правилу 2.5.2
(код в VM/интерпретаторе выведен из запрета на динамический код). Цена измерена:
21–22 Мбит/с на nginx, холодная загрузка 1 мин 50 с.

**Снапшот как основной путь запуска.** 1,5 с против 1 мин 50 с. Снапшот привязан к
конфигурации машины, поэтому смена памяти или ядер требует холодной загрузки —
интерфейс предупреждает об этом заранее (`Sources/SteadCore/Engine/Snapshot.swift`,
`MemoryBudget.swift`).

**Готовый `dockerd`, без своего рантайма.** Контейнеры, образы, сети и тома — штатные
docker-сущности. Приложение не изобретает формат образов и не реализует OCI
(`Sources/SteadCore/Docker/Client.swift` — тонкий HTTP-клиент к сокету докера
внутри гостя).

**Данные о сущностях — на iPhone, движок — только исполнение.** Образы, скачанные
приложением, лежат в OCI image layout в песочнице (`Sources/SteadCore/OCI/`,
`App/Sources/Stead/ImageStore.swift`): реестр отдаёт блобы как есть, приложение их
не переупаковывает и не распаковывает — формат не изобретается, используется
штатный. Скачивание идёт напрямую по OCI Distribution API, без `dockerd`, поэтому
работает при остановленном движке; в движок образы попадают загрузкой отдельным
этапом (`docs/iphone-side-data.md`). Список образов — объединение хранилища и
ответа демона (`Sources/SteadCore/OCI/ImageCatalog.swift`): при выключенной среде
скачанное всё равно видно.

**Доступ только к контейнерам.** Гостевая система скрыта: нет оболочки хоста, нет
файловых путей, нет выбора дистрибутива. Пользователь видит сервисы и ресурсы.

**Память считается, а не угадывается.** `DeviceProfile` даёт потолок по модели,
`SectionBudget` — сколько остаётся контейнерам, `BudgetCalculator` не даёт запустить
набор, который не поместится.

**Веб-просмотр внутри приложения, а не Safari.** Движок QEMU поднимается в
процессе приложения (`dlopen` + `qemu_main_loop` в
`App/Sources/QEMUShim/shim.c`), поэтому фон для него — пауза: iOS
приостанавливает всё приложение. Системный браузер означает сворачивание, то
есть остановку сервиса. Отсюда `WKWebView` внутри приложения
(`App/Sources/Stead/BrowserView.swift`) и адрес `http://127.0.0.1:<порт>`,
который не зависит от Wi-Fi и не требует разрешения на локальную сеть. Страницы
переживают закрытие окна. Уход в фон помечает среду как приостановленную и
освобождает страницы: показывать «работает» после этого нельзя.

## Где что лежит

| Путь | Роль |
|---|---|
| `Sources/SteadCore/Compose/` | модель compose, загрузчик, подстановка переменных, порты |
| `Sources/SteadCore/Docker/` | модели API, клиент, демультиплексор логов, маскировка (`LogMasking.swift`, `LogScrubber.swift`), архитектура образа (`ImagePlatform.swift`), удаление (`ContainerRemoval.swift`) |
| `Sources/SteadCore/Engine/` | состояние движка, загрузка и пауза (`BootResume`, `EngineStop`, `ScenePark`), сторож зависаний (`BootWatch`, `BootFailure`), снапшоты, бюджет памяти, лог прогона |
| `Sources/SteadCore/Catalog/` | каталог сервисов, черновик сервиса и проверка архитектуры образа, подсказки образов, принадлежность контейнера |
| `Sources/SteadCore/Groups/` | группы сервисов (`ServiceGroup.swift`) |
| `Sources/SteadCore/YAML/` | минимальный разборщик YAML (`MiniYAML.swift`) — без внешних зависимостей |
| `Sources/SteadCore/OCI/` | OCI image layout на диске (`ImageLayout.swift`), клиент реестра (`RegistryClient.swift`, `RegistryTransport.swift`), свой SHA-256 (`SHA256.swift`), объединённый список образов (`ImageCatalog.swift`) |
| `Sources/SteadCore/ServiceAddress.swift` | loopback-адрес сервиса и адрес для другого устройства |
| `App/Sources/Stead/` | экраны (`Views.swift`, `AddServiceView.swift`, `GroupViews.swift`, `LogScreens.swift`), `AppModel.swift`, веб-просмотр (`BrowserView.swift`), движок (`QEMUEngineHost.swift`, `EngineHosting.swift`), хранилище образов (`ImageStore.swift`, сеть реестра — `URLSessionRegistryTransport.swift`), хранилища (`CustomServiceStore.swift`, `ServiceGroupStore.swift`) |
| `App/Sources/QEMUShim/` | C-шов к QEMU: `include/QEMUShim.h`, `shim.c` |
| `App/Sources/CZlib/` | zlib отдельным модулем (распаковка гостевого образа) |
| `guest/build.sh` | сборка гостевого образа |
| `scripts/fetch-frameworks.sh` | сборка QEMU для iOS (macOS) |
| `Tests/SteadCoreTests/` | 23 файла тестов ядра — поведение, а не «компилируется» |
| `scripts/` | проверка и устройство: `test.sh`, `ios.sh`, `devcheck.py`, `qa-walk.py` |

## Чего нельзя

1. **Импортировать в `SteadCore` что-либо, кроме Foundation** (SwiftUI, UIKit,
   WebKit, QEMUShim, CZlib). Проверка — команда из раздела «Правило слоёв».
2. **Ходить в docker мимо `Docker/Client.swift`** — никаких своих `URLSession` к
   сокету из экранов и обёрток приложения.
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

Нарушение слоя — повод для `REQUEST CHANGES` на ревью, а не «долг на потом»:
правило, нарушенное однажды, перестаёт быть правилом.

## Как этот документ живёт

Ведёт роль `architect`. Меняется вместе с кодом, отдельным маленьким PR в `develop`,
а не «догоню потом»: документ, который врёт, хуже отсутствующего — на него
ссылаются все остальные роли (`README.md`, `docs/scenarios.md`).
