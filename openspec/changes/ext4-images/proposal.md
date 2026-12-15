# Proposal

## Why

Docker-образы и контейнеры должны жить отдельно от золотого снапшота и
внутренностей Docker, чтобы iPhone мог читать и менять их при выключенном
движке. Сейчас `data.img` с `/var/lib/docker` входит в золотой снапшот, а
распаковать OCI-слои средствами iPhone нельзя: движок хранит их в своём
overlayfs внутри диска данных.

## What Changes

- Появляется отдельный ext4-шаблон `images.img`, монтируемый в госте как
  `/dev/vdc` → `/var/lib/containerd` и не входящий в золотой снапшот.
- iPhone (lwext4) SHALL уметь положить OCI-расклад на этот диск (`/steady-oci`)
  и нативно распаковать OCI-слои в `fs` закоммиченных снапшотов containerd по
  карте `stead-snapshots.map`, с превращением whiteout в нативный маркер
  overlayfs. Docker при этом остановлен, диск размонтирован, ВМ на паузе.
- Гость SHALL по команде `freeze` останавливать `stead-api`, `dockerd` и
  `containerd`, размонтировать `/dev/vdc`, а по `thaw` — проверять ФС,
  монтировать диск обратно, поднимать `containerd`, регистрировать образы из
  `/steady-oci` без распаковки (`ctr images import --no-unpack`) и запускать
  `dockerd`; после старта Docker сам видит образ, без ручных действий.
- В комплект приложения временно вкладывается маленький тестовый OCI-образ
  (`test-oci.tar`); после проверки на устройстве его надо убрать.

## Capabilities

### New Capabilities

- `images-storage`: отдельный ext4-диск образов, нативная установка OCI-слоёв
  iPhone-кодом, заморозка/разморозка гостя и автоматическое обнаружение образа
  Docker.

### Modified Capabilities

Нет.

## Impact

- `Sources/CLEXT4/**`, `Sources/SteadCore/Ext4/**`, `Sources/SteadCore/OCI/LayerApply.swift`.
- `Sources/SteadCore/{SteadPaths,GuestAssets,DockerProbe}.swift`, `Sources/SteadCore/Ext4/{SnapshotMap,OCIArchive,TestImageInstaller}.swift`.
- `App/Sources/Stead/EngineController.swift` — установка тестового образа при холодном старте и после сброса.
- `App/Sources/QEMUShim/{shim.c,include/QEMUShim.h}` — третий диск `images` и сброс его кэша.
- `guest/init/{stead-images,stead-images-import,stead-freeze,stead-data,stead-docker}`, `guest/build.sh`, `scripts/prepare-guest.sh`, `scripts/make-test-oci.py`, `scripts/test-ext4-images-smoke.py`.
- `App/Resources/{images.img.*,test-oci.tar}` (временный тестовый образ), `App/xtool.yml`.
