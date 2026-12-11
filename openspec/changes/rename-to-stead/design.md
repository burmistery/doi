# Design

## Context

См. `proposal.md` — Why. Состояние на момент планирования:

- `Stead`/`doi` встречается в 35 отслеживаемых файлах (`git grep -lI -e Stead -e doi -- . ':!openspec'`), но источников правды всего пять: `project.yml` (XcodeGen: имя проекта, `bundleIdPrefix`, `CFBundleDisplayName`, идентификаторы таргетов, схема), `Package.swift` и `App/Package.swift` (SwiftPM: имя пакета, модуль, тестовый таргет), `App/xtool.yml` (`bundleID` для сборки на Linux) и `guest/build.sh` (имя гостевого агента).
- `Support/` на диске пуст: `Support/Info.plist` и `Support/Stead.entitlements` генерирует XcodeGen из `project.yml`, руками их править нельзя.
- `App/xtool/SteadApp.app/Info.plist` — закоммиченный артефакт сборки xtool, не генерируется на лету.
- Имя репозитория `burmistery/doi` зашито в значок CI в `README.md`, в `NOTICE` и в двух workflow через имя проекта.
- Имена docker-сущностей внутри гостя (`/var/run/docker.sock`, `/var/lib/docker`) к продукту отношения не имеют и в переименование не входят.
- `openspec/changes/add-ios-container-runtime/` в работе и описывает Stead; его тексты обновляются отдельно, чтобы не смешивать переименование с изменением плана движка.

## Goals / Non-Goals

**Goals:**

- Ноль вхождений `Stead`/`doi` в отслеживаемых файлах вне `openspec/`.
- Идентификаторы приложения: `dev.stead.app`, `dev.stead.qemushim`; отображаемое имя — `Stead`.
- Сборка и тесты зелёные после переименования: `./scripts/test.sh` на Linux, macOS-джоба CI.

**Non-Goals:**

- Не меняем поведение: движок, сеть, compose, каталог сервисов.
- Не трогаем имена docker-сущностей в гостевой среде.
- Не переименовываем репозиторий на GitHub, не заводим домен, не подаём приложение в App Store.
- Не переписываем тексты `add-ios-container-runtime` в рамках этого change.

## Decisions

### D1. Имя Stead

`Stead` — самостоятельное ядро слова *roadstead*: рейд, место, где суда стоят на якоре вне гавани. Это буквально продуктовая ситуация: контейнеры работают вне гавани App Store, на телефоне, без хоста. Второй смысл работает на маркетинг — *in stead of a server*.

Пять букв, один слог, произносится по-русски без запинки («Стед»), даёт естественные формы: репозиторий `stead`, `dev.stead.app`, `stead-agent` в гостевом образе.

Проверено 11 декабря 2026, не «на слух»:

- GitHub: единственный репозиторий с именем `stead` — `jronallo/stead` (11★, Ruby, Spreadsheets To Encoded Archival Description), другой смысл; по запросу `stead docker OR container` совпадений нет, только `steady`/`Steadfast` из чужих областей.
- App Store (iTunes Search API, регион RU): точного `Stead` нет.
- npm: имя свободно (404). Docker Hub: official-образа нет.
- PyPI: занято пакетом `stead` 0.6.6 («local-first context system») — не наш стек; важно только для Python-пакета, которого в продукте не будет.

Осознанные минусы: слово редкое, часть людей прочтёт его как `steady` или кусок `instead`; это сдержанное имя, а не звонкое. Товарный знак по реестрам (Роспатент, USPTO, EUIPO; классы 9 и 42) бесплатным поиском не проверяется — проверить до подачи в App Store.

Отброшенные варианты и причины:

- `Wharf` — было принято первым заходом и отменено: имя занято в Docker-экосистеме несколько раз, что и обнаружил владелец. `harrisonwang/wharf` (368★, прокси к Docker Hub), `fordevio/wharf` («организует docker-компоненты»), `idesyatov/wharf` (TUI для Docker Compose), `j-bennet/wharfee` (656★, CLI для Docker), `denzp/cargo-wharf` (239★). App Store тут ни при чём — имя убито в своей же нише.
- `Berth` — не только `Berth: GPS & Route Planner` в магазине, но и `T-Crypt/berth` (311★, менеджер GPU-ресурсов) и `arfct/berth` (68★, «a dead simple PaaS for macOS»): та же ниша.
- `Keel` — `keel-hq/keel` (2751★, деплой в Kubernetes).
- `Gantry` — `getgantry/gantry` (94★, монитор Docker для macOS) и `DevTable/gantryd` (264★).
- `Drydock` — `CodesWhat/drydock` (290★, мониторинг обновлений контейнеров).
- `Dray` — `CenturyLinkLabs/dray` (385★, «an engine for managing the execution of container-based workloads»).
- `Stevedore` — четыре docker-проекта, включая дистрибутив Windows-контейнеров `slonopotamus/stevedore` (386★).
- `Barge` — ОС для контейнеров `bargees/barge-os` (163★) и compose-стек (101★); `Capstan` — `cloudius-systems/capstan` (378★, запуск приложений в VM).
- `Hawser` — `Finsys/hawser` (728★, агент для Docker-менеджера Dockhand).
- `Perch` — `ashmckenzie/percheron` (155★, «Organise your Docker containers»).
- `Pontoon` — выдача целиком про блэкджек (британский вариант очка), находимость убита.
- `Plover`, `Freight`, `Gangway`, `Skiff`, `Stow`, `Tally` — заняты другими смыслами на тысячах звёзд.
- `Harbor`, `Quay`, `Jetty` — CNCF Harbor, Project Quay, Java Jetty: чужие бренды.
- Любое имя с `Dock`/`Docker` — см. D2.

Вывод для будущих переименований: эта аудитория называет инструменты портовой лексикой, поэтому свободного односложного портового слова не осталось. Остаётся редкое слово того же словаря (`roadstead` → `stead`) или придуманное.

### D2. `Docker` — описание, не имя

Товарные знаки Docker Inc. в имя продукта, bundle id и домен не попадают. В подзаголовке App Store, README и `NOTICE` слово остаётся как номинативное описание совместимости: «Docker containers on iPhone». Это же правило распространяется на иконку: без кита и логотипов Docker.

### D3. Схема идентификаторов `dev.stead.*`

Сохраняется прежняя конвенция `dev.<продукт>`: `dev.stead.app` для приложения, `dev.stead.qemushim` для C-шва. Домен под префиксом не требуется и не покупается — как и раньше с `dev.doi`. Менять префикс можно только до первой загрузки в App Store, поэтому решение фиксируется сейчас. Альтернатива — `dev.burmistery.stead` (префикс от реально контролируемого имени автора); отвергнута как более длинная и не отражающая продукт.

### D4. Порядок исполнения: `git mv` → механика → сборка

1. Сначала `git mv` файлов и каталогов (`Sources/SteadCore` → `Sources/SteadCore`, `App/Sources/SteadApp` → `App/Sources/SteadApp`, `Tests/SteadCoreTests` → `Tests/SteadCoreTests`, `App/xtool/SteadApp.app` → `App/xtool/Stead.app`), чтобы git сохранил историю файлов.
2. Затем механическая замена в текстах, от длинных подстрок к коротким: `SteadCoreTests`→`SteadCoreTests`, `SteadCore`→`SteadCore`, `SteadApp`→`SteadApp`, `dev.doi`→`dev.stead`, `burmistery/doi`→`burmistery/stead`, `stead_qemu`→`stead_qemu`, `doi-qmp`→`stead-qmp`, `stead-agent`→`stead-agent`, `stead-data`→`stead-data`, `stead-lockdown`→`stead-lockdown`, оставшиеся `Stead`→`Stead`.
3. Три вещи, которые не ловятся грубой заменой `Stead`→`Stead`: C-префикс шва в нижнем регистре (`struct stead_qemu`, все `stead_qemu_*` в заголовке, `shim.c` и 13 вызовов в `QEMUEngineHost.swift`), имена трёх init-скриптов гостя (`stead-agent`, `stead-data`, `stead-lockdown`) и путь QMP-сокета `/tmp/stead-qmp-<pid>.sock`. Они перечислены отдельными правилами выше именно поэтому.
4. Проверка: `grep -rn "Stead\|doi"` должен давать пусто вне `openspec/`; `./scripts/test.sh` на Linux; macOS-джоба CI собирает приложение по переименованной схеме.

### D5. Гость: три init-скрипта переименовываются вместе с образом

В образе живут три сервиса с префиксом продукта: `stead-agent` (socat к `/var/run/docker.sock`), `stead-data` (монтирование диска данных в `/var/lib/docker`), `stead-lockdown` (сетевые ограничения). Все три переименовываются: имя файла в `/usr/local/bin` (у агента), `/etc/init.d/<name>`, `name=`, `pidfile=/run/<name>.pid`, `rc-update add`, зависимость `after docker stead-data stead-agent` в lockdown.

Сокет остаётся `/var/run/docker.sock`, порт 2375 — приложение знает их по конфигурации, и это docker-сущности, а не имена продукта. Меняются только имена, видимые в логах гостя и в `openrc`; они должны совпадать с продуктом, иначе переименование в документации расходится с образом.

### D6. C-шов: `stead_qemu_*` → `stead_qemu_*`

Все символы шва названы `stead_qemu_*` (и тип `struct stead_qemu`), включая путь QMP-сокета `/tmp/stead-qmp-<pid>.sock`. Это ABI, но внешних потребителей у него нет: заголовок и единственный вызывающий (`QEMUEngineHost.swift`) собираются в одном бандле, сторонних сборок не существует. Оставить префикс `doi_` — значит навсегда закрепить старое имя в самом заметном месте C-кода и не выполнить цель «ноль вхождений». Переименование дешевле сейчас, чем после публикации шапки.

## Risks / Trade-offs

- Товарный знак `Stead` не проверен по реестрам (Роспатент/USPTO/EUIPO) → проверить до подачи в App Store; переименование до релиза остаётся дешёвым, после — нет.
- bundle id неизменяем после первой загрузки → все идентификаторы фиксируются этим change до релиза, а не после.
- Механическая замена может зацепить неожиданные места → ревью диффа целиком и проверка `grep` до коммита; `Stead` в верхнем регистре в коде встречается только как имя продукта.
- Переименование репозитория ломает внешние ссылки → GitHub отдаёт редирект со старого имени; дополнительно обновляются badge, README, NOTICE.
- Пока `add-ios-container-runtime` не заархивирован, в проекте живут оба имени → тексты того change обновляются сразу после применения этого, иначе архив зафиксирует старое имя.

## Migration Plan

1. Один PR в ветку `main`: `git mv`, замены, `grep`-проверка, `./scripts/test.sh`.
2. CI: Linux-джоба (ядро и тесты) и macOS-джоба (XcodeGen + сборка приложения).
3. Владелец переименовывает репозиторий на GitHub и обновляет ссылки; badge перестаёт отвечать только до переименования.
4. Откат: `git revert` коммита переименования. Данных и внешних потребителей нет, миграция не нужна.

## Open Questions

- Нужен ли домен под лендинг (`stead.*`) — на код и сборку не влияет, решается перед публикацией.
- Переименовывать репозиторий сразу или после зелёного CI — влияет только на порядок внешних шагов.
