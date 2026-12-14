# Tasks

## 1. Транспорт и клиент OCI Distribution API в SteadCore

- [ ] 1.1 `Sources/SteadCore/OCI/RegistryTransport.swift`: `protocol RegistryTransport`
  (`get` — статус, заголовки, тело; `download` — поток в файл с колбэком
  прогресса) по образцу `DockerTransport`
  (`Sources/SteadCore/Docker/Client.swift:40`). В ядре нет `URLSession`: проверка —
  `grep -rn "URLSession" Sources/SteadCore/OCI/` не находит ничего; тест на
  фейковом транспорте идёт на Linux.
- [ ] 1.2 `Sources/SteadCore/OCI/RegistryClient.swift`: `GET /v2/`, разбор
  `WWW-Authenticate` (`realm`, `service`, `scope`), получение Bearer/Basic-токена,
  повтор исходного запроса через `RegistryTransport`. Проверка: юнит-тест на
  зафиксированном `401` + токене возвращает манифест; тест на отказ в токене даёт
  типизированную ошибку «требует авторизации».
- [ ] 1.3 `Sources/SteadCore/OCI/RegistryManifest.swift`: разбор
  `application/vnd.oci.image.index.v1+json` и `manifest.list`; выбор `linux/arm64`;
  отказ с причиной, если arm64 нет. Проверка: тесты на трёх манифестах (один arm64,
  два с чужими архитектурами, индекс без arm64).
- [ ] 1.4 `Sources/SteadCore/OCI/BlobDownloader.swift`: поток в `.part`-файл через
  `RegistryTransport.download`, инкрементальный SHA-256, переименование в
  `blobs/sha256/<hex>` только после совпадения digest; поддержка `Range` для
  докачки. Проверка: тест обрыва на середине не оставляет файла в `blobs/`; тест
  докачки качает только остаток.
- [ ] 1.5 `Sources/SteadCore/OCI/ImageLayout.swift`: `oci-layout`, `index.json` с
  аннотацией `org.opencontainers.image.ref.name`, атомарная запись индекса,
  дедупликация по digest, пересборка `Store/index.json` из `oci/index.json`.
  Проверка: тест двух манифестов с общим слоем даёт один файл и два дескриптора.
- [ ] 1.6 `Sources/SteadCore/OCI/ImageCatalog.swift`: список образов для UI из
  `index.json` + `images.json`, слияние с ответом движка как уточнением. Проверка:
  `ImageCatalogTests` — список читается без движка, пустое хранилище ≠ ошибка,
  битый `index.json` даёт ошибку, а не пустой список.

## 2. Скачивание без движка в приложении

- [ ] 2.1 `App/Sources/Stead/URLSessionRegistryTransport.swift`: реализация
  `RegistryTransport` на `URLSession` под `#if canImport(Darwin)` (как
  `LoopbackDockerTransport`, `Sources/SteadCore/Docker/Client.swift:443`), с
  таймаутами на крупные слои. Проверка: `./scripts/ios.sh build` собирает
  приложение; в `Sources/SteadCore` нет `URLSession`.
- [ ] 2.2 `AppModel.downloadImage` перевести на `RegistryClient` вместо
  `host.pullImage`; убрать зависимость от `connectedClient()`. Проверка: на
  устройстве при остановленном движке скачивается `postgres:17`, в журнале нет
  обращения к `POST /images/create`.
- [ ] 2.3 Прогресс по слоям и отмена: `Task` вокруг скачивания, отмена задачи
  транспорта (не «отмена `URLSession`-задачи»), удаление `.part`, повтор
  переиспользует подтверждённые блобы. Проверка: отмена на середине — в
  `blobs/sha256/` нет новых файлов, повтор докачивает только остаток.
- [ ] 2.4 `App/Sources/Stead/ImageStore.swift`: каталоги (`Store/oci`,
  `Store/volumes`), свободное место, чистка `tmp/` при старте. Проверка: попытка
  скачать при заполненном телефоне даёт текст с числом свободных МБ, а не падение.
- [ ] 2.5 Проверку архитектуры через `/distribution` (`ensureImageRunsOnPhone`,
  `AppModel.swift:2359`) заменить проверкой по уже полученному манифесту. Проверка:
  `grep -rn "distribution/" Sources App` не находит вызовов в пути скачивания.

## 3. Список образов из своих метаданных

- [ ] 3.1 `AppModel.loadCachedImages` / обновление из `refreshEngineState`:
  источник — `Store/index.json`, ответ демона только помечает «есть в Docker».
  Проверка: при остановленном движке список полный, с размером, digest и датой; при
  работающем — те же строки плюс отметка.
- [ ] 3.2 Кнопку «Скачать» не блокировать по состоянию движка, а блокировать только
  при нехватке места с человеческим текстом. Проверка: на устройстве при
  остановленном движке кнопка активна и скачивание идёт.
- [ ] 3.3 Ошибки реестра — по таблице `errors-and-limits` («не найден», «требует
  авторизации», «не отвечает», «реестр ограничил скачивания» при `429`), с кнопкой
  «Повторить». Проверка: четыре сценария руками (`404` по имени, приватный образ,
  отключённая сеть, `429` — на подменённом ответе) дают четыре разных человеческих
  текста.

## 4. Документ архитектуры

- [ ] 4.1 `docs/architecture.md`: четвёртый слой `Store` в схеме и строка в таблице
  «Где что лежит», правило «данные о сущностях — на iPhone, движок — только
  исполнение» (`docs/iphone-side-data.md` §5:250, §7); правка идёт в этом же PR.
  Проверка: `grep -n "Store" docs/architecture.md` находит схему и таблицу.

## 5. Проверка на устройстве

- [ ] 5.1 Скачать образ при остановленном движке, увидеть его в списке после
  перезапуска приложения (без сети к реестру). Проверка: скриншоты в карточке.
- [ ] 5.2 Запустить движок и убедиться, что скачанный образ виден демону после
  этапа 4 — до него фиксируем факт «в docker ещё нет» и не выдаём его за загруженный.
  **Сделано в коде** (`t_969daa28`): импорт при старте Docker и проверка
  `docker image inspect`; на устройстве проверяет владелец.
- [ ] 5.3 Teardown: приложение закрыть, `./scripts/devcheck.py press lock`, телефон
  освободить.

## 6. Импорт в Docker (`t_969daa28`)

- [x] 6.1 `Sources/SteadCore/OCI/ImageImport.swift`: три случая проверки перед
  запуском контейнера (в Docker → запуск, в хранилище → импорт, нигде → скачивание),
  статусы `в хранилище` / `импортирую образ…` / `загружен в Docker` /
  `ошибка импорта`, очередь импорта при старте Docker. Проверка:
  `Tests/SteadCoreTests/ImageImportTests.swift` (19 тестов).
- [x] 6.2 `Sources/SteadCore/OCI/DockerArchive.swift`: docker-archive из
  `Store/oci` потоком, слои без распаковки. Проверка:
  `Tests/SteadCoreTests/DockerArchiveTests.swift` — раскладка архива, манифест-лист,
  потерянный блоб, отказ демона в теле ответа при 200.
- [x] 6.3 `DockerClient.loadImage(fileAt:)` (`POST /images/load`) и
  `hasImage(reference:)` (`GET /images/{name}/json` — `docker image inspect`);
  `DockerTransport.sendFile` для отправки тела с диска. Проверка: те же тесты плюс
  `./scripts/ios.sh build`.
- [x] 6.4 `AppModel`: запуск контейнера импортирует образ из хранилища вместо
  предложения скачать; автоимпорт сразу после скачивания при живом Docker и в
  очереди — при старте; отказ импорта — статус с причиной и «Повторить импорт».
  Проверка: `./scripts/ios.sh build`; на устройстве — владелец.

## 7. Прогресс по байтам с ETA и импорт после скачивания (`t_6d0e7bb4`)

Правило владельца: образы качаем только нашим клиентом на iPhone, потом
импортируем в Docker — `docker pull` не используется вовсе.

- [x] 7.1 `Sources/SteadCore/OCI/TransferMeter.swift`: скорость по скользящему
  окну (5 с) и остаток времени по точному общему объёму из манифеста; пауза в
  сети обнуляет оценку вместо вчерашней цифры. Проверка:
  `Tests/SteadCoreTests/TransferMeterTests.swift` (8 тестов).
- [x] 7.2 `PullProgress.bytesPerSecond`/`secondsRemaining` — едут в снимке
  прогресса; старые `downloads.json` читаются без них (ручной `init(from:)` с
  `decodeIfPresent`). Проверка: те же тесты плюс
  `DownloadBoardTests.testEstimateIsCurrentAndResumeClearsIt`.
- [x] 7.3 Этап `PullProgress.Phase.verifying` («проверка digest») между слоями и
  «скачано»: образ считается скачанным только после проверки, что каждый блоб
  лежит в хранилище. Проверка: `RegistryClientTests.testVerifyingStageComesBeforeDone`.
- [x] 7.4 `RegistryClient.pull` отдаёт скорость и остаток в каждом снимке;
  обновления ограничены пятью в секунду (`ProgressThrottle`), смена фазы
  проходит всегда. Проверка: `testProgressCarriesSpeedAndRemainingTime`,
  `TransferMeterTests.testThrottleKeepsPhaseChangesAndLimitsBytes`.
- [x] 7.5 `AppModel`: путь скачивания один — `runRegistryDownload`; канал
  `engine` и `host.pullImage` удалены. После `скачано` («готов» на 4 с из
  `DownloadBoard.complete`) сразу `importStoredImage` (с продолжением запуска
  сервиса); при выключенном движке импорт остаётся в очереди и ждёт старта
  Docker. Проверка: `./scripts/test.sh` собирает приложение.
- [x] 7.6 Слова этапов — в общей модели статусов ядра (`DownloadStatus`, она же
  у `t_7d63356c`): «получаю манифест…» → «скачивается слой N из M — X из Y МБ»
  → «проверка digest» → «сохранение» → «готов»; пауза — «нет данных от
  registry, ждём». Скорость и остаток добавлены в `facts` («1.4 МБ/с · осталось
  ~5 с»), а не в отдельную третью реализацию. Проверка:
  `DownloadStatusTests.testDigestStageAndTransferEstimate`.
- [x] 7.7 `./scripts/test.sh` — 654 теста, 0 падений; приложение собирается.
- [ ] 7.8 На устройстве: скачать крупный образ, скриншоты на 30/60/120 с,
  скорость и остаток, пауза («нет данных, ждём»), автоматический импорт и
  «готов». Гейт устройства выключен — проверяет владелец.

## 8. Лимит Docker Hub и вход в реестр (`t_0a098f2a`)

- [x] 8.1 `Sources/SteadCore/OCI/RegistryClient.swift`: отказ реестра — на первом
  же ответе. `429` и `{errors:[{code:"TOOMANYREQUESTS"}]}` → `RegistryError.rateLimited(registry:)`
  с точным текстом «Docker Hub: исчерпан лимит анонимных загрузок (100 за 6 часов).
  Войдите в Docker Hub или попробуйте позже.», `401/403` → «Этот образ в закрытом
  реестре — нужны учётные данные.». Повтор — только обрыв связи:
  `RegistryRetryPolicy` (3 попытки, пауза 0,5 с → 1 с). Проверка:
  `Tests/SteadCoreTests/RegistryAuthTests.swift`.
- [x] 8.2 `Sources/SteadCore/OCI/RegistryAuth.swift`: `RegistryCredentials`
  (сервер/логин/токен, маска `••••1f2e`), `RegistryCredentialBook`
  (`docker.io` = `registry-1.docker.io`), `RegistrySecrets.maskBearer` — токен не
  попадает в текст ошибок и журнал. Проверка: тесты `testCredentialsNeverShowToken`,
  `testBearerTokensAreMaskedInLogText`, `testUnexpectedStatusMasksToken`.
- [x] 8.3 Вход в реестр: токен уходит Basic-заголовком в сервис авторизации
  (Docker Hub выдаёт токен вошедшего, лимит выше), Basic-реестры — напрямую.
  `RegistryClient.plan(reference:)` — доступ и объём до слоёв.
- [x] 8.4 Приложение: `RegistryCredentialsKeychain` (Keychain,
  `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`), экран «Настройки → Реестры»
  (`RegistryAccountsView`: docker.io/ghcr.io/quay.io, логин, токен, маска),
  кнопка «Войти в Docker Hub» у отказа загрузки, оценка времени до первых
  байтов. Проверка: `./scripts/test.sh` (671 тест, 0 падений),
  `./scripts/ios.sh build`; устройство — владелец.
