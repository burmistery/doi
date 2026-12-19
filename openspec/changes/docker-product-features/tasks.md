# Задачи: docker-product-features

## 1. Тома и файлы
- [x] 1.1 `guest/agent/volumes.go`: список/создание/inspect/удаление томов,
      usage/refcount, файловые операции (list/read/write/upload/mkdir/rename/
      delete), безопасные пути; маршруты в `ServeHTTP`; unit-тесты
- [x] 1.2 `DockerAPIKit`: модели и методы томов/файлов; тесты
- [x] 1.3 `EngineController`: published-тома, refresh/create/remove/read/write/
      list/delete/rename; тесты SteadCore при необходимости

## 2. Сети и группы
- [x] 2.1 `guest/agent/network.go`: `networks.json`, встроенные сети,
      динамические мосты/подсети/IPAM, iptables, `/etc/hosts` участников,
      Docker API `/networks*`, создание контейнера в сети; unit-тесты
- [x] 2.2 `DockerAPIKit`: проверка/дополнение network-методов и тестов
- [x] 2.3 `SteadCore`/`EngineController`: группы (`ContainerGroup`), операции
      создания/удаления/переименования, назначение `groupID` при создании
      и синхронизации, клон группы; тесты
- [x] 2.4 контейнеры без группы изолированы друг от друга: `bridge_slave
      isolated on` на veth, без соседей в `/etc/hosts`; unit-тесты

## 3. Терминал и Docker API
- [x] 3.1 `guest/agent/exec.go`: `/exec`, `/exec/<id>/start` (hijack + detach),
      `/exec/<id>/resize`, `/exec/<id>/json`, `/containers/<id>/attach`
- [x] 3.2 `guest/agent`: `pause`/`unpause`, `top`, `wait`, `commit`,
      `/info`, `/system/df`, `/images/<name>/json`, `/images/<name>/tag`,
      `/images/save`, `/images/prune`, `/images/load`
- [x] 3.3 `DockerAPIKit`: терминал (сессия с stdin/onOutput/resize),
      образы, system, pause/top/wait/commit; тесты
- [x] 3.4 `EngineController`: методы терминала/пауза/top/wait/commit/образы/
      system для UI

## 4. Сборка Dockerfile
- [x] 4.1 `guest/agent/build.go`: парсер Dockerfile и сборка подмножества,
      `POST /build`, прогресс NDJSON; unit-тесты парсера
- [x] 4.2 `DockerAPIKit`/`EngineController`: `buildImage`, прогресс; тесты

## 5. Дополнительно
- [x] 5.1 `SteadCore/ContainerRecipe.swift`: текстовый рецепт, компактный
      формат, без секретов; тесты
- [x] 5.2 `SteadCore/Diagnostics.swift`: сбор и zip-архив диагностики; тесты
- [x] 5.3 `SteadCore/ResourcePlanner.swift` + guest swap + авто-память/CPU в
      `EngineController`; тесты
- [x] 5.4 `StateDisk.resize`, агент resize, `EngineController.extendDataDisk`,
      пересоздание golden/сброс движка; тесты
- [x] 5.5 `SteadCore/DockerHubCatalog.swift` и методы `EngineController`;
      тесты; конфиг/генерация при необходимости

## 6. Проверка
- [x] 6.1 `go test ./...` в `guest/agent`
- [x] 6.2 `swift test` в `.packages/DockerAPIKit`, `./scripts/test.sh --fast`,
      `./scripts/test.sh`, `./scripts/ios.sh build`
- [ ] 6.3 `scripts/test-docker-e2e.py` — новые сценарии (тома/файлы, сети,
      exec, образы, build), `E2E OK` — не выполнено: на машине нет
      qemu-system-aarch64, сценарии не дописаны
- [x] 6.4 `openspec validate docker-product-features --strict`
- [x] Тома при выключенном Docker: LocalVolumeStore на data.img (список, создание, удаление, файлы), `LocalVolumeTests`; `./scripts/test.sh` — 70 тестов
