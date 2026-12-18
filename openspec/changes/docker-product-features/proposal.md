# docker-product-features — полный бэкенд Docker-возможностей Stead

## Why

Чтобы продукт был готов к проверке владельца, бэкенду и библиотекам нужны
все возможности из §2 `docs/design/ui-requirements.md`, которые ещё не
реализованы: файлы томов, сети/группы с резолвом имён, терминал и
расширенный локальный API (совместимость с docker CLI/Portainer), сборка
образов из Dockerfile-подмножества, операции с образами (inspect/tag/save/
prune/system df), текстовый рецепт, zip-отчёт об ошибках, автоподбор
памяти/CPU, swap в госте, расширение `data.img`, пересоздание снимка, каталог
Docker Hub. GUI не входит в задачу: фронтенд подключает готовые методы
`EngineController` и типы `SteadCore`/`DockerAPIKit`.

## What Changes

- **Тома и файлы**: Docker-совместимые `/volumes*` и файловые операции
  агента (список, чтение, запись, загрузка, mkdir, удаление, rename/copy,
  размер), API `DockerAPIKit`, методы `EngineController`.
- **Сети/группы**: сети-мосты в госте, изоляция, резолв имён участников
  через обновляемые `/etc/hosts`, Docker API `/networks*` (list/inspect/
  create/remove/connect/disconnect), `EngineController` — группы
  контейнеров (создать/удалить/переименовать, назначить группу, клон
  группы).
- **Терминал и API**: `/exec` + `/exec/{id}/start` (включая hijack),
  `/containers/{id}/attach`, `pause`/`unpause`, `top`, `wait`, `commit`,
  `/info`, `/system/df`; образы: `/images/{name}/json`, `/images/{name}/tag`,
  `/images/save` (OCI-архив), `/images/prune`, `/images/load`; интерактивный
  терминал в `DockerAPIKit`/`EngineController`; docker CLI/Portainer-совместимые
  ответы.
- **Сборка образов**: минимальный сборщик Dockerfile-подмножества в госте
  (`POST /build`), API в `DockerAPIKit`, `EngineController.buildImage`.
- **Дополнительно**: текстовый рецепт (encode/decode, компактный QR-формат,
  без секретов), zip-отчёт об ошибках, план ресурсов (авто-память/CPU),
  swap в госте, увеличение `data.img`, пересоздание/сброс снимка из
  движка, каталог Docker Hub с кэшем и офлайн-фолбэком.

## Impact

- `guest/agent/*.go` (новые файлы `volumes.go`, `network.go`, `exec.go`,
  `images.go`, `build.go`, `system.go`, `swap.go`), `guest/agent/config.go`,
  `config/stead.json`, `scripts/gen_config.py`.
- `.packages/DockerAPIKit` (новые файлы/методы, тесты сабмодуля).
- `Sources/SteadCore` (рецепт, диагностика, ресурсы, каталог, группы,
  `LocalStore`).
- `App/Sources/Stead/EngineController.swift` (публичные модели/методы для
  фронтенда).
- `scripts/test-docker-e2e.py`, `Tests/SteadCoreTests`, `guest/agent/*_test.go`.
