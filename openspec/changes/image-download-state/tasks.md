# Tasks

## 1. Модель загрузок в SteadCore

- [x] 1.1 Добавить `Sources/SteadCore/Docker/DownloadBoard.swift`: `ImageDownload` (состояние `running`/`stalled`/`interrupted`/`failed`, прогресс, время последних байт, попытка) и `DownloadBoard` (старт с дедупликацией, снимок прогресса, `tick` тишины, обрыв, отказ, завершение, отмена, `restoreAfterRelaunch`, `rows(present:)`, `encoded`/`init(decoding:)`). Проверка: `./scripts/test.sh` зелёный.
- [x] 1.2 Сделать `PullProgress` и `Phase` `Codable`: снимок прогресса переживает перезапуск. Проверка: `testRelaunchRestoresInterruptedRecord` кодирует и читает запись с прогрессом.
- [x] 1.3 Добавить `Tests/SteadCoreTests/DownloadBoardTests.swift`: строка не пропадает при пересборке списка, дубль не создаётся, десять секунд тишины — `stalled`, минута — `interrupted` с сохранёнными байтами, «продолжить» сохраняет прогресс и поднимает попытку, перезапуск даёт `interrupted`, готовый образ не дублирует строку, отказ и отмена убирают запись как положено. Проверка: `./scripts/test.sh` — 12 тестов `DownloadBoardTests`, 0 падений.

## 2. Приложение рисует всё из одной модели

- [x] 2.1 В `AppModel` заменить `downloading: [String: Download]` и ручные вставки `downloading-<образ>` в `images` на `DownloadBoard` и вычисляемый `imageRows`. Проверка: `rg -n "downloading-" App/Sources` — только `DownloadBoard` и фильтры.
- [x] 2.2 Убрать `+ downloadingRows` из `refreshEngineState` и фильтр строк загрузок из `saveCachedImages`; «удалить» строку загрузки в `deleteImage` теперь отменяет скачивание. Проверка: `./scripts/ios.sh build` собирает приложение.
- [x] 2.3 Блок прогресса и карточка образа читают запись (`DownloadBlock`, `DownloadWords`): «нет данных, ждём», «прервано на N %» с кнопкой «Продолжить», проценты не убывают. Карточка контейнера показывает ход загрузки нужного образа. Проверка: `./scripts/ios.sh build`.
- [x] 2.4 Сторож тишины в `AppModel`: раз в секунду `tick`, обрыв задачи на `interrupted`, сохранение `downloads.json`; запись читается при старте и переводится в «прервано»; возврат из фона сбрасывает отсчёт тишины живым задачам. Проверка: `./scripts/ios.sh build`.

## 3. Проверка

- [x] 3.1 `./scripts/test.sh` — 419 тестов, 0 падений.
- [x] 3.2 `./scripts/ios.sh build` — приложение собирается без ошибок.
- [ ] 3.3 На устройстве (гейт `~/.hermes/stead-device-mode` = `off`, не проводилось): скачать `nginx:alpine`, переключать вкладки каждые 2 с — строка не исчезает, процент растёт; свернуть и открыть приложение — «прервано, продолжить» с тем же процентом; «Продолжить» доводит загрузку до конца; двух записей одного образа нет.
