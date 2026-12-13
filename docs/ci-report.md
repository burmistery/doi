# CI: прогоны, что было сломано, что проверено на телефоне

Отчёт по карточке «Stead 6/6 (v4): починить сборку в GitHub Actions и доказать
артефактом». Дата — 13 декабря 2026.

## Итог

| Что | Значение |
|---|---|
| Зелёный прогон | <https://github.com/burmistery/stead/actions/runs/49050572024> (`CI`, success, оба job'а) |
| Он же на коммите с этим отчётом | <https://github.com/burmistery/stead/actions/runs/49051589601> (`e3c91e7`, success, оба job'а) |
| Коммит | `ded65a38ecc327be7ff37155a01f5a8f5da1d6a8` |
| Артефакт | `stead-ios-unsigned` → `Stead-unsigned.ipa`, **1 833 939 байт** |
| sha256 артефакта | `9d19a5667b11afb34af2048a785a2d98f90e6846f3c7758bf82753e90242fbba` (сверен после скачивания) |
| Тесты в CI | Linux-джоб: **104 теста, 19 сьютов, 0 падений**; шаг-гейт требует итоговую строку XCTest |
| Установка на iPhone | 13.12, 04:27 MSK: подписан локально `rcodesign`, поставлен `xtool install --usb`, запущен (pid 3628) |
| Что показал телефон | приложение из CI-артефакта, вкладки «Контейнеры», «Образы», «Тома», «Настройки» — маршрут `stead-map.route`: **26 шагов за 70,4 с, 0 провалов** |

Скриншоты и разбор маршрута: `docs/ci/device-containers.png`,
`docs/ci/device-tab-images.png`, `docs/ci/device-tab-settings.png`,
`docs/ci/route_index.md`.

## Прогоны: что падало и почему

Все прогоны — на push в `main`, ветка `CI`. Ни один провал не «зеленился»
скипами, удалением тестов или `continue-on-error`.

| # | Прогон | sha | Статус | Причина падения | Что сделано |
|---|---|---|---|---|---|
| 1 | 49047375906 | 9a7784e | fail | `cp: .../xcodegen/usr/local/bin/xcodegen: No such file` — раскладка архива XcodeGen другая | PATH на `xcodegen/bin` внутри дерева (рядом лежит `share/`) |
| 2 | 49047578064 | 416fe2a | fail | `no such module 'CZlib'` — xcodegen-проект не знал про modulemap | `SWIFT_INCLUDE_PATHS` на `App/Sources/CZlib` |
| 3 | 49048007604 | fe29528 | fail | type-check timeout: `Views.swift:159`, Xcode 16.4 | перешли на `macos-26` / Xcode 26.6 |
| 4 | 49048271548 | 43142e9 | fail | type-check timeout: `Views.swift:195` (`card: { cardView($0) }`) | `cardView` возвращает `ServiceCardView`, а не `some View` |
| 5 | 49048507249 | 3d58ad2 | fail | type-check timeout: `Views.swift:230` (баннер в `safeAreaInset`) | body разбит: `content` + `engineFailedBanner` |
| 6 | 49048782891 | fb5b242 | fail | type-check timeout: `Views.swift:390` (интерполяция с `RussianPlural`) | заголовки диалогов — вычисляемые свойства |
| 7 | 49049446777 | fe682a1 | fail | type-check timeout: `Views.swift:183` | `Binding(get:set:)` → `isPresent(...)`, панели — отдельные `@ToolbarContentBuilder`/`@ViewBuilder` |
| 8 | 49049857755 | 37e9de5 | fail | тулчейн swift.org 6.4.2 на macOS: `xcodebuild: Could not resolve package dependencies` (свой clang без Xcode-интеграции) | шаг убран |
| 9 | 49050089587 | de9b6ac | fail | тот же type-check timeout (batch-режим ни при чём) | цепочка презентаций вынесена в `presentations(_:)` |
| 10 | 49050403690 | e732f27 | fail | `QEMUShim.framework did not contain an Info.plist` | `GENERATE_INFOPLIST_FILE: YES`, `SKIP_INSTALL: YES` |
| 11 | **49050572024** | **ded65a3** | **success** | — | — |

Прогон 48866071845 (`aeb2e19`, 11.12) был зелёным, но собирал **только
симулятор** и ничего не публиковал: артефакта не было вовсе.

## Что теперь делает CI

- `core` — `swift test` в контейнере `swift:6.4.2` (версия закреплена образом),
  затем шаг-гейт: без строки `Executed N tests, with 0 failures` и без единого
  пройденного теста прогон падает. Негативный контроль: локально добавленный
  намеренно падающий тест даёт `swift test` код 1 (`Executed … with 1 failure`)
  — падение теста валит сборку, а не только пишется в лог.
- `app` — `macos-26`, Xcode 26.6 (выбирается явно), XcodeGen 2.44.1 с проверкой
  sha256, сборка под `generic/platform=iOS` без подписи, проверка бандла
  (arm64, bundle id, версия), упаковка `.ipa` (`zip -y`, симлинки), `swift test`
  на macOS, `actions/upload-artifact`.
- `permissions: contents: read`, `concurrency` с отменой устаревших прогонов,
  `timeout-minutes` 25/40, кэш SwiftPM по хешу `Package.swift`.

## Изменения вне workflow

Для зелёной сборки пришлось тронуть две вещи, обе — про сборку, не про
поведение приложения:

1. `project.yml` — путь к modulemap `CZlib`, `GENERATE_INFOPLIST_FILE` для
   `QEMUShim`, `SWIFT_ENABLE_BATCH_MODE: NO`. Сборка через `xtool`/SwiftPM эти
   настройки не использует.
2. `App/Sources/Stead/Views.swift` — экран «Контейнеры» был одним выражением на
   ~180 строк, компилятор Xcode упирался в лимит тайпчека. Разбито механически:
   `content` / `chrome` / `presentations(_:)`, `cardView` возвращает конкретный
   тип, заголовки с `RussianPlural` — вычисляемые свойства, `Binding(get:set:)`
   для шторок и диалогов — функция `isPresent(...)`. Локальная сборка после
   этого — 9,8–11 с, поведение экрана проверено маршрутом на устройстве.

## Чего в артефакте нет и почему это не регрессия

`App/Frameworks/` (dylib'и QEMU) и гостевые образы (`guest.img.zlib`,
`data.img.zlib`, ядро) в git не лежат — 122 МБ, они готовятся на машине
разработчика. Поэтому приложение из CI запускается и работает как интерфейс, но
среду поднять не может: на экране «Контейнеры» честный баннер
«Среда не запустилась: не удалось загрузить движок:
`libqemu-aarch64-softmmu.dylib` (no such file)». Ровно это видно на
`docs/ci/device-containers.png`. Полный бандл собирается локально:
`./scripts/prepare-guest.sh && ./scripts/fetch-engine.sh && ./scripts/ios.sh deploy`.

## Что нужно от человека

Для самого CI — ничего: секретов нет, артефакт собирается на чистом runner'е.

Для `release.yml` (ручной прогон, TestFlight) — шесть секретов, без них он
бесполезен (подробнее в `docs/CI.md`): `APPSTORE_API_KEY_ID`,
`APPSTORE_ISSUER_ID`, `APPSTORE_API_PRIVATE_KEY`, `SIGNING_CERT_P12`,
`SIGNING_CERT_PASSWORD`, `PROVISIONING_PROFILE`.

Известный долг, не трогал в этой карточке: в `release.yml` шаг сборки движка
(`scripts/fetch-frameworks.sh`) стоит с `continue-on-error: true` — на runner'е
он не пройдёт, а workflow не должен от этого краснеть. Это отдельная задача:
либо вендорить движок в артефакт, либо убрать шаг.
