# Сторож iOS в фоне: почему приложение убивало себя (0x8BADF00D)

Карточка: `t_885c5c44` (пере-выпуск `t_e144389b`). Дата правки: 13.12.2026.

## Что случилось

13.12 в 00:38:27 приложение запустилось, в 00:40:23 система его убила:

```
exception: SIGKILL, termination.namespace: FRONTBOARD, code 0x8BADF00D
reasons: "scene-update watchdog transgression: ... exhausted real (wall clock)
          time allowance of 10.00 seconds"
         "ProcessVisibility: Background"
         "WatchdogEvent: scene-update"
         "Elapsed total CPU time (seconds): 40.680, 67% CPU"
         "Thermal Level: 9 / Thermal State: serious"
```

Стек сработавшего потока (`dist/crashes/Stead-2026-12-13-004023.ips`, `com.apple.main-thread`):

```
UIKitCore   -[UIApplication _performSnapshotsWithAction:forScene:completion:]
UIKitCore   -[UIApplication _beginSnapshotSessionForScene:withSnapshotBlock:]
QuartzCore  CA::Transaction::commit()
libsystem_trace  _os_log_impl_flatten_and_send → _os_log_impl_stream
libsystem_trace  _os_activity_stream_reflect → _xpc_pipe_mach_msg  (10 c ожидания)
```

## Причина

1. **Снимок сцены делается до `.background`.** UIKit запрашивает снимок окна при
   переходе сцены в фон, и делает это в том же проходе обновления сцены, что и
   смена `scenePhase`. Пауза гостя, повешенная на `.background`, приходит уже
   после начала этого прохода — то есть ровно в тот момент, когда её
   последствия уже не спасают кадр.
2. **В этот момент гость жёг CPU.** QEMU живёт в процессе приложения
   (`dlopen` + `qemu_main_loop` в `QEMUShim`), VCPU под интерпретатором TCI
   занимают все ядра: 40,7 с CPU и `Thermal State: serious` за две минуты.
3. **Снимок встал в системный журнал.** `CA::Transaction::commit()` внутри
   снимка шлёт signpost/os_log в `libsystem_trace`, а тот уходит по XPC в
   демон журналирования. На раскалённом телефоне ответа не было 10 с — сторож
   сцен счёл кадр неотрисованным и убил процесс.

Вывод: пауза гостя — правильный рычаг, но её надо включать **раньше**, на
`.inactive`, а не на `.background`.

## Что уже было сделано до этой карточки

Коммит `5e4bbfe` (13.12 01:17) закрыл вторую половину дефекта — «среда
загружается · 0 с» навсегда и отсутствие честного отказа:

- `BootWatch` (`Sources/SteadCore/Engine/BootWatch.swift`) — жёсткий предел
  900 с плюс признак «гость замолчал в консоли» (600 с); по вердикту экран
  показывает «среда не поднялась», `Views.swift` даёт кнопку «Перезапустить
  движок»;
- `checkDocker` считает секунды и отменяется при уходе в фон, а не висит в
  запросе;
- пауза гостя при уходе в фон (`didEnterBackground`).

## Что добавлено здесь

1. `Sources/SteadCore/Engine/ScenePark.swift` — правило «что делать с гостем на
   каждой фазе сцены», чистая функция:
   - `.inactive` + гость `ready`/`booting` → `pause(unloadIfItFails: false)`;
   - `.background` + ещё не припаркован → `pause(unloadIfItFails: true)`;
   - `.active` + был `paused` → `resume`; был `unloaded` → `restart`;
   - `.preparing` не трогаем: `host.start` ещё ждёт готовности гостя.
2. `SteadApp.swift` — фаза `.inactive` теперь обрабатывается
   (`model.didBecomeInactive()`), гость останавливается до снимка сцены.
3. `AppModel`:
   - `parkGuest(unloadIfPauseFails:)` — один путь на обе фазы; в `.inactive`
     выгрузки нет: заглянуть в Пункт управления не значит потерять контейнеры;
   - `isOnScreen` и проверка после `host.pause()`: если пользователь вернулся,
     пока пауза шла в QMP, она снимается сама — иначе гость остался бы стоять
     при живом экране;
   - кэши контейнеров и образов пишутся на диск отдельной задачей
     (`Task.detached`), а не на главном потоке в окне снимка сцены.

## Доказательства на хосте

- `./scripts/test.sh` — 112 тестов, 0 провалов (было 104 + 8 новых
  `SceneParkTests`).
- Обратный ход: с `.inactive`, возвращающим `none` (то есть без правки), два
  теста `SceneParkTests` падают — `testInactiveParksRunningGuestWithoutUnloading`
  и `testInactiveParksBootingGuest`. С правкой — зелено.
- `./scripts/ios.sh build` — сборка проходит, `App/xtool/Stead.app/Stead`
  пересобран (mtime совпадает с прогоном сборки).

## Что осталось: прогон на устройстве

Экран телефона был заблокирован (Sleep Focus, 04:43), кода разблокировки у
воркера нет — разблокировка, установка и тапы без него невозможны. Для этого
добавлен один пакетный прогон:

```bash
cd ~/Projects/Stead
./scripts/devcheck.py unlock "<код>"
./scripts/qa-background.sh          # PASS/FAIL по всем пунктам приёмки
./scripts/devcheck.py press lock    # teardown
```

Скрипт сам снимает доказательства в `dist/qa/<штамп>-background/` и отвечает за
пять пунктов: тап по вкладке доходит (интерфейс отзывчив), через 30 с в фоне
приложение живо, после возврата среда поднимается либо экран честно отказывает
с кнопкой повтора, `dockerd` отвечает, маршрут `stead-map` — 0 провалов, новых
`.ips` с `0x8BADF00D` нет.
