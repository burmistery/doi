# Задачи

- [x] 1. Понять причину: `isBusyPending` (локальные `.pending`) попадал в `running`-секцию при готовом движке; готовность движка считалась работой.
- [x] 2. `AppItem`: фактический `isRunning` по живому Docker (`dockerKnown`/`dockerState`); `isBusyPending` не участвует в группировке.
- [x] 3. `AppsScreen`: `running`/`stopped`, `runningCells`/`stoppedCells` только по `isRunning`; группы переезжают в «Работают» только при реально работающем участнике.
- [x] 4. `GroupFolderView`: секции «Работают/Остановлены» только по `isRunning`.
- [x] 5. Единый `EngineController.appItem(for:)` для `AppsScreen`, `AppDetailScreen`, `GroupFolderView`, `GroupsScreen`, `TerminalScreen`.
- [x] 6. `./scripts/ios.sh build`, `./scripts/test.sh` (92/92 после правки `dev`), `openspec validate`.
- [x] 7. `dev` `0e37436`: `CatalogMerge.containers` при `dockerKnown == true` для несовпавшей локальной записи отдаёт `exited` (`.running`) / «ждёт Docker» (`.pending`) и обнуляет устаревший `dockerID`; `ContainerRow.isRunning` требует `!isPending`; тест `testCatalogMergeIgnoresLocalRunningWhenDockerIsKnownAndMissing`; гейты старта/остановки проверены.
