# golden-image Delta

## MODIFIED Requirements

### Requirement: Состав гостевого образа

Гостевой образ SHALL состоять из ядра Linux, initramfs и минимальной корневой
ФС без Alpine, OpenRC и dockerd: static busybox, `/sbin/init` (PID 1 на shell),
containerd, containerd-shim-runc-v2, runc, iproute2, iptables-nft, e2fsprogs,
нужные модули ядра и `stead-agent` (статическая сборка Go). Сборка MUST
проверять отсутствие Alpine/OpenRC/dockerd и наличие обязательных файлов.

#### Scenario: Сборка образа
- **WHEN** запускается скрипт подготовки гостя
- **THEN** получаются ядро, initramfs и сжатый образ корневой ФС, помеченные
  контрольными суммами

#### Scenario: Приложение берёт готовый образ
- **WHEN** приложение собирается и в ресурсах нет гостевого образа
- **THEN** сборка копирует готовый образ из кэша и проверяет его контрольные суммы

### Requirement: Автостарт Docker в госте

Гостевой образ SHALL при загрузке без входа пользователя поднимать сеть,
ранний шлагбаум, containerd и `stead-agent`, который отвечает на TCP 2375
Docker Engine API. Демон `dockerd` MUST NOT запускаться.

#### Scenario: Холодная загрузка
- **WHEN** ВМ загружается с гостевого образа
- **THEN** после `go` монтируются диски, поднимаются containerd и `stead-agent`,
  Docker API отвечает на TCP-порту, а гость не требует логина

### Requirement: Гость не зависит от старого OCI-ISO

Гостевой образ MUST NOT требовать для запуска дополнительных образов, ISO-склада
или монтирования дисков, кроме корневого диска, диска данных и диска образов.

#### Scenario: Запуск ВМ
- **WHEN** приложение запускает ВМ
- **THEN** используются только корневой диск, диск данных, диск образов и сетевой
  проброс TCP-порта Docker API на localhost

### Requirement: Проверка состава образа при сборке

Сборка образа MUST прекращаться, если в образе остались Alpine, OpenRC или
dockerd (`/etc/alpine-release`, `/usr/bin/apk`, `/sbin/openrc`,
`/usr/bin/dockerd`, `/etc/init.d`) или нет обязательных файлов (`/sbin/init`,
`stead-agent`, containerd, shim, runc, config.toml).

#### Scenario: В образе осталась старая служба
- **WHEN** prepare-guest.sh находит в образе `/etc/init.d/stead-lockdown`
- **THEN** скрипт завершается ошибкой и образ не попадает в бандл

### Requirement: Образ гостя без OCI-ISO

Гостевой образ и движок MUST NOT подключать дополнительный ISO-диск или
склад образов: гостю доступны корневой диск, диск данных, диск образов,
служебный qcow2-диск состояния (гость его не монтирует) и сетевой проброс
портов Docker API и управления.

#### Scenario: Старт ВМ
- **WHEN** приложение запускает ВМ
- **THEN** движок получает корневой диск, диск данных, диск образов и служебный qcow2-диск состояния

## REMOVED Requirements

### Requirement: Состав служб гостя
**Reason**: OpenRC и службы `stead-data`/`stead-docker`/`stead-api`/`dev` удалены; PID 1 — `/sbin/init` на shell, ранний шлагбаум и API поднимает `stead-agent`.

### Requirement: Поведение служб гостя
**Reason**: `dockerd`, `socat` и OpenRC-службы удалены; диск данных монтируется в `/var/lib/stead`, containerd запускает `/sbin/init`, Docker API реализует `stead-agent`, управление идёт через `stead-agent --control`.

## ADDED Requirements

### Requirement: Ранний шлагбаум и остановка гостя

`/sbin/init` SHALL до монтирования data/images запускать `stead-agent --control`
на TCP 2376 (`ping` → `ready`, `go` → файл `/run/stead-go` и `ok`,
`quiesce` → остановить контейнеры и `sync`, `status`).

#### Scenario: Запрос ping
- **WHEN** приложение отправляет `ping` на TCP 2376
- **THEN** гость отвечает `ready`

#### Scenario: Запрос go
- **WHEN** приложение отправляет `go` на TCP 2376
- **THEN** гость создаёт `/run/stead-go` и отвечает `ok`, после чего монтирует диски и запускает containerd

#### Scenario: Запрос quiesce
- **WHEN** приложение выключает ВМ и отправляет `quiesce`
- **THEN** гость штатно останавливает контейнеры, синхронизирует ФС и отвечает `ok`

### Requirement: Docker API без dockerd

`stead-agent` SHALL обслуживать Docker Engine API на TCP 2375 поверх containerd:
`/_ping`, `/version`, `/images/json`, удаление образа, список/создание/запуск/
остановка/удаление контейнеров, логи. Контейнеры SHALL запускаться через
containerd/runc с overlayfs-снапшотами с `images.img`, сетью bridge с NAT и
пробросом опубликованных портов; при следующем старте гостя контейнеры с
политикой перезапуска SHALL подниматься автоматически.

#### Scenario: Создание и запуск контейнера
- **WHEN** приложение создаёт контейнер из образа на `images.img` и вызывает start
- **THEN** `stead-agent` создаёт задачу containerd, поднимает сеть и проброс порта, а сервис внутри контейнера отвечает по опубликованному порту

#### Scenario: Перезапуск контейнеров после выключения ВМ
- **WHEN** ВМ выключена и снова включена на тех же дисках
- **THEN** контейнеры с политикой `unless-stopped` автоматически запускаются и снова отвечают по своим портам

#### Scenario: Скачивание образа через Docker API
- **WHEN** кто-то вызывает `POST /images/create` или `/images/load`
- **THEN** `stead-agent` отвечает 501 и объясняет, что образы готовятся на iPhone в OCI и раскладываются в images.img без dockerd
