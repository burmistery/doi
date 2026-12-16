# Proposal

## Why

Владелец не смог удалить образ из приложения, а скачивание образов и создание
контейнеров по-прежнему требовали запущенного Docker. Stead сам управляет
образами и контейнерами, поэтому эти операции должны работать при выключенном
Docker, а ВМ должна уметь замораживаться отдельной кнопкой.

## What Changes

- Исправлено удаление образа: `LoopbackDockerTransport` больше не кодирует
  путь второй раз (`sha256%3A…` → `sha256%253A…`), из-за чего `DELETE
  /images/<id>` не находил образ; диалоги удаления сведены к одному.
- Скачивание образов идёт напрямую из реестра по OCI Distribution API в
  хранилище iPhone (`Store/oci`) — без Docker; слои качаются параллельно (4
  соединения), каждый блоб проверяется по sha256.
- Контейнеры создаются и удаляются в локальном каталоге iPhone даже при
  выключенном Docker; при включении ВМ образы не импортируются через
  `POST /images/load`, а подготавливаются на диске образов iPhone и
  монтируются в Docker через готовые снапшоты containerd.
- Добавлена кнопка «Выключить ВМ (заморозить)» / «Включить ВМ»: пауза VCPU
  после `sync` гостя, пометка золотого снапшота устаревшим перед
  возобновлением.

## Capabilities

### New Capabilities

- `offline-docker`: скачивание образов и управление контейнерами без Docker,
  локальное OCI-хранилище и синхронизация с Docker, заморозка ВМ.

### Modified Capabilities

Нет.

## Impact

- `Sources/SteadCore/OCI/*`, `Sources/SteadCore/DockerClient.swift`,
  `Sources/SteadCore/SteadPaths.swift`.
- `App/Sources/Stead/{EngineController,ContentView}.swift`,
  `App/Sources/Stead/URLSessionRegistryTransport.swift`.
- `Tests/SteadCoreTests/`, `Sources/SteadImageTool/`, `scripts/test-docker-e2e.py`.
