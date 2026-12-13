# Tasks

## 1. Правило и тексты в ядре

- [x] 1.1 `Sources/SteadCore/Engine/SnapshotDiagnosis.swift`: `SnapshotDisk`
  (формат, `supportsSnapshots`), `SnapshotSaveMethod` (`none`/`savevm`/
  `fileMigration`), `SnapshotCapability`, `SnapshotBlocker` (два текста:
  `technical` для журнала, `human` для экрана), `SnapshotDiagnosis` (два
  списка причин: восстановление и сохранение), `SnapshotGate.diagnose`.
  Проверка: `./scripts/test.sh` зелёный
- [x] 1.2 `SnapshotJournal`: строки `snapshot.save`, `snapshot.restore`,
  `boot.cold` с причинами и токенами. Проверка: `SnapshotDiagnosisTests`
  сверяет префиксы строк
- [x] 1.3 Тест-страж словаря: `human` любой причины не содержит «снимок»,
  «среда», «движок», «qemu», «raw», «qcow2», «restore», «boot» — по
  `openspec/specs/ui-terminology/spec.md`. Проверка: тест падает при
  возвращении внутреннего слова
- [x] 1.4 `SnapshotAttempt` + `SnapshotStore.{stateBytes,partialBytes,
  manifestBytes,loadAttempt,writeAttempt}`: итог попытки рядом с файлами
  состояния. Проверка: тест пишет/читает попытку и сверяет размеры файлов

## 2. Приложение: журнал и экран

- [x] 2.1 `EngineHosting.snapshotCapability` + реализация в `QEMUEngineHost`
  (диски `format=raw`, съёмка миграцией в файл, восстановление `-incoming`) и
  в `StubEngineHost` (ничего не обещает). Проверка: `./scripts/ios.sh build`
- [x] 2.2 `AppModel.prepareRestoreSource`: вместо молчаливого `nil` — строка
  `snapshot.restore`/`boot.cold` с причиной; причины сохранения пишутся всегда.
  Проверка: `./scripts/ios.sh build`, затем на устройстве строка в журнале
  запуска
- [x] 2.3 `AppModel.captureSnapshotForRestore`: пропуск и отказ тоже оставляют
  `snapshot.save` с причиной; итог пишется в `vmstate.attempt.json`.
  Проверка: `./scripts/ios.sh build`, затем на устройстве строка `snapshot.save`
  после ухода в фон
- [x] 2.4 `Views.snapshotUnavailableBanner`: «Восстановление недоступно:
  <причина>» на главном экране, только если прошлый запуск был;
  `snapshotDiagnosticLines` — технические причины на экране «Диагностика».
  Проверка: `./scripts/ios.sh build`
- [x] 2.5 Старт не ждёт 8 секунд ради журнала прошлого запуска, если состояние
  готово к восстановлению (окно требования «≤10 с»). Проверка:
  `./scripts/ios.sh build`

## 3. Шов QEMU

- [x] 3.1 `stead_qemu_save_state`: `cont` только если гость работал до съёмки
  (`query-status`); гость в фоне остаётся на паузе. Проверка: `./scripts/ios.sh
  build`; на устройстве после ухода в фон `qemu.log` не растёт и телефон не
  греется
- [ ] 3.2 На устройстве (с разрешения владельца, режим `off`): закрыть и
  открыть приложение после успешной съёмки — в журнале `snapshot.save` с
  размером и временем, затем `snapshot.restore`; время до `docker:` ≤10 с,
  контейнеры остановлены, списки на месте. Проверка: `qemu.log`/журнал запуска
  и `devcheck.py api /containers/json`
- [ ] 3.3 На устройстве: если восстановление не состоялось, экран показывает
  «Восстановление недоступно: <причина>», а причина совпадает с последней
  строкой `snapshot.save` прошлого запуска. Проверка: снимок экрана + журнал
