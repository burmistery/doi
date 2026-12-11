# Tasks

## 1. Файлы и каталоги (`git mv`, до правки текстов)

- [ ] 1.1 Переименовать `Sources/SteadCore` → `Sources/SteadCore` через `git mv`; проверить, что именами сохранена история: `git status --porcelain | grep -c '^R'` больше нуля и `git log --follow --oneline -1 Sources/SteadCore/Docker/Client.swift` отдаёт коммиты.
- [ ] 1.2 Переименовать `App/Sources/SteadApp` → `App/Sources/SteadApp` и файл точки входа `SteadApp.swift` → `SteadApp.swift`; проверить, что в каталоге лежат те же пять Swift-файлов и `git status` показывает `R` (rename), а не пару удаление/добавление.
- [ ] 1.3 Переименовать `Tests/SteadCoreTests` → `Tests/SteadCoreTests`; проверить, что три тестовых файла на месте и git видит переименование.
- [ ] 1.4 Переименовать `App/xtool/SteadApp.app` → `App/xtool/Stead.app`; проверить, что `git ls-files App/xtool | grep -c 'Stead.app'` равно 6 и `du -sh App/xtool/Stead.app` осталось около 124 МБ. Каталог — отслеживаемый артефакт сборки xtool, его содержимое (бинарник, `vmlinuz`, `guest.img.zlib`) перезапишет первая же сборка, руками внутрь не лезем.

## 2. Манифесты сборки

- [ ] 2.1 Привести `project.yml` к Stead: `name: Stead`, `bundleIdPrefix: dev.stead`, пакет `SteadCore`, application-таргет `Stead`, `PRODUCT_BUNDLE_IDENTIFIER: dev.stead.app` и `dev.stead.qemushim`, `CFBundleDisplayName: Stead`, `entitlements.path: Support/Stead.entitlements`, схема `Stead`; проверить, что `grep -c 'Stead\|doi' project.yml` равно 0 и YAML разбирается (`python3 -c "import yaml;yaml.safe_load(open('project.yml'))"`).
- [ ] 2.2 Привести `Package.swift` к Stead: `name: "Stead"`, продукт и таргет `SteadCore`, тестовый таргет `SteadCoreTests`; проверить `swift package describe` печатает `Name: Stead` и `swift build` собирает `SteadCore` без ошибок (тулчейн: `export PATH="$HOME/.local/swift/usr/bin:$PATH"`).
- [ ] 2.3 Привести `App/Package.swift` к Stead: `name: "SteadApp"`, продукт `SteadApp`, путь таргета `Sources/SteadApp`, зависимость `.product(name: "SteadCore", package: "Stead")`, комментарий с `@main struct SteadApp: App`; проверить `swift package --package-path App describe` печатает `Name: SteadApp` и `grep -c 'Stead\|doi' App/Package.swift` равно 0.
- [ ] 2.4 Привести `App/xtool.yml` к Stead: `bundleID: dev.stead.app`; проверить `grep -c 'Stead\|doi' App/xtool.yml` равно 0 и `python3 -c "import yaml;yaml.safe_load(open('App/xtool.yml'))"` не падает.

## 3. Код приложения и C-шов

- [ ] 3.1 Заменить `import SteadCore` → `import SteadCore` в пяти файлах `App/Sources/SteadApp`; проверить, что `grep -rn "import Stead" App` пусто и модуль `SteadCore` виден из приложения (сборка приложения проверяется macOS-джобой в группе 7).
- [ ] 3.2 Переименовать точку входа `@main struct SteadApp: App` → `SteadApp` и метку очереди `dev.stead.engine` → `dev.stead.engine`; проверить, что `grep -rn "SteadApp\|dev\.doi" App` пусто.
- [ ] 3.3 Переименовать C-шов: тип `struct stead_qemu` → `stead_qemu`, все функции `stead_qemu_*` → `stead_qemu_*` в `App/Sources/QEMUShim/include/QEMUShim.h` и `App/Sources/QEMUShim/shim.c`, синхронно 13 вызовов в `App/Sources/SteadApp/QEMUEngineHost.swift`, путь QMP-сокета `/tmp/stead-qmp-%d.sock` → `/tmp/stead-qmp-%d.sock`; проверить, что `grep -rn "stead_qemu\|doi-qmp" App` пусто и `clang -fsyntax-only -I App/Sources/QEMUShim/include App/Sources/QEMUShim/shim.c` завершается с кодом 0.
- [ ] 3.4 Обновить копирайт-строки `Copyright (C) 2026 Stead contributors` → `Stead contributors` в исходниках обоих модулей и шва; проверить, что `git grep -nI 'Stead contributors' -- Sources App` пусто.

## 4. Тесты ядра

- [ ] 4.1 Заменить `@testable import SteadCore` → `SteadCore` в трёх файлах `Tests/SteadCoreTests`; проверить `grep -rn "Stead" Tests` пусто.
- [ ] 4.2 Прогнать `./scripts/test.sh` (на Fedora — `SWIFT_BIN=$HOME/.local/swift/usr/bin ./scripts/test.sh`) и убедиться, что все тесты `SteadCoreTests` проходят, а в выводе нет старого имени пакета.

## 5. Гостевой образ

- [ ] 5.1 В `guest/build.sh` переименовать три init-сервиса: `stead-agent` → `stead-agent`, `stead-data` → `stead-data`, `stead-lockdown` → `stead-lockdown` — файл в `/usr/local/bin`, `/etc/init.d/<name>`, `name=`, `command=`, `pidfile=/run/<name>.pid`, `rc-update add`, и зависимость `after docker stead-data stead-agent` внутри lockdown. В файле есть незакоммиченные правки другого автора: правку делать поверх, не откатывать `git checkout`. Проверить `bash -n guest/build.sh` и `grep -c 'doi' guest/build.sh` равно 0.
- [ ] 5.2 Пересобрать образ (`FORCE=1 CONTAINER_CLI=podman ./guest/build.sh`) и проверить по содержимому `dist/guest/rootfs.tar.zst`: `tar -tf dist/guest/rootfs.tar.zst | grep -c 'etc/init.d/stead-'` равно 3, `grep -c 'init.d/doi-'` равно 0. Сборка занимает минуты — это единственная проверка, что имена в образе, а не только в скрипте.

## 6. Документация и вспомогательные скрипты

- [ ] 6.1 `README.md`: заголовок `# Stead — контейнеры на iPhone`, ссылки на `github.com/burmistery/stead`, таблица модулей (`SteadCore`), `open Stead.xcodeproj`; проверить `git grep -nI -e Stead -e doi -- README.md` пусто.
- [ ] 6.2 `NOTICE`: имя продукта и `Copyright (C) 2026 Stead contributors`; проверить `git grep -nI -e Stead -e doi -- NOTICE` пусто.
- [ ] 6.3 `docs/architecture.md`, `docs/build.md`, `docs/qemu.md`: пути `Sources/SteadCore`, `App/Sources/SteadApp`, схема `Stead`, `Stead.xcodeproj`, `stead_qemu_savevm`, `stead_qemu_is_available`, init-скрипты `stead-data`/`stead-agent`/`stead-lockdown`; проверить `git grep -nI -e Stead -e doi -- docs` пусто и что упомянутые в документах пути существуют на диске.
- [ ] 6.4 `scripts/doctor.sh`: заголовок «Stead — проверка окружения» и `open Stead.xcodeproj`; проверить `bash -n scripts/doctor.sh` и `grep -c 'Stead' scripts/doctor.sh` равно 0.

## 7. CI

- [ ] 7.1 `.github/workflows/ci.yml`: сборка приложения по `-project Stead.xcodeproj -scheme Stead`; проверить `python3 -c "import yaml;yaml.safe_load(open('.github/workflows/ci.yml'))"` и `grep -c 'Stead' .github/workflows/ci.yml` равно 0.
- [ ] 7.2 `.github/workflows/release.yml`: схема `Stead`, `-archivePath build/Stead.xcarchive`, артефакт `Stead-ipa`, `build/ipa/Stead.ipa`; проверить ту же YAML-проверку и отсутствие `Stead`.
- [ ] 7.3 Отправить ветку и дождаться зелёного прогона: Linux-джоба `swift test --parallel` и macOS-джоба, которая генерирует проект XcodeGen и собирает приложение по схеме `Stead`; приложить ссылку на прогон. Без зелёной macOS-джобы переименование не считается рабочим: приложение на Linux не собирается.

## 8. Интеграционная проверка

- [ ] 8.1 `git grep -nI -e 'Stead' -e 'doi' -- . ':!openspec'` не даёт ни одного совпадения, и `git status` не показывает неожиданных файлов вне перечисленных в группах 1–7.
- [ ] 8.2 Одновременно выполнены три условия: `./scripts/test.sh` зелёный, macOS-джоба зелёная, образ пересобран с новыми именами (5.2) — то есть переименование сошлось в источнике, в тестах и в госте, а не только в исходниках.
- [ ] 8.3 После `xcodegen generate` (macOS или CI) каталог `Support/` содержит `Stead.entitlements` и `Info.plist` с `CFBundleDisplayName = Stead`, файлов `Stead.entitlements`/`Info.plist` со старым именем нет; проверить в артефакте macOS-джобы или локально на Mac.

## Workflow follow-up

- Переименовать репозиторий на GitHub `burmistery/doi` → `burmistery/stead` руками и обновить публичные ссылки — после зелёного CI, а не до: значок в README отвечает только после переименования.
- Обновить тексты `openspec/changes/add-ios-container-runtime/` (proposal, design, spec) на имя Stead сразу после применения этого change — иначе архив зафиксирует `Stead`.
- Проверить товарный знак `Stead` (Роспатент, USPTO, EUIPO; классы 9 и 42) до подачи в App Store.
- Заархивировать change после ревью и убедиться, что в архиве нет старого имени.
