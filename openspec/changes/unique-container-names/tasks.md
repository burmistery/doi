# Tasks

## 1. Резолвер принадлежности и выдача имён в SteadCore

- [x] 1.1 Добавить `Sources/SteadCore/Catalog/ContainerOwnership.swift` с функцией `resolve(services:containers:bindings:)`, возвращающей карты `containerID → serviceID` и `serviceID → containerID`; приоритет владения — запись о запуске, метка `stead.service`, точное имя, историческое `stead-<id>`, затем образ только для контейнеров без метки и только если сервис ещё не получил контейнер. Проверка: `./scripts/test.sh` зелёный, новый тест `ContainerOwnershipTests` покрывает каждый шаг приоритета.
- [x] 1.2 Добавить в тот же файл `ContainerName.unique(_:taken:)` — `base`, `base-2`, `base-3` с обрезкой базы под лимит 63 символа из `ServiceDraft.isValidName`. Проверка: тест на свободную базу, на занятую, на базу из 63 символов возвращает имя, проходящее `ServiceDraft.isValidName`.
- [x] 1.3 Добавить `Tests/SteadCoreTests/ServiceIdentityTests.swift`: два сервиса с одним образом и разными именами получают два разных контейнера; метка важнее имени; контейнер без метки достаётся ровно одному из двух сервисов с тем же образом; имя в `bindings` важнее метки. Проверка: `./scripts/test.sh` показывает рост числа тестов и 0 падений.

## 2. AppModel показывает свой контейнер у каждого сервиса

- [x] 2.1 Пересчитывать карту владения в `refreshEngineState` (`AppModel.swift:685`) и хранить `ownersByService`; перевести `cards` (`:373`), `containerID(for:)` (`:675`), `isRunning(serviceID:)` (`:655`), `stopService` (`:1164`), `resetData` (`:1303`) и `deleteCustomService` на карту; удалить `matches` (`:664`). Проверка: `rg -n "matches\(" App/Sources` не находит ничего, `./scripts/build-ios.sh` собирает приложение без ошибок.
- [ ] 2.2 Перевести `removeContainersWithoutService` (`AppModel.swift:478`) на ту же карту: контейнер удаляется только если резолвер не отдал его ни одному сервису. Проверка: тест из 1.3 плюс ручная проверка на госте с немаркированным контейнером прошлой сборки — сервис показывает его как свой, и кнопка «убрать контейнеры без сервиса» его не трогает.

## 3. Запуск и клонирование: уникальные имена, чужие контейнеры не трогаем

- [x] 3.1 Убрать из `QEMUEngineHost.startService` (`QEMUEngineHost.swift:194`) поиск и удаление контейнера по `displayName`; принимать `replaceContainerID: String?` и перед удалением проверять метку `stead.service == serviceID`. Проверка: `./scripts/build-ios.sh` собирает; в коде нет остановки/удаления контейнера, найденного по имени.
- [ ] 3.2 В `startService` (`AppModel.swift:771`) выбирать имя через `ContainerName.unique`, считая занятыми имена других сервисов и живых контейнеров других владельцев (свежий `host.containers()`, как в `freeHostPort`), и передавать `replaceContainerID` только для своего контейнера с тем же именем. Проверка: ручной сценарий на iPhone — два сервиса с одним образом запускаются одновременно, оба контейнера живы, у каждого своё имя в `docker ps`.
- [ ] 3.3 Перевести `cloneService` (`AppModel.swift:1218`) на `ContainerName.unique`: база — `containerName` или слаг заголовка, кандидаты `<база>-copy`, `<база>-2`, …, занятыми считаются имена сервисов и имена контейнеров в госте. Проверка: тест в `ServiceIdentityTests` на три клона подряд даёт три разных имени; вручную — копия копии получает третье имя и запускается, не задевая первые два.

## 4. Форма сервиса отклоняет занятое имя

- [x] 4.1 Добавить проверку занятости имени в `addCustomService` и `updateCustomService` (`AppModel.swift:1202`, `:1322`): занятое имя другого сервиса → `ServiceDraftError.nameTaken` с названием занявшего сервиса; при правке собственное имя не считается занятым. Проверка: тест в `ServiceIdentityTests` на занятое/своё имя, `./scripts/test.sh` зелёный.
- [ ] 4.2 Показать текст ошибки под полем «Имя контейнера» в `AddServiceView` (`AddServiceView.swift:92`) и проверить, что при правке без смены имени сохранение проходит. Проверка: вручную на iPhone — второе имя того же контейнера даёт ошибку с именем занявшего сервиса, сохранение не происходит; правка с прежним именем сохраняется.

> Пункты 4.1 и 4.2 заменены поправкой t_701d088c: занятость пользовательского
> имени больше не ошибка, а предупреждение под полем. Закрыто в разделе 6.

## 5. Интеграционная проверка

- [x] 5.1 Прогнать `./scripts/test.sh` и `./scripts/build-ios.sh`, убедиться, что тесты и сборка зелёные. Проверка: вывод команд без падений.
- [ ] 5.2 Проверить на устройстве исходный сценарий: клонировать сервис, запустить обе копии, остановить одну, удалить одну — вторая продолжает работать и показывает своё имя. Проверка: `docker ps` в госте и карточки в приложении совпадают по именам и состояниям.

## 6. Поправка t_701d088c: два имени, четыре знака, меню по id

- [x] 6.1 Одно правило короткого id — `Sources/SteadCore/Catalog/ShortID.swift`: четыре hex-знака, при коллизии 5, 6 … 8; на него переведены создание (`CatalogService.resolvedName`, `ContainerName.dockerName`), клон (`CloneName`) и копия из группы. Проверка: `ContainerNamingTests` — `testShortIDIsFourCharacters`, `testDockerNameStartsWithFourCharacters`, `testFiftyCreationsGetUniqueNamesWithoutDuplicates`, `testCollisionExtendsTokenInsteadOfNumbering`.
- [x] 6.2 Два поля в `CatalogService`: `displayName` (правится) и `dockerName` (выдаётся один раз); `migrated()` переводит старые записи `custom-services.json`, `CustomServiceStore.load` его вызывает. Проверка: `testOldRecordMigratesToTwoNames`, `testOldRecordWithoutNameGetsFourCharacterDockerName`, `testMigratedRecordSurvivesWriteAndRead`.
- [x] 6.3 Переименование меняет только `displayName`: `AppModel.renameService` без движка, сохраняет через `CustomServiceStore`; совпадение — `ContainerName.duplicateWarning`, не отказ. Проверка: `testRenameChangesOnlyDisplayName`, `testRenameKeepsDockerNameForAnyReadableName`, `testTwoContainersMayShareDisplayName`.
- [x] 6.4 Экраны переведены на `resolvedDisplayName`: карточки (`ServiceCard.title/name`), «Данные» (`volumeInventory`), журнал (`logLabel` — `memos [memos-a3f1]`); docker-имя — в «Подробностях» строкой «в docker: …». Проверка: `testLogLabelShowsBothNamesWhenTheyDiffer`, `./scripts/ios.sh build`.
- [x] 6.5 Действия карточки берут id в момент нажатия (`Views.swift`, `cardID`), список — `CardOrdering.sorted` с полным сравнением и `unique` по id. Проверка: `testEqualNamesAreOrderedByIdNotByChance`, `testDuplicateIDsAreDropped`.
- [ ] 6.6 Проверка на устройстве: создать контейнер — в имени 4 знака; переименовать `memos` при выключенном Docker и после перезапуска приложения; зажать `excalidraw` → «Настройки» открывают `excalidraw`. Проверка: делает владелец.


## 7. Поправка t_689beded: меню, свайпы и мультивыбор — по id, а не по позиции

- [x] 7.1 Действие берёт карточку по id **в момент нажатия**: правило в ядре — `Sources/SteadCore/Catalog/CardSelection.swift` (`resolve`), на экране — `Views.cardView` → `liveCard(cardID)`; удаление, «Сбросить данные» и удаление контейнера без сервиса не открываются вовсе, если карточки уже нет (к соседу действие не переезжает). Проверка: `CardSelectionTests` — `testActionHitsPressedCardAfterMiddleRemoval`, `testActionHitsPressedCardAfterResort`, `testActionIsSkippedWhenPressedCardDisappeared`, `testActionDoesNotFallBackToPosition`, `testResolvePrefersIDOverEqualName`.
- [x] 7.2 Мультивыбор хранит id: `CardSelection.selected` (`selectedCards`), после удаления соседа отметки остаются на своих контейнерах. Проверка: `testSelectionFollowsIDsWhenListChanges`, `testSelectionAfterRemovingSelectedCardIsEmpty`, `testSelectionKeepsListOrder`.
- [x] 7.3 Списки карточек — `ForEach` по `Identifiable` (`ServiceCard.id` = id сервиса или id контейнера), без `indices`/`enumerated` в действиях; свайпов у карточки нет (удаление — пункт меню), поэтому переводить нечего. Проверка: `grep -n 'indices\|enumerated' App/Sources/Stead/Views.swift` — остались только строки журналов.
- [ ] 7.4 Проверка на устройстве: зажать `excalidraw` → «Настройки» открывают `excalidraw` (на 10 разных блоках); пересортировать список и сразу зажать элемент — меню соответствует нажатому. Проверка: делает владелец.


## Workflow follow-up

- Архивировать изменение после проверки и слить дельты в `openspec/specs/`.
