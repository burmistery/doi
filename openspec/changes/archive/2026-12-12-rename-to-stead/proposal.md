# Proposal

## Why

Имя `Stead` не работает как имя продукта: по-английски оно читается как вопрос («Do I?»), в поиске и цитировании занято цифровыми идентификаторами объектов (`doi:10.…`), а как имя пакета и домена давно разобрано. По-русски «ДоИ» спотыкается на произношении.

Момент выбран сейчас, потому что переименование ещё бесплатно: приложение ни разу не загружалось в App Store, bundle id и запись продукта не созданы, а после первой загрузки идентификатор приложения изменить нельзя никогда.

Первым кандидатом был `Wharf`, и он отпал по проверке владельца: имя занято в самой Docker-экосистеме (`harrisonwang/wharf` — прокси к Docker Hub, `fordevio/wharf`, `idesyatov/wharf` — TUI для Compose, плюс `wharfee` и `cargo-wharf`). Взято `Stead` — ядро слова *roadstead*, рейд: место, где суда стоят на якоре вне гавани. Продукт делает ровно это — контейнеры живут вне гавани App Store, на телефоне, и работают вместо сервера (*in stead of a server*). Проверка занятости — в `design.md`, D1.

## What Changes

- Продукт, приложение и репозиторий получают имя **Stead**; `Stead` исчезает из кода, конфигурации сборки, документации и идентификаторов.
- Сборка: `name: Stead` → `Stead` в `project.yml` и `Package.swift`, `bundleIdPrefix: dev.doi` → `dev.stead`, `bundleID: dev.stead.app` → `dev.stead.app` в `App/xtool.yml`; проект XcodeGen и схема становятся `Stead.xcodeproj` и `-scheme Stead`, вызовы в CI обновляются.
- Идентификаторы приложения: `dev.stead.app` → `dev.stead.app`, `dev.doi.qemushim` → `dev.stead.qemushim`, `CFBundleDisplayName: Stead` → `Stead`.
- Модули Swift: `SteadCore` → `SteadCore`, `SteadApp` → `SteadApp`, `SteadCoreTests` → `SteadCoreTests`; каталоги `Sources/SteadCore`, `App/Sources/SteadApp`, `Tests/SteadCoreTests` переименовываются вместе с импортами.
- Три гостевых init-сервиса: `stead-agent` → `stead-agent`, `stead-data` → `stead-data`, `stead-lockdown` → `stead-lockdown` (имя файла, `/etc/init.d`, `pidfile`, `rc-update`, зависимости); путь к сокету не меняется — он остаётся `/var/run/docker.sock`, потому что это docker-сущность, а не имя продукта.
- Репозиторий: `github.com/burmistery/doi` → `github.com/burmistery/stead`; значок CI, ссылки в README и `NOTICE` обновляются.
- Логотип и подзаголовок: «In stead of a server» / «Docker-контейнеры на iPhone». Слово `Docker` в имени продукта, bundle id и домене не используется — только как описание совместимости.
- C-шов к QEMU: символы `stead_qemu_*` и тип `struct stead_qemu` → `stead_qemu_*` / `struct stead_qemu`, путь QMP-сокета `/tmp/stead-qmp-<pid>.sock` → `/tmp/stead-qmp-<pid>.sock` (решение и причина — `design.md`, D6).
- **BREAKING**: да для внешних ссылок на прежние идентификаторы, но пользователей у них нет — продукт не опубликован, миграция не нужна.

## Capabilities

### New Capabilities

Нет.

### Modified Capabilities

Нет.

Причина: переименование не меняет наблюдаемого поведения системы — ни движка, ни сети, ни compose, ни каталога. Меняются строковые идентификаторы в конфигурации сборки и имена модулей. Поэтому change объявляет `skip_specs: true` в `.openspec.yaml`; придумывать требование под валидацию здесь было бы натяжкой.

## Impact

- 35 отслеживаемых файлов: `Package.swift`, `project.yml`, `App/Package.swift`, `App/xtool.yml`, пять файлов `SteadApp`, двенадцать файлов `SteadCore`, три теста, `QEMUShim` (C-шов и заголовок), `guest/build.sh`, три документа, два workflow, `README`, `NOTICE`, `scripts/doctor.sh`, а также закоммиченный `App/xtool/SteadApp.app/Info.plist` (каталог целиком отслеживается и весит 124 МБ).
- `Support/Info.plist` и `Support/Stead.entitlements` генерируются XcodeGen из `project.yml` — переименование задаётся в одном месте, руками файлы не правятся.
- Необратимо после релиза: bundle id приложения в App Store не меняется; всё остальное обратимо.
- Внешние действия, которые агент не выполняет сам: переименование репозитория на GitHub и обновление публичных ссылок на него.
