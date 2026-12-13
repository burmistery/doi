# Tasks

## 1. Одна модель слов о загрузке (ядро)

- [x] 1.1 Добавить `Sources/SteadCore/Docker/DownloadStatus.swift`: `short`, `detail`, `facts`, `percent`, `waitingForManifest` — «получаю манифест…», «скачивается слой N из M — X из Y МБ», «распаковка», «сохранение», «готов», «нет ответа от registry, ждём», «ошибка». Проверка: `./scripts/test.sh --fast` — `DownloadStatusTests` зелёные.
- [x] 1.2 Убрать `DownloadWords` из приложения; `DownloadBlock`, `Views` и карточка контейнера берут подписи из ядра. Проверка: `./scripts/ios.sh build`.
- [x] 1.3 Добавить в `DownloadBoard` состояние `done` и `complete(at:)`: конец загрузки виден словом «готов», строка списка при этом не дублируется, после перезапуска «готов» выбрасывается. Проверка: `testDoneIsVisible`, `testRelaunchDropsDoneAndInterruptsRunning`.

## 2. Список образов из двух источников

- [x] 2.1 `ImageSummary` получает `repoDigests`, `inStore`, `inDocker`; чтение `RepoTags`/`RepoDigests` терпит `null` и отсутствие полей. Проверка: `testDanglingImageDoesNotBreakTheEngineList`.
- [x] 2.2 `ImageCatalog.merge(stored:engine:)` сводит строки по digest манифеста, при совпадении — одна строка с двумя признаками; образ только в Docker остаётся в списке. Проверка: `ImageRowTests` (`testDockerOnlyImageIsListed`, `testSameDigestIsOneRowWithBothMarks`, `testStoredOnlyRowKeepsOciID`).
- [x] 2.3 `AppModel.refreshEngineState` пишет в журнал непрочитанный список движка вместо молчаливого `try?`. Проверка: `./scripts/ios.sh build`.
- [x] 2.4 Карточка образа показывает признаки «в хранилище · в Docker»; удаление выбирает место (Docker / хранилище / оба с подтверждением). Признаки — из `ImageStatus` (та же модель, что у автоимпорта `t_969daa28`), не вторая строка. Проверка: `./scripts/ios.sh build`.

## 3. Проверка

- [x] 3.1 `./scripts/test.sh --fast` — 503 теста, 0 падений.
- [x] 3.2 `./scripts/ios.sh build` — приложение собирается без ошибок.
- [ ] 3.3 На устройстве (граница карточки: проверяет владелец на своей сборке): «Скачать» для `excalidraw` — строка и статус за ≤1 с, прогресс идёт; `memos` виден с признаком «в Docker»; удаление образа только из Docker не ломает контейнер.
