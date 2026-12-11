# Proposal

## Why

Имя `DoI` не работает как имя продукта: по-английски оно читается как вопрос («Do I?»), в поиске и цитировании занято цифровыми идентификаторами объектов (`doi:10.…`), а как имя пакета и домена давно разобрано. По-русски «ДоИ» спотыкается на произношении.

Момент выбран сейчас, потому что переименование ещё бесплатно: приложение ни разу не загружалось в App Store, bundle id и запись продукта не созданы, а после первой загрузки идентификатор приложения изменить нельзя никогда.

## What Changes

- Продукт, приложение и репозиторий получают имя **Wharf**; `DoI` исчезает из кода, конфигурации сборки, документации и идентификаторов.
- Сборка: `name: DoI` → `Wharf` в `project.yml` и `Package.swift`, `bundleIdPrefix: dev.doi` → `dev.wharf`, `bundleID: dev.doi.app` → `dev.wharf.app` в `App/xtool.yml`; проект XcodeGen и схема становятся `Wharf.xcodeproj` и `-scheme Wharf`, вызовы в CI обновляются.
- Идентификаторы приложения: `dev.doi.app` → `dev.wharf.app`, `dev.doi.qemushim` → `dev.wharf.qemushim`, `CFBundleDisplayName: DoI` → `Wharf`.
- Модули Swift: `DoICore` → `WharfCore`, `DoIApp` → `WharfApp`, `DoICoreTests` → `WharfCoreTests`; каталоги `Sources/DoICore`, `App/Sources/DoIApp`, `Tests/DoICoreTests` переименовываются вместе с импортами.
- Гостевой агент и его init-скрипт: `doi-agent` → `wharf-agent` (имя файла, `/etc/init.d`, путь к сокету не меняется — он остаётся `/var/run/docker.sock`).
- Репозиторий: `github.com/burmistery/doi` → `github.com/burmistery/wharf`; значок CI, ссылки в README и `NOTICE` обновляются.
- Логотип и подзаголовок опираются на метафору причала: «Where containers berth» / «Docker-контейнеры на iPhone». Слово `Docker` в имени продукта, bundle id и домене не используется — только как описание совместимости.
- **BREAKING**: да для внешних ссылок на прежние идентификаторы, но пользователей у них нет — продукт не опубликован, миграция не нужна.

## Capabilities

### New Capabilities

Нет.

### Modified Capabilities

Нет.

Причина: переименование не меняет наблюдаемого поведения системы — ни движка, ни сети, ни compose, ни каталога. Меняются строковые идентификаторы в конфигурации сборки и имена модулей. Поэтому change объявляет `skip_specs: true` в `.openspec.yaml`; придумывать требование под валидацию здесь было бы натяжкой.

## Impact

- Около 36 отслеживаемых файлов: `Package.swift`, `project.yml`, `App/Package.swift`, `App/xtool.yml`, пять файлов `DoIApp`, двенадцать файлов `DoICore`, три теста, `QEMUShim` (C-шов и заголовок), `guest/build.sh`, три документа, два workflow, `README`, `NOTICE`, `scripts/doctor.sh`, а также закоммиченный `App/xtool/DoIApp.app/Info.plist`.
- `Support/Info.plist` и `Support/DoI.entitlements` генерируются XcodeGen из `project.yml` — переименование задаётся в одном месте, руками файлы не правятся.
- Необратимо после релиза: bundle id приложения в App Store не меняется; всё остальное обратимо.
- Внешние действия, которые агент не выполняет сам: переименование репозитория на GitHub и обновление публичных ссылок на него.
