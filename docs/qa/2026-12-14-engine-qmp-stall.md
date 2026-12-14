# QMP и застой гостя: отказ за секунду, готовность по ответу демона

Карточка: `t_23e0fe3e`. Дата: 14.12.2026. Проверка без устройства: правки в
`Sources/SteadCore` (тесты), `App/Sources` (сборка xtool) и в C-шве (замер
скомпилированным стендом на Linux). Прогон на телефоне — за владельцем, шаги
ниже.

Журнал дефекта (запуск #110):

```
01:23:49 docker: 29.10.2
01:29:01 неактивен → пауза → фон
01:29:02 snapshot.save: пропущен — код=engine-not-ready; Docker не готов (booting)
01:30:30 пауза не удалась (QMP-монитор недоступен) — гость продолжает работать
01:30:37 гость: watchdog: BUG: soft lockup - CPU#1 stuck for 81s! [containerd]
01:30:37 гость: watchdog: BUG: soft lockup - CPU#0 stuck for 81s! [containerd]
```

## Что было причиной

| Что | Где | Почему так вышло |
| --- | --- | --- |
| ложный `engine-not-ready` | `App/Sources/Stead/AppModel.swift:3470` (было) — `engineState = .booting; dockerVersion = nil` сразу после QMP `cont` | готовность понижалась **намерением** («вернулись на экран — значит грузимся»), запроса к демону не было. `capturePhase()` (`AppModel.swift:781`) отдавал `.notReady(state:)` для любого не-`.ready`/не-`.paused`, а гейт снимка (`Sources/SteadCore/Engine/SnapshotCapture.swift:81`) превращал это в `engine-not-ready` |
| пауза «не удалась» через 88 с | `App/Sources/QEMUShim/shim.c:451` (было) — `connect()` без предела | соединение к QMP принимает главный поток QEMU; пока он занят, блокирующий `connect()` висит до системного предела macOS (замер на стенде ниже: > 3 с и не вернулся) |
| `soft lockup` CPU#0 и CPU#1 по 81 с | не код приложения | `-accel tcg,thread=single` — оба vCPU в одном потоке хоста, `<smp 2`. Стоит поток (приложение приостановлено системой после неудавшейся паузы) — стоят оба ядра, и ядро гостя честно это печатает. Симптом неудавшейся паузы, а не «тормоза» |
| заглушка «нужен QEMU.xcframework» | `App/Sources/Stead/QEMUEngineHost.swift:23` (было, `HostError.engineMissing`) и `App/Sources/Stead/EngineHosting.swift:165` (было) | текст «чего не хватает в сборке» доезжал до пользователя; сборка при этом выпускалась |

## Что изменено

1. **Готовность — по факту ответа демона.** Новый `Sources/SteadCore/Engine/EngineReadiness.swift`
   (`DaemonReadiness`): понизить состояние до `.booting` можно только после
   пробы, на которую демон не ответил (`allowsBooting == false`, пока
   подтверждение живо). `AppModel.probeDocker()` — единственная проба, она
   пишет и ответ, и отказ. `didReturnToForeground` после `cont` сначала
   спрашивает демон: ответ — остаёмся `.ready` («готовность сохранена»),
   отказ — `.booting` и ожидание. `capturePhase()` при подтверждённой
   когда-либо готовности спрашивает демон живьём; `engine-not-ready` остаётся
   только для «демон не отвечал ни разу».
2. **QMP: предел подключения и одна быстрая повторная попытка.** `shim.c`:
   `qmp_connect` (неблокирующий `connect` + `poll`, `STEAD_QMP_CONNECT_TIMEOUT_MS`
   = 1 с), `qmp_connect_with_retry` (одна повторная попытка через 200 мс), код
   причины `monitor-gone` отделён от `engine-refused` (`SnapshotSaveFailure`
   получил этот код). `tcp_reachable` переведён на тот же предел.
   `BootResume/ParkRetry` — две попытки вместо трёх (одно быстрое
   переподключение), после чего `unload`: остановка с причиной в журнале.
3. **Застой ядра гостя называется дефектом.** Новый `Sources/SteadCore/Engine/GuestStall.swift`
   разбирает `soft lockup`/застой RCU из консоли и даёт строку журнала
   («гость: soft lockup — CPU#1, 81 с, [containerd]; ядро гостя не получало
   процессор»). Пишется один раз на строку: в цикле ожидания демона и на
   неудавшейся паузе.
4. **Заглушек в релизном пути нет.** `HostError.engineMissing` заменён на
   `.engineNotStarted` («Docker не запущен»), заглушка `StubEngineHost` больше
   не говорит про сборку. Новый `scripts/check-engine.sh` вызывается из
   `scripts/ios.sh build` и `ipa`: без
   `App/Frameworks/libqemu-aarch64-softmmu.dylib`, без символов
   `qemu_init`/`qemu_main_loop` и без rom-файлов сборка падает. Тест
   `Tests/SteadCoreTests/ReleaseStubTests.swift` не пускает в `App/Sources`
   строки «не вкомпилирован»/`QEMU.xcframework`/`STEAD_WITH_QEMU`.

## Замеры

**QMP-подключение (стенд на Linux, `gcc` + `shim.c`, слушающий сокет с
заполненной очередью приёма — модель занятого главного потока):**

```
qmp_connect_with_retry: 2.20 с, попыток 1, код=monitor-gone
текст: QMP-монитор не принял подключение за секунду
блокирующий connect: за 3 с не вернулся — это и есть дефект #110
ИТОГ: отказ за секунду с кодом monitor-gone
```

То есть прежний путь (блокирующий `connect`) висел и за 3 с, новый —
отказывает за 2,2 с с названной причиной. На телефоне те же 88 с → секунды.

**Проверка сборки:** `bash scripts/check-engine.sh` на настоящем бандле —
`==> движок на месте: libqemu-aarch64-softmmu.dylib, 180 МБ, qemu_init +
qemu_main_loop, rom-файлы есть`, код 0; на пустом каталоге — отказ с кодом 1.

**Тесты:** `./scripts/test.sh --fast` → `Executed 686 tests, with 0 failures`
(14.12, дерево `feature/t_23e0fe3e-crit-engine-qmp`). Новые наборы:
`EngineReadinessTests` (6), `GuestStallTests` (6), `ReleaseStubTests` (3).

**Сборка приложения:** `./scripts/ios.sh build` → `Build complete! (67.01 secs)`,
`App/xtool/Stead.app` с `libqemu-aarch64-softmmu.dylib` внутри.

## Что осталось проверить на устройстве (владельцу)

1. Запуск → готовность → свернуть/вернуться 5 раз: в журнале нет
   `engine-not-ready` и `booting` после `docker: <версия>`; при возврате —
   строка «возврат: гость снят с паузы, демон ответил — готовность сохранена».
2. Загрузка образа 500+ МБ при работающем движке: `grep "soft lockup"
   Guest/console.log` пуст; если строка появилась — это дефект (карточка это и
   требует), в журнале она теперь есть с ядром, секундами и процессом.
3. Блокировка телефона во время загрузки → разблокировка: пауза встаёт
   (журнал «гость на паузе»), либо честная остановка «пауза не удалась (…), после
   N попыток — Docker выгружен»; «гость продолжает работать» в фоне больше не
   длится минутами.
4. Если `soft lockup` повторится при живой паузе — причина будет в другом:
   `-accel tcg,thread=single` с `-smp 2` (одному потоку хоста достаётся два
   vCPU). Тогда следующий шаг — один vCPU либо MTTCG; это отдельное решение по
   производительности, здесь не менялось.
