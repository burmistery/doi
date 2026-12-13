# Сброс «распакованного» и диск данных: что изменено и чем проверено

Дата: 13.12.2026. Карточка `t_6d0acdcb`. Основание: разбор потери данных
`docs/qa/2026-12-13-data-loss.md` (карточка `t_e453d24f`).

## Дефект

1. `AppModel.resetGuest()` (кнопка «Удалить распакованное», Настройки →
   Диагностика → Состояние и логи → Состояние → Подробнее) удалял каталог
   `Library/Application Support/Guest/` целиком, `removeItem(at: directory)`.
   Вместе с `guest.img` уходил `docker-data.img` — 64 ГиБ контейнеров, образов и
   томов владельца.
2. `GuestImage.dataDiskURL()` при `allocatedSize == 0` (файл есть, занятых
   блоков нет — сбой чтения `stat`) считал диск отсутствующим, **удалял** его и
   разворачивал шаблон заново. То есть даже без кнопки один неудачный замер
   `stat` стоил бы всего содержимого.

13.12.2026 в 11:00–11:06 сработало первое: каталог удалён, диск данных
пересоздан (9 МиБ вместо ~151 МиБ), dockerd поднялся пустым.

## Что сделано

Логика вынесена в `Sources/SteadCore/Engine/GuestDisk.swift` — там её видит
`Tests/SteadCoreTests`, а `AppModel` и `GuestImage` только вызывают.

- `GuestDisk.unpackedNames` — `guest.img`, `guest.img.part`, `image.stamp`.
  Диска данных в списке нет; дополнительно он отфильтрован по
  `protectedNames`, то есть защищён по имени, а не по аккуратности вызывающего.
- `GuestDisk.resetUnpacked(in:)` снимает только эти файлы и **никогда** не
  удаляет каталог.
- `GuestDisk.classify(logicalSize:allocatedSize:)`:
  `≥1 блок` → `.ready`; `0 байт и 0 блоков` → `.empty` (файл заполняется на
  месте, без удаления); `>0 байт и 0 блоков` → `.unreadable` — сбой чтения.
- `GuestImage.dataDiskURL()`: `.ready` → вернуть файл; `.unreadable` → ошибка
  `dataDiskUnreadable`, файл не тронут; `.missing`/`.empty` → развернуть шаблон,
  причём существующий пустой файл заполняется поверх (`createFile` только когда
  файла нет). Удаления существующего диска в функции больше нет.
- Экран диагностики: у кнопки подпись «Удалит системный образ среды (guest.img) —
  распакуется заново. Контейнеры, образы и тома останутся.», подтверждение в
  `confirmationDialog` с тем же содержанием, футер секции — «Останется:
  docker-data.img (контейнеры, образы, тома), журналы запусков, настройки.»
  Кнопка «Собрать заново» (`runDiagnostics`) не менялась.

Коммит: `03a3f65`.

## Доказательства на хосте

`./scripts/test.sh` — 164 теста, 0 падений, из них 9 новых в
`Tests/SteadCoreTests/GuestDiskTests.swift`:

| тест | что доказывает |
| --- | --- |
| `testResetKeepsDataDiskAndDropsOnlyUnpacked` | после сброса `docker-data.img` на месте и его содержимое не изменилось; `guest.img` и `image.stamp` сняты |
| `testProtectedNameNeverRemoved` | диск данных не попадает в список снимаемого |
| `testExistingFileWithoutBlocksIsReadFailureNotEmpty` | файл 64 ГиБ логически, 0 блоков → `.unreadable`, файл на месте, размер тот же |
| `testAllocatedFileIsReady` / `testMissingFileIsMissing` / `testZeroLengthFileIsEmptyAndRefillable` | остальные ветки |
| `testUnreadableMessagePromisesNoChanges` | текст ошибки говорит «файл не тронут» |

Обратный тест (правка снята: `resetUnpacked` → `removeItem(at: directory)`,
`classify` → «0 блоков = файла нет»): 8 падений из 9, в том числе оба
приёмочных теста —

```
testResetKeepsDataDiskAndDropsOnlyUnpacked : XCTAssertTrue failed - docker-data.img остаётся
testExistingFileWithoutBlocksIsReadFailureNotEmpty : ("missing") is not equal to ("unreadable")
```

Правка возвращена, прогон снова зелёный.

`./scripts/ios.sh build` — 0 ошибок (`grep -c 'error:'` = 0), бинарник
`App/xtool/Stead.app/Stead` пересобран после последней правки.

## Прогон на устройстве

| шаг | результат |
| --- | --- |
| установка сборки `03a3f65` (`STEAD_LAUNCH=1 ./scripts/deploy-signed.sh`) | `Successfully installed!`, `живёт, pid 4235` |
| состояние диска данных до нажатия (AFC `stat`) | `docker-data.img` birthtime **2026-12-13 11:07:32.674960**, `st_blocks` 29248; `guest.img` birthtime 11:07:30 |
| содержимое до нажатия (Docker API гостя) | 3 контейнера `nginx-*`, том `data`; в `console.log` 12:02 видны также `it-tools`. Четвёртая карточка `nginx-e190ed` в UI была из кэша: в хранилище её нет |
| кнопка на экране | `Удалить распакованное, Удалит системный образ среды (guest.img) — распакуется заново. Контейнеры, образы и тома останутся., Button`, футер: `Останется: docker-data.img (контейнеры, образы, тома), журналы запусков, настройки.` |
| нажатие + подтверждение | диалог «Удалить распакованное?» → destructive-кнопка; после — `Распаковка среды, сброшена` |
| `docker-data.img` сразу после нажатия | birthtime **11:07:32.674960 — тот же**, `st_blocks` 29248; каталог среды: `docker-data.img` и больше ничего (guest.img и image.stamp сняты) |
| `docker-data.img` после перезапуска приложения | birthtime **тот же**, `st_blocks` 31776 (пишет dockerd) |
| `guest.img` после перезапуска | развернут из бандла заново: 2 147 483 648 байт, birthtime **12:18:19**, `image.stamp` 12:18 |
| среда после перезапуска | поднялась за 60 с, `/version` отвечает, API 29.10.2 |
| содержимое после | **3 контейнера** (`nginx-9a32ec`, `nginx-c4b4c3`, `nginx-3768e6`), том `data`; в `docker-api.log` ни одного `DELETE` после 11:40:26 — сброс ничего не удалил |

Снимки: `dist/qa/2026-12-13-reset/` (`s-expanded.png` — кнопка с подписью,
`s-dialog.png` — подтверждение, `s-after.png` — экран после сброса).

### Замечание вне этой карточки

`GET /images/json` после прогона отдаёт пустой список, хотя контейнеры
ссылаются на образ `sha256:15306c4d…`. Это не следствие сброса: диск данных не
пересоздан (birthtime тот же), запросов `DELETE` после 11:40:26 в журнале нет, а
в `console.log` ещё в 12:02 (до нажатия) есть `failed to calculate snapshot usage
of image` и `failed to resolve container image`. Похоже на остаток от потери
данных 13.12 и последующих прогонов — проверять отдельно.


## Границы

- Формат бандла и `scripts/prepare-guest.sh` не менялись.
- Данные, потерянные 13.12.2026, не восстанавливаются: копий нет.
