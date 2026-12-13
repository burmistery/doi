# Режим устройства: когда боту можно к iPhone

Телефон один и он не наш: днём он у владельца, и любое касание — снимок экрана, тап,
дерево доступности — видно у него на экране. Договорённость «днём не трогаем» не
работает: её соблюдение зависит от аккуратности воркера. Поэтому доступ решает файл,
а не обещание.

## Один файл — один режим

`~/.hermes/stead-device-mode`, одна строка:

| значение | что значит |
|---|---|
| `off` | к устройству нельзя **ничего**; так же считается, если файла нет |
| `allow` | владелец разрешил (ночной прогон, просьба) |
| `auto` | разрешено только ночью: с 23:00 до 08:00 локального времени |

```bash
echo allow > ~/.hermes/stead-device-mode   # включить
echo off   > ~/.hermes/stead-device-mode   # выключить
rm ~/.hermes/stead-device-mode             # тоже выключить (по умолчанию off)
python3 scripts/device_gate.py status      # посмотреть, ничего не трогая
```

Непонятное значение в файле (опечатка, лишний перевод строки, `yes`) — это `off`, а не
«наверное, разрешили».

## Что происходит при отказе

Код выхода `2` и в stderr две строки — первая с подсказкой, как включить, вторая та же,
что была в прежнем гейте (её ищут глазами):

```
Устройство отключено (режим off). Включить: echo allow > ~/.hermes/stead-device-mode
к телефону сейчас нельзя: днём устройство у владельца, боты к нему не подходят.
```

Каждый отказ пишется в журнал `~/.hermes/logs/device-refusals.log`:

```
2026-12-13T19:07:45+03:00 gate=mode-file mode=off raw='off' env=unset file=/home/u/.hermes/stead-device-mode script=scripts/devcheck.py args=shot task=t_e59da55d ppid=1757579
```

`gate` — какой механизм проверялся (сейчас он один, `mode-file`), `mode` и `raw` — что
гейт понял и что было записано в файле в этот момент, `env` — была ли ручная переменная,
`script` — какая точка входа, `args` — с чем её позвали, `task` — карточка
(`$HERMES_KANBAN_TASK`), `ppid` — кто родитель. По журналу видно и кто стучался, и почему
`allow` не сработал (например, `raw='alow'` — опечатка, или `mode=auto` днём), не поднимая
телефон.

## Что закрыто и что разрешено всегда

Запрет стоит в начале каждого входа, который может дойти до устройства:

| вход | при `off` |
|---|---|
| `scripts/devcheck.py` — все подкоманды (`unlock`, `tap`, `a11y`, `shot`, `log`, `launch`, `press`, `key`, `kill`, `backup`, …) | отказ |
| `scripts/a11y-state.py`, `scripts/guest-snapshot.py` | отказ |
| `scripts/qa-walk.py` (кроме `demo`), `scripts/qa-background.sh` | отказ |
| `scripts/keep-awake.sh`, `scripts/session-preflight.sh` | отказ |
| `scripts/ios.sh` — `install`, `launch`, `deploy`, `logs`, `shot`, `pid`, `doctor`, `watch`, `uninstall` | отказ |
| `scripts/deploy-signed.sh`, `scripts/logs-env-check.sh` | отказ |
| `scripts/watchdog.sh` (без `--no-device`) | отказ |
| `scripts/measure/{boot-ui,coldstart,guestboot}.py`, `measure/{background20,pause-resume}.sh` | отказ |

Разрешено всегда, потому что устройства не касается:

- `./scripts/ios.sh build` и `./scripts/ios.sh ipa` — сборка на хосте;
- `./scripts/test.sh` — тесты, включая тесты режима;
- `./scripts/qa-walk.py demo` — пример маршрута печатается, телефон не нужен;
- `./scripts/watchdog.sh --no-device` — работа по доске;
- `python3 scripts/device_gate.py status`.

Единственная дверь — `scripts/device_gate.py`: `require_device_ok()` для python-скриптов
и `device_gate.py require <скрипт> <аргументы>` для шелла. Новый скрипт, который берёт
телефон, начинается с этой строки, а не со своего `subprocess.run`.
При `allow` гейт ставит `STEAD_DEVICE_OK=1` — эту переменную читают вторичные проверки
в скриптах и дочерние процессы.

Прямой вызов общего бинаря `~/.local/pymd3/bin/pymobiledevice3` тоже проходит через этот
гейт: там лежит обёртка `scripts/pymobiledevice3-shim.sh`, которая ничего не решает сама,
а зовёт `device_gate.py`. Ставится и обновляется одной командой:

```bash
./scripts/install-device-gate.sh          # гейт в ~/.local/lib/stead + обёртка в ~/.local/pymd3/bin
./scripts/install-device-gate.sh --check  # сверить установленное с репозиторием
```

## Второй, ручной вход: переменная

`STEAD_DEVICE_OK=1 <команда>` разрешает **один вызов**, не меняя режим, — это ручное
разрешение человека, когда файл трогать нельзя (чужой прогон, разовая проверка):

```bash
STEAD_DEVICE_OK=1 ./scripts/devcheck.py shot
```

Обратной силы у переменной нет: её отсутствие режим `allow` не ломает (проверено в
`scripts/test-device-mode.sh`), и в сообщении об отказе про неё не пишут — человеку
называют один способ, файл.

## Чего режим не отменяет

`STEAD_ALLOW_RAW_HID=1` не значит ничего: это не разрешение, а флаг для HID.
Прямые вызовы `~/.local/bin/xtool` и `~/.local/bin/ios` из шелла мимо скриптов
репозитория гейтом не покрыты: это инструменты машины. Правило для воркера простое:
к телефону — только через `scripts/` (или обёртку `~/.local/pymd3/bin/pymobiledevice3`,
которая гейт проходит).

## Проверка

```bash
./scripts/test-device-mode.sh      # 48 проверок без телефона: отказы, журнал, allow, auto, обёртка, сборка
./scripts/test.sh                  # то же плюс тесты Swift
```

Тесты режима идут и на машине без `pymobiledevice3`: они проверяют отказ, а не связь.
Отдельная проверка в них — что решение о доступе принимает только `device_gate.py`:
своих `STEAD_DEVICE_OK` в других скриптах быть не должно.

## Где это записано как решение

`docs/decisions/0012-device-mode-flag.md` — почему флаг, а не договорённость, и что из
этого следует.
