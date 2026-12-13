# Tasks

## 1. Правила удаления в ядре

- [x] 1.1 `Sources/SteadCore/OCI/ImageRemoval.swift`: `ImageRemoval`
  (`dropRow`, `refused`, `local`, `engine`, `queued`) и
  `ImageRemovalRules.plan(image:storedReferences:containersUsing:engineReady:)`.
  Проверка: `Tests/SteadCoreTests/ImageRemovalTests.swift` —
  `testStoredImageIsRemovedLocallyWithoutEngine`, `testEngineImageIsQueuedWhenEngineIsDown`,
  `testEngineImageIsRemovedWhenEngineIsReady`, `testRefusesWhenContainerUsesImage`,
  `testRefusalBeatsLocalRemoval`, `testDownloadingRowIsDroppedWithoutEngine`.
- [x] 1.2 Тексты для человека: `refusal(containers:)` (имена контейнеров),
  `queuedNote(reference:)`, `reason(for:)` (сеть, 409, 404, `ImageLayoutError`),
  `isAlreadyGone(_:)`. Проверка: `testNetworkErrorIsNotShownToHuman`,
  `testSilentEngineIsReportedAsNotAnswering`, `testBusyImageAnswerFromDockerIsExplained`,
  `testQueuedNoteIsHonest`, `testRefusalNamesEveryContainer`.
- [x] 1.3 `ImageRemovalQueue`: `Store/pending-removals.json`, атомарная запись, без
  дублей, битый файл — «пусто». Проверка: `testQueueSurvivesRestart`,
  `testQueueDoesNotDuplicate`, `testCorruptedQueueIsTreatedAsEmpty`.

## 2. Приложение

- [x] 2.1 `AppModel.deleteImage`: исполняет решение `plan` — локально, в движке
  или в очередь; `removeImageFromEngine` удаляет без `force` и считает 404
  успехом. Проверка: `./scripts/ios.sh build` собирает `.app`.
- [x] 2.2 Очередь выполняется при готовности движка (`engineState = .ready`),
  причина неудачи — в журнал, задание остаётся до следующего старта.
  Проверка: сборка + `drainPendingImageRemovals` в журнале запуска.
- [x] 2.3 `Views.swift`: у занятого образа в диалоге только «Отмена» и причина с
  именами контейнеров; строка поставленного в очередь образа пишет «удалится
  после запуска Docker». Проверка: сборка `./scripts/ios.sh build`.
- [x] 2.4 `QEMUEngineHost.removeImage` без `force`. Проверка: сборка + тесты ядра.

## 3. Проверка

- [x] 3.1 `./scripts/test.sh` — тесты ядра, включая новый набор
  `ImageRemovalTests` (19 тестов).
- [x] 3.2 `./scripts/ios.sh build` — приложение собирается и упаковывается в `.app`.
- [ ] 3.3 На устройстве (с разрешения владельца): запустить среду и сразу удалить
  образ → понятный результат без «network connection was lost». Делает `qa`:
  требует телефона и разрешения владельца.
