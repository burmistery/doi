## REMOVED Requirements

### Requirement: Сборка приложения через Xcode
**Reason**: сборка идёт через xtool на Linux, а не через xcodebuild.
**Migration**: использовать `./scripts/ios.sh build` и `./scripts/ios.sh ipa`.

## ADDED Requirements

### Requirement: Сборка приложения через xtool

Приложение SHALL собираться на Linux через xtool одной командой
`./scripts/ios.sh build` (debug `.app` в `App/xtool/`) или
`./scripts/ios.sh ipa` (подписанный `.ipa` в `dist/`).

Скрипт сборки MUST сам готовить ресурсы (гостевой образ, движок, сведения о
сборке) и проверять движок до упаковки.

#### Scenario: Сборка .app
- **WHEN** запускается `./scripts/ios.sh build`
- **THEN** в `App/xtool/` появляется debug `.app` с ресурсами гостя и движком

#### Scenario: Подписанный .ipa
- **WHEN** запускается `./scripts/ios.sh ipa`
- **THEN** в `dist/` появляется подписанный `.ipa`

## MODIFIED Requirements

### Requirement: Установка на iPhone по USB или Wi‑Fi

Скрипт `./scripts/install.sh` SHALL собирать `.ipa` из текущего дерева и
устанавливать его на подключённый iPhone по USB или по Wi‑Fi, выбирая
транспорт автоматически.

#### Scenario: Устройство по USB
- **WHEN** телефон подключён кабелем и доверен компьютеру
- **THEN** скрипт устанавливает приложение и сообщает баннер сборки

#### Scenario: Устройство по Wi‑Fi
- **WHEN** телефон доступен в сети и виден инструментам установки
- **THEN** скрипт устанавливает приложение без кабеля

#### Scenario: Телефон не найден
- **WHEN** телефон не виден ни по USB, ни по Wi‑Fi
- **THEN** скрипт завершается с ошибкой и путём к собранному `.ipa`

### Requirement: Проверяемые тесты ядра

Чистая Swift-логика (журнал, выбор пути запуска, имена файлов снапшота) SHALL
покрываться тестами, запускаемыми одной командой без устройства.

#### Scenario: Запуск тестов
- **WHEN** запускается `./scripts/test.sh --fast`
- **THEN** тесты SteadCore проходят на машине разработки и печатают итог
