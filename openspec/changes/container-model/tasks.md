# Tasks

## 1. Конфиг и модель
- [x] 1.1 Удалить глобальный `containers.autoStart` из `config/stead.json`, `scripts/gen_config.py`, сгенерированных `SteadConfig.swift` / `config_gen.go`; `./scripts/gen-config.sh`
- [x] 1.2 Расширить `LocalContainer`: `mounts`, `ports` (`PortMapping` с `hostPort?`), `lanAccess`, `autoStart`, `restartPolicy`, `memoryLimitMB`, `nanoCpus`, `user`, `privileged`, `labels`, `groupID`, `logConfig`; `ContainerPortRules`; `PendingDeletes.removeVolumes`/`renames`; тесты `ContainerModelTests` и `LocalStoreTests.testLocalContainerDefaults`
- [x] 1.3 `CatalogMerge` показывает в строке контейнера несколько портов, тома и автозапуск
- [x] 1.4 Терпимый декод `LocalContainer` и вложенных объектов (`decodeIfPresent`, старый одиночный порт в `ports`); тесты `ContainerModelTests.testDecodeOldRecordUsesDefaultsAndKeepsLegacyPort`, `testDecodeOldNestedObjectsUsesDefaults`, `LocalStoreTests.testOldContainersFileLoadsAndSavesInCurrentFormat`; `./scripts/test.sh` — 68 тестов без падений

## 2. DockerAPIKit
- [x] 2.1 `CreateRequest.HostConfig` (монтирования, память, nanoCPUs, privileged, networkMode, extraHosts, logConfig), `user`, `labels`, `autoStart`; `DockerPort.hostIP`; `inspectContainer`, `renameContainer`, `removeContainer(volumes:)`
- [x] 2.2 Тесты `DockerInspectTests`; `swift test` в `DockerAPIKit` — 20 тестов без падений; сабмодуль закоммичен и запушен, указатель в `develop` обновлён

## 3. Гостевой агент
- [x] 3.1 `guest/agent/config.go`: `ContainerConfig`, `MountSpec`, `RestartPolicySpec`, `LogConfigSpec`, `volumesDir`; тесты `TestParseMounts`, `TestParseMountsRejectsInvalid`, `TestRemoveContainerVolumesKeepsShared`
- [x] 3.2 `CreateHostConfig` и валидации (`ShmSize`, `Memory`, `NanoCpus`, `ExtraHosts`, лимит тела запроса), `imageDefaults`, `privilegedSpecOpt`, `checkStartPortConflict` с `409`, `handleInspectContainer`, `handleRenameContainer`, `removeContainerVolumes`, `v=1`
- [x] 3.3 Политики перезапуска: `shouldRestartAfterExit`, `restartBackoff`, `scheduleRestart`, `RestartCount` в метках и inspect, отмена при явной остановке; тесты `TestShouldRestartAfterExit`, `TestRestartBackoffGrowsAndCaps`, `TestRestoreStateHonorsAutoStart`, `go test ./...` в `guest/agent` — ок, `gofmt` чистый
- [x] 3.4 Автозапуск по полю контейнера (`AutoStart`, `stead.auto_start`, `ContainerConfig.autoStart`); `restoreState` не зависит от политики перезапуска

## 4. Приложение
- [x] 4.1 `createContainer` с новыми параметрами и валидацией; `dockerCreateRequest` передаёт `HostConfig`, метки, пользователя, `AutoStart`
- [x] 4.2 `lanAccess`: адрес привязки `0.0.0.0`/`127.0.0.1` в `PortBindings` и `forwardedBindAddresses`; переоформление `hostfwd` при смене и после перезапуска/возврата из фона
- [x] 4.3 `syncWithDocker`: автостарт по полю контейнера, отложенные удаления с `volumes`, отложенные переименования, `startRestoreRefresh` только при наличии контейнеров с `autoStart`
- [x] 4.4 Проверка конфликта портов в `performStartContainer`; `renameContainer`, `deleteContainerRow(removeVolumes:)`, `containerDraft`, `editContainer`, `cloneContainer`, `setContainerAutoStart`, `setContainerLanAccess`, `portConflicts`

## 5. Проверки
- [x] 5.1 `./scripts/test.sh --fast` и `./scripts/test.sh` — `Executed 50 tests, with 0 failures`
- [x] 5.2 `./scripts/ios.sh build` — сборка без предупреждений, Build info 546
- [x] 5.3 `scripts/test-docker-e2e.py` (QEMU-стенд) расширен сценариями inspect/метки/лимиты/монтирования/конфликт порта/`v=1`/on-failure:2/on-failure код 0/always+stop/AutoStart после сброса/rename — `E2E OK`
- [x] 5.4 `openspec validate container-model --strict` — valid
- [ ] 5.5 Проверка на iPhone: создание контейнера с томом/портами/LAN/лимитами, переключение LAN, редактирование и клон, автозапуск после перезапуска ВМ (код, сборка и QEMU-стенд готовы, на устройстве не проверено)
