# Задачи: переименование DoI → Stead

Переименование выполнено и проверено. Старые формулировки были вырождены
(«переименовать `X` → `X`»); здесь — реальные пары «было → стало» и команда
проверки для каждой.

## 1. Каталоги и артефакты

- [x] 1.1 Каталог проекта `~/Projects/DoI` → `~/Projects/Stead`. Проверить: `ls ~/Projects` содержит `Stead`.
- [x] 1.2 Артефакт сборки `DoI.app` → `Stead.app`, IPA `dist/DoI.ipa` → `dist/Stead.ipa`. Проверить: `scripts/ios.sh build` печатает путь `.../Stead.app`.
- [x] 1.3 Гостевые init-сервисы `doi-agent`/`doi-data`/`doi-lockdown` → `stead-agent`/`stead-data`/`stead-lockdown`. Проверить: `debugfs` по `guest.img` показывает симлинки `stead-*` в runlevel `default` и ни одного `doi-*`.

## 2. Манифесты и идентификаторы

- [x] 2.1 `Package.swift`: пакет и продукт `DoI` → `Stead`, модуль `SteadCore`. Проверить: `swift package describe` печатает `Name: Stead`.
- [x] 2.2 `project.yml`: `bundleIdPrefix: dev.stead`, идентификаторы `dev.stead.app` и `dev.stead.qemushim`. Проверить: сборка и подпись проходят, bundle на телефоне — `XTL-GNWR3RGYB2.dev.stead.app`.
- [x] 2.3 `App/xtool.yml`: `bundleID: dev.stead.app`. Проверить: деплой `Successfully installed!`.

## 3. Код и скрипты

- [x] 3.1 C-шов QEMU: `doi_qemu_*` → `stead_qemu_*`, тип `struct doi_qemu` → `stead_qemu`. Проверить: QEMU поднимается на устройстве.
- [x] 3.2 Скрипты деплоя: `/tmp/doi-pkg` → `/tmp/stead-pkg`, переменные `DOI_*` → `STEAD_*`. Проверить: `bash -n scripts/deploy-signed.sh` без ошибок.
- [x] 3.3 Копирайты и заголовки: `Stead contributors`. Проверить: `git grep -nI 'DoI contributors' -- Sources App` пусто.

## 4. Тесты и документация

- [x] 4.1 `./scripts/test.sh` на новом имени пакета. Проверить: 48 тестов, 0 падений.
- [x] 4.2 Документация ссылается на `Projects/Stead` и `dev.stead.app`. Проверить: `git grep -nI 'Projects/DoI' -- docs README.md` пусто.

## 5. Интегральная проверка

- [x] 5.1 `git grep -nI -i '\bdoi\b' -- . ':!openspec'` не даёт совпадений (кроме истории в `openspec/changes/rename-to-stead`, где старое имя нужно как доказательство).
- [x] 5.2 Сборка, тесты и установка на iPhone сходятся: `Build complete!`, 48/48, `Successfully installed!` и живой pid.

## 6. Осталось вне этого изменения

- [x] 6.1 Репозиторий на GitHub по-прежнему `burmistery/doi`: переименование делается руками в веб-интерфейсе и на сборку не влияет. Push идёт по HTTPS с `gh auth git-credential`.
