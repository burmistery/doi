# Proposal

## Why

Временный тестовый OCI-образ (`test-oci.tar`) больше не нужен: образы и
контейнеры должны скачиваться и управляться из приложения через живой Docker
API. Золотой снапшот должен сохранять не только `data.img`, но и `images.img`,
иначе образы и контейнеры теряются при перезапуске приложения и сбросе среды.
При закрытии приложения нельзя молча терять изменения Docker и оставлять
файловую систему ext4 после жёсткого обрыва.

## What Changes

- Из приложения и сборки ресурсов удаляются все `tar`-архивы и установка
  тестового образа; гость при старте чистит старые файлы `/steady-oci`.
- Появляется управление Docker через Docker Engine API на loopback-порту QEMU:
  скачивание образа по имени сразу в хранилище containerd на `images.img`
  (без промежуточного `tar` на iPhone), список образов, создание и запуск
  контейнера с необязательной командой, публикация порта контейнера с
  пробросом `0.0.0.0:<порт>` на телефоне, удаление контейнеров и образов.
- Золотой снапшот версии 3 SHALL хранить состояние QEMU, `data.img` и
  `images.img` на один момент времени. При уходе приложения в фон снимается
  согласованный снимок при поставленной на паузу ВМ, после чего ВМ остаётся
  на паузе до возврата на экран.
- Снапшот помечается устаревшим (`stale`), как только гость снова запущен
  после восстановления или снятия снимка: старый снимок не может перетереть
  более новые диски. Следующий удачный снимок в фоне снимает пометку.
- Сброс состояния движка SHALL сначала штатно останавливать работающие
  контейнеры, `dockerd`, `containerd`, сбрасывать кэши и размонтировать
  `images.img` (`quiesce`), затем перезагружать гостя на тех же дисках.
  Ранее работавшие контейнеры после загрузки запускаются снова, а проброс
  портов и списки образов/контейнеров пересобираются по живому Docker API.

## Capabilities

### New Capabilities

- `docker-control`: управление образами и контейнерами через Docker API,
  сохранение состояния Docker в золотом снапшоте и при сбросе движка.

### Modified Capabilities

Нет.

## Impact

- `Sources/SteadCore/DockerClient.swift`, `Sources/SteadCore/GoldenSnapshot.swift`,
  `Sources/SteadCore/GuestAssets.swift`, `Sources/SteadCore/SteadPaths.swift`.
- `App/Sources/Stead/{EngineController,ContentView}.swift`,
  `App/Sources/QEMUShim/shim.c`, `App/xtool.yml`, `App/Resources/`.
- `guest/init/{stead-docker,stead-freeze,stead-sync-handler}`.
- `scripts/prepare-guest.sh`, `scripts/test-docker-e2e.py`,
  `Sources/SteadImageTool/main.swift`, `Tests/SteadCoreTests/`.
