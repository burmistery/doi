# golden-image Delta

## MODIFIED Requirements

### Requirement: Состав служб гостя
Гостевой образ SHALL содержать пять служб Stead в runlevel default:
`stead-control`, `stead-images`, `stead-data`, `stead-docker`, `stead-api`, а
также службу `dev`, закрывающую зависимость openrc.

#### Scenario: Успешная сборка образа гостя
- **WHEN** запускается `./scripts/prepare-guest.sh`
- **THEN** все пять служб Stead стоят в runlevel default, есть `dev`, а отметка `guest.img.stamp` содержит sha256 файлов `guest/init` и хеш `guest/build.sh`

### Requirement: Проверка состава образа при сборке
Сборка образа MUST проверять наличие всех служб и MUST прекращаться, если в
образе осталась прежняя служба: `stead-lockdown`, `stead-status`,
`stead-agent`, `stead-freeze`, `stead-snapshots`, `stead-images-import`,
`stead-sync`.

#### Scenario: В образе осталась старая служба
- **WHEN** prepare-guest.sh находит в образе `/etc/init.d/stead-lockdown`
- **THEN** скрипт завершается ошибкой и образ не попадает в бандл

### Requirement: Образ гостя без OCI-ISO
Гостевой образ и движок MUST NOT подключать дополнительный ISO-диск: гостю
доступны только корневой диск, диск данных, диск образов и сетевой проброс
портов Docker API и управления.

#### Scenario: Старт ВМ
- **WHEN** приложение запускает ВМ
- **THEN** движок получает корневой диск, диск данных и диск образов

## REMOVED Requirements

### Requirement: Поведение служб гостя
**Reason**: Старые `stead-sync`/`stead-freeze`/`stead-snapshots`/`stead-images-import` удалены; новое поведение — ранний шлагбаум `stead-control`/`stead-ctl` и `stead-images`/`stead-data`/`stead-docker`/`stead-api`.

## ADDED Requirements

### Requirement: Ранний шлагбаум и остановка гостя
Служба `stead-control` SHALL до монтирования data/images и запуска Docker
поднимать `stead-ctl` на TCP 2376 (`ping` → `ready`, `go` → `ok` и
`/run/stead-go`, `quiesce` → остановить контейнеры и `sync`, `status`).

#### Scenario: Запрос ping
- **WHEN** приложение отправляет `ping` на TCP 2376
- **THEN** `stead-ctl` отвечает `ready`

#### Scenario: Запрос go
- **WHEN** приложение отправляет `go` на TCP 2376
- **THEN** `stead-ctl` создаёт `/run/stead-go` и отвечает `ok`, после чего OpenRC монтирует диски и запускает Docker

#### Scenario: Запрос quiesce
- **WHEN** приложение выключает ВМ и отправляет `quiesce`
- **THEN** гость останавливает контейнеры, синхронизирует ФС и отвечает `ok`
