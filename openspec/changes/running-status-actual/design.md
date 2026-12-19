# Решения

- `AppItem` получает `dockerKnown` и `dockerState` (состояние контейнера из `controller.dockerContainers` по `row.dockerID`). `isRunning`:
  - движок не готов → `false`;
  - живой список Docker прочитан → `dockerState` равен `running`/`restarting`;
  - список ещё не прочитан → `row.isRunning`, но не `.pending`/ожидание.
- `isBusyPending` остаётся для подписи «Создаётся…», но исключён из `running`/`stopped`-фильтра: `running = items.filter { $0.isRunning }`, `stopped = items.filter { !$0.isRunning }`. В `runningCells` группа попадает только при `isRunning` у участника; в `stoppedCells` активные группы определяются так же.
- В `GroupFolderView` секции строятся по `isRunning`; `runningCount`/`anyRunning` уже считались по нему.
- `EngineController.appItem(for:)` — единая точка сборки строки для `AppsScreen`, `AppDetailScreen`, `GroupFolderView`, `GroupsScreen` (обёртки клонирования) и `TerminalScreen`.
- Ожидание создания и старт не считаются активностью: карточка остаётся в «Остановлены» с прежним оранжевым индикатором старта, а после подтверждения Docker переезжает в «Работают» (анимация `runningCells.map(\.id)`).
