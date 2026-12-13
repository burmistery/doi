# Stead — контейнеры на iPhone

[![CI](https://github.com/burmistery/stead/actions/workflows/ci.yml/badge.svg)](https://github.com/burmistery/stead/actions/workflows/ci.yml)

Портативный сервер в кармане: приложение для iOS, которое запускает Docker-контейнеры
внутри себя, без внешнего хоста и без sideload. Гостевая Linux-среда исполняется
интерпретатором QEMU — это единственный путь, проходящий в App Store (правило 2.5.2
выводит код, исполняемый в VM или интерпретаторе, из запрета на динамический код).

Планы, требования и решения живут в OpenSpec: `openspec/changes/add-ios-container-runtime/`.
Что и кому продаём — сценарии, вердикты, хайп-демо и kill-лист формулировок — в
`docs/scenarios.md`.

## Что уже есть

| Часть | Состояние |
|---|---|
| `SteadCore` — модель и разбор Compose | работает, покрыто тестами |
| Подстановка `${VAR:-default}`, `.env`, якоря и `<<` | работает, покрыто тестами |
| Порты, конфликты портов, лимиты памяти, бюджет | работает, покрыто тестами |
| Состояние движка, политика снапшотов | работает, покрыто тестами |
| Клиент Docker API (контейнеры, образы, сборка, логи, stats) | работает, покрыто тестами |
| Каталог сервисов | пуст намеренно: формат записи и проверки при загрузке есть (`Sources/SteadCore/Resources/catalog.yaml`), готовые рецепты убраны в изменении `add-custom-services` — сервис добавляет пользователь кнопкой «+» |
| UI (SwiftUI) | экраны собраны и работают на устройстве: контейнеры, образы, тома, настройки, встроенный браузер; ставится и с Linux через `./scripts/ios.sh deploy`, прогоны — `docs/qa/` |
| Встраивание QEMU | сделано: `guest.img.zlib` (~171 МБ) и `vmlinuz` лежат в бандле приложения, гость запускается на телефоне |
| Гостевой образ | собран скриптом `guest/build.sh` (нужен Docker или Podman), артефакт — в бандле приложения |

## Сборка

Ядро и тесты (Linux или macOS, Swift 6.3):

```sh
./scripts/test.sh
```

На Fedora нужен флаг `-Xlinker --allow-shlib-undefined`: XCTest на Linux линкует
`FoundationNetworking`, собранную против символьных версий libcurl из Ubuntu.
Скрипт добавляет флаг сам; в CI используется контейнер `swift:6.3`, где этой
проблемы нет.

Приложение (нужен macOS с Xcode 16.4+; релиз — через CI):

```sh
./scripts/doctor.sh             # проверит macOS, Xcode, место
brew install xcodegen
xcodegen generate
open Stead.xcodeproj
```

Собрать и поставить на свой iPhone можно и с Linux, без Mac — через `xtool`:

```sh
./scripts/ios.sh doctor         # xtool, SDK, Apple ID, usbmuxd, устройство, ресурсы
./scripts/ios.sh deploy         # собрать, подписать, установить, запустить
./scripts/ios.sh logs           # консоль приложения
./scripts/ios.sh watch          # пересборка на каждое сохранение
```

Один раз на машине нужны `xtool`, Apple ID, iOS SDK, запущенный `usbmuxd` и
`pymobiledevice3` для логов — пошагово в `docs/ios-device.md`.

Подробный чек-лист для чужого Mac — `docs/build.md`. Сборка QEMU и подпись для
App Store идут в macOS-раннере CI (`.github/workflows/release.yml`), локальный Mac
для этого не нужен.

Гостевой образ (Linux или macOS, Docker или Podman):

```sh
CONTAINER_CLI=podman ./guest/build.sh
```

## Чего здесь сознательно нет

- JIT и sideload: продукт живёт только в App Store.
- Доступа к гостевой системе: ни оболочки хоста, ни файловых путей, ни выбора дистрибутива.
  Пользователь видит сервисы, контейнеры и ресурсы.
- Эмуляции `amd64`, `--privileged`, `--device`, `--network host`.
- Kubernetes, swarm, удалённых контекстов.

## Замеры, на которых всё стоит

iPhone 16 Pro Max, UTM SE, Alpine 3.25, QEMU 9.2 `virt`:

- холодная загрузка до логина — 1 мин 50 с;
- восстановление из снапшота — 1,5 с;
- nginx по локальной сети — 21–22 Мбит/с, отклик 10–30 мс;
- 4 параллельных потока — 16 Мбит/с суммарно, то есть не масштабируется.

Подробности в `docs/benchmarks/`.

## Лицензия

GPL-2.0 (`LICENSE`). Приложение — производная от QEMU, поэтому распространяется
под той же лицензией. Список компонентов и их авторов — в `NOTICE`.
