# Tasks

## 1. Конфигурация и гость
- [x] 1.1 Глобальный `containers.autoStart: false` позже заменён полем контейнера `autoStart` (см. change `container-model`); глобального параметра в конфиге и коде нет; `./scripts/gen-config.sh`
- [x] 1.2 `guest/agent/runtime.go`: при выключенном `autoStart` `restoreContainers` загружает контейнеры, но не запускает их (`created`/`exited`), при включённом — запускает; `go test ./...`

## 2. Хост и модель
- [x] 2.1 `LocalContainerState.created`, `ContainerRow.isRunning`, `CatalogMerge` для нового состояния; тесты `SteadCoreTests` (декодирование старого JSON, состояние строки)
- [x] 2.2 `LocalStore.markRunningContainersStopped()` и нормализация `.running` при неработающем движке
- [x] 2.3 `EngineController.syncWithDocker`: создаёт контейнеры без запуска при `autoStart=false`; `createContainer` больше не запускает контейнер; тексты логов обновлены

## 3. Кнопки и сценарии
- [x] 3.1 `EngineController.startContainer`/`stopContainer`, отложенный запуск при выключенном движке, выключение ВМ после остановки последнего запущенного контейнера
- [x] 3.2 `ContentView`: кнопки запуска/остановки у каждого контейнера, те же `canStartContainer`/`canStopContainer` для `.disabled`, обновлённая подсказка
- [x] 3.3 Проверки: `./scripts/test.sh`, `guest/agent go test ./...`, `sh -n`, `./scripts/ios.sh build`, `openspec validate containers-manual-lifecycle --strict`
- [ ] 3.4 Проверка на устройстве: запуск ВМ оставляет контейнеры остановленными, ▶ при выключенной ВМ включает движок, остановка последнего контейнера выключает ВМ (код и сборка готовы, на устройстве не проверено)
