# Tasks

## 1. Файлы и каталоги (`git mv`, до правки текстов)

- [ ] 1.1 Переименовать `Sources/DoICore` → `Sources/WharfCore` через `git mv`; проверить, что именами сохранена история: `git status --porcelain | grep -c '^R'` больше нуля и `git log --follow --oneline -1 Sources/WharfCore/Docker/Client.swift` отдаёт коммиты.
- [ ] 1.2 Переименовать `App/Sources/DoIApp` → `App/Sources/WharfApp` и файл точки входа `DoIApp.swift` → `WharfApp.swift`; проверить, что в каталоге лежат те же пять Swift-файлов и `git status` показывает `R` (rename), а не пару удаление/добавление.
- [ ] 1.3 Переименовать `Tests/DoICoreTests` → `Tests/WharfCoreTests`; проверить, что три тестовых файла на месте и git видит переименование.
- [ ] 1.4 Переименовать `App/xtool/DoIApp.app` → `App/xtool/Wharf.app`; проверить, что `git ls-files App/xtool | grep -c 'Wharf.app'` равно 6 и `du -sh App/xtool/Wharf.app` осталось около 124 МБ. Каталог — отслеживаемый артефакт сборки xtool, его содержимое (бинарник, `vmlinuz`, `guest.img.zlib`) перезапишет первая же сборка, руками внутрь не лезем.

## 2. Манифесты сборки

- [ ] 2.1 Привести `project.yml` к Wharf: `name: Wharf`, `bundleIdPrefix: dev.wharf`, пакет `WharfCore`, application-таргет `Wharf`, `PRODUCT_BUNDLE_IDENTIFIER: dev.wharf.app` и `dev.wharf.qemushim`, `CFBundleDisplayName: Wharf`, `entitlements.path: Support/Wharf.entitlements`, схема `Wharf`; проверить, что `grep -c 'DoI\|doi' project.yml` равно 0 и YAML разбирается (`python3 -c "import yaml;yaml.safe_load(open('project.yml'))"`).
- [ ] 2.2 Привести `Package.swift` к Wharf: `name: "Wharf"`, продукт и таргет `WharfCore`, тестовый таргет `WharfCoreTests`; проверить `swift package describe` печатает `Name: Wharf` и `swift build` собирает `WharfCore` без ошибок (тулчейн: `export PATH="$HOME/.local/swift/usr/bin:$PATH"`).
- [ ] 2.3 Привести `App/Package.swift` к Wharf: `name: "WharfApp"`, продукт `WharfApp`, путь таргета `Sources/WharfApp`, зависимость `.product(name: "WharfCore", package: "Wharf")`, комментарий с `@main struct WharfApp: App`; проверить `swift package --package-path App describe` печатает `Name: WharfApp` и `grep -c 'DoI\|doi' App/Package.swift` равно 0.
- [ ] 2.4 Привести `App/xtool.yml` к Wharf: `bundleID: dev.wharf.app`; проверить `grep -c 'DoI\|doi' App/xtool.yml` равно 0 и `python3 -c "import yaml;yaml.safe_load(open('App/xtool.yml'))"` не падает.

## 3. Код приложения и C-шов

- [ ] 3.1 Заменить `import DoICore` → `import WharfCore` в пяти файлах `App/Sources/WharfApp`; проверить, что `grep -rn "import DoI" App` пусто и модуль `WharfCore` виден из приложения (сборка приложения проверяется macOS-джобой в группе 7).
- [ ] 3.2 Переименовать точку входа `@main struct DoIApp: App` → `WharfApp` и метку очереди `dev.doi.engine` → `dev.wharf.engine`; проверить, что `grep -rn "DoIApp\|dev\.doi" App` пусто.
- [ ] 3.3 Переименовать C-шов: тип `struct doi_qemu` → `wharf_qemu`, все функции `doi_qemu_*` → `wharf_qemu_*` в `App/Sources/QEMUShim/include/QEMUShim.h` и `App/Sources/QEMUShim/shim.c`, синхронно 13 вызовов в `App/Sources/WharfApp/QEMUEngineHost.swift`, путь QMP-сокета `/tmp/doi-qmp-%d.sock` → `/tmp/wharf-qmp-%d.sock`; проверить, что `grep -rn "doi_qemu\|doi-qmp" App` пусто и `clang -fsyntax-only -I App/Sources/QEMUShim/include App/Sources/QEMUShim/shim.c` завершается с кодом 0.
- [ ] 3.4 Обновить копирайт-строки `Copyright (C) 2026 DoI contributors` → `Wharf contributors` в исходниках обоих модулей и шва; проверить, что `git grep -nI 'DoI contributors' -- Sources App` пусто.

## 4. Тесты ядра

- [ ] 4.1 Заменить `@testable import DoICore` → `WharfCore` в трёх файлах `Tests/WharfCoreTests`; проверить `grep -rn "DoI" Tests` пусто.
- [ ] 4.2 Прогнать `./scripts/test.sh` (на Fedora — `SWIFT_BIN=$HOME/.local/swift/usr/bin ./scripts/test.sh`) и убедиться, что все тесты `WharfCoreTests` проходят, а в выводе нет старого имени пакета.

## 5. Гостевой образ

- [ ] 5.1 В `guest/build.sh` переименовать три init-сервиса: `doi-agent` → `wharf-agent`, `doi-data` → `wharf-data`, `doi-lockdown` → `wharf-lockdown` — файл в `/usr/local/bin`, `/etc/init.d/<name>`, `name=`, `command=`, `pidfile=/run/<name>.pid`, `rc-update add`, и зависимость `after docker doi-data doi-agent` внутри lockdown. В файле есть незакоммиченные правки другого автора: правку делать поверх, не откатывать `git checkout`. Проверить `bash -n guest/build.sh` и `grep -c 'doi' guest/build.sh` равно 0.
- [ ] 5.2 Пересобрать образ (`FORCE=1 CONTAINER_CLI=podman ./guest/build.sh`) и проверить по содержимому `dist/guest/rootfs.tar.zst`: `tar -tf dist/guest/rootfs.tar.zst | grep -c 'etc/init.d/wharf-'` равно 3, `grep -c 'init.d/doi-'` равно 0. Сборка занимает минуты — это единственная проверка, что имена в образе, а не только в скрипте.

## 6. Документация и вспомогательные скрипты

- [ ] 6.1 `README.md`: заголовок `# Wharf — контейнеры на iPhone`, ссылки на `github.com/burmistery/wharf`, таблица модулей (`WharfCore`), `open Wharf.xcodeproj`; проверить `git grep -nI -e DoI -e doi -- README.md` пусто.
- [ ] 6.2 `NOTICE`: имя продукта и `Copyright (C) 2026 Wharf contributors`; проверить `git grep -nI -e DoI -e doi -- NOTICE` пусто.
- [ ] 6.3 `docs/architecture.md`, `docs/build.md`, `docs/qemu.md`: пути `Sources/WharfCore`, `App/Sources/WharfApp`, схема `Wharf`, `Wharf.xcodeproj`, `wharf_qemu_savevm`, `wharf_qemu_is_available`, init-скрипты `wharf-data`/`wharf-agent`/`wharf-lockdown`; проверить `git grep -nI -e DoI -e doi -- docs` пусто и что упомянутые в документах пути существуют на диске.
- [ ] 6.4 `scripts/doctor.sh`: заголовок «Wharf — проверка окружения» и `open Wharf.xcodeproj`; проверить `bash -n scripts/doctor.sh` и `grep -c 'DoI' scripts/doctor.sh` равно 0.

## 7. CI

- [ ] 7.1 `.github/workflows/ci.yml`: сборка приложения по `-project Wharf.xcodeproj -scheme Wharf`; проверить `python3 -c "import yaml;yaml.safe_load(open('.github/workflows/ci.yml'))"` и `grep -c 'DoI' .github/workflows/ci.yml` равно 0.
- [ ] 7.2 `.github/workflows/release.yml`: схема `Wharf`, `-archivePath build/Wharf.xcarchive`, артефакт `Wharf-ipa`, `build/ipa/Wharf.ipa`; проверить ту же YAML-проверку и отсутствие `DoI`.
- [ ] 7.3 Отправить ветку и дождаться зелёного прогона: Linux-джоба `swift test --parallel` и macOS-джоба, которая генерирует проект XcodeGen и собирает приложение по схеме `Wharf`; приложить ссылку на прогон. Без зелёной macOS-джобы переименование не считается рабочим: приложение на Linux не собирается.

## 8. Интеграционная проверка

- [ ] 8.1 `git grep -nI -e 'DoI' -e 'doi' -- . ':!openspec'` не даёт ни одного совпадения, и `git status` не показывает неожиданных файлов вне перечисленных в группах 1–7.
- [ ] 8.2 Одновременно выполнены три условия: `./scripts/test.sh` зелёный, macOS-джоба зелёная, образ пересобран с новыми именами (5.2) — то есть переименование сошлось в источнике, в тестах и в госте, а не только в исходниках.
- [ ] 8.3 После `xcodegen generate` (macOS или CI) каталог `Support/` содержит `Wharf.entitlements` и `Info.plist` с `CFBundleDisplayName = Wharf`, файлов `DoI.entitlements`/`Info.plist` со старым именем нет; проверить в артефакте macOS-джобы или локально на Mac.

## Workflow follow-up

- Переименовать репозиторий на GitHub `burmistery/doi` → `burmistery/wharf` руками и обновить публичные ссылки — после зелёного CI, а не до: значок в README отвечает только после переименования.
- Обновить тексты `openspec/changes/add-ios-container-runtime/` (proposal, design, spec) на имя Wharf сразу после применения этого change — иначе архив зафиксирует `DoI`.
- Проверить товарный знак `Wharf` (Роспатент, USPTO, EUIPO; классы 9 и 42) до подачи в App Store.
- Заархивировать change после ревью и убедиться, что в архиве нет старого имени.
