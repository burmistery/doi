# golden-image Specification

## Purpose

TBD - created by archiving change golden-image-core. Update Purpose after archive.

## Requirements

### Requirement: Состав гостевого образа

Гостевой образ SHALL состоять из ядра, initramfs и корневой файловой системы
Alpine с установленным Docker, собираемых воспроизводимо скриптом.

#### Scenario: Сборка образа
- **WHEN** запускается скрипт подготовки гостя
- **THEN** получаются ядро, initramfs и сжатый образ корневой ФС, помеченные
  контрольными суммами

#### Scenario: Приложение берёт готовый образ
- **WHEN** приложение собирается и в ресурсах нет гостевого образа
- **THEN** сборка копирует готовый образ из кэша и проверяет его контрольные суммы

### Requirement: Автостарт Docker в госте

Гостевой образ SHALL при загрузке поднимать сеть и демон Docker без входа
пользователя в систему.

#### Scenario: Холодная загрузка
- **WHEN** ВМ загружается с гостевого образа
- **THEN** демон Docker поднимается и начинает отвечать на TCP-порту, а гость
  не требует логина

### Requirement: Гость не зависит от старого OCI-ISO

Гостевой образ MUST NOT требовать для запуска дополнительных образов, ISO-склада
или монтирования дисков, кроме корневого диска и диска данных.

#### Scenario: Запуск ВМ
- **WHEN** приложение запускает ВМ
- **THEN** используются только корневой диск, диск данных и сетевой проброс
  TCP-порта Docker на localhost

### Requirement: Состав служб гостя

Гостевой образ SHALL содержать ровно четыре службы Stead в runlevel default:
`stead-data`, `stead-docker`, `stead-api`, `stead-sync`, а также службу `dev`,
закрывающую зависимость openrc.

#### Scenario: Успешная сборка образа гостя
- **WHEN** запускается `./scripts/prepare-guest.sh`
- **THEN** все четыре службы Stead стоят в runlevel default, есть `dev`,
  а отметка `guest.img.stamp` содержит sha256 файлов `guest/init` и хеш
  `guest/build.sh`

### Requirement: Поведение служб гостя

`stead-data` MUST монтировать диск данных в `/var/lib/docker` до старта
`stead-docker`. `stead-docker` MUST поднимать containerd и dockerd с
ожиданием готовности. `stead-api` MUST слушать TCP 2375 и проксировать его в
`/var/run/docker.sock`. `stead-sync` MUST принимать `sync` на TCP 2376 и
отвечать `ok`.

#### Scenario: Запрос sync
- **WHEN** приложение отправляет строку `sync` на TCP 2376 гостя
- **THEN** гость синхронизирует ФС и отвечает `ok`

### Requirement: Проверка состава образа при сборке

Сборка образа MUST проверять наличие всех служб и MUST прекращаться, если в
образе осталась прежняя служба: `stead-lockdown`, `stead-status`,
`stead-control`, `stead-images`, `stead-images-import`, `stead-agent`,
`stead-freeze`, `stead-snapshots`.

#### Scenario: В образе осталась старая служба
- **WHEN** prepare-guest.sh находит в образе `/etc/init.d/stead-lockdown`
- **THEN** скрипт завершается ошибкой и образ не попадает в бандл

### Requirement: Образ гостя без OCI-ISO

Гостевой образ и движок MUST NOT подключать дополнительный ISO-диск или
склад образов: гостю доступны только корневой диск, диск данных и сетевой
проброс портов Docker API и sync.

#### Scenario: Старт ВМ
- **WHEN** приложение запускает ВМ
- **THEN** движок получает только корневой диск и диск данных
