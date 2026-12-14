# Приложение на iPhone с Linux-хоста

Сборка, установка на устройство и логи без Mac. Всё делает `scripts/ios.sh` —
он же проверяет предпосылки и прячет шум линкера (`libtinfo.so.6: no version
information available`), который иначе забивает вывод сборки.

## Один раз на машине

| Шаг | Команда | Зачем |
|---|---|---|
| xtool | AppImage из `github.com/xtool-org/xtool/releases` в `~/.local/bin` | заменяет Xcode: SwiftPM → .app, подпись, установка |
| Apple ID | `xtool auth login` | сертификат и provisioning profile |
| iOS SDK | `xtool sdk install <Xcode.xip>` | без SDK xtool не соберёт под iOS (~13 ГБ) |
| канал до iPhone | `sudo systemctl start usbmuxd` | по USB устройство видно только через него |
| логи и крэши | `python3 -m venv ~/.local/pymd3 && ~/.local/pymd3/bin/pip install pymobiledevice3` | syslog и crash reports без root |
| пара | `~/.local/pymd3/bin/pymobiledevice3 lockdown pair` | один раз, телефон разблокирован, «Доверять» |
| режим разработчика | Настройки → Конфиденциальность и безопасность → Режим разработчика | без него устройство отказывает сервисам |

Проверка: `./scripts/ios.sh doctor` — печатает по строке на каждый пункт и
перечисляет блокеры.

## Ежедневный цикл

```sh
./scripts/ios.sh deploy     # собрать, подписать, поставить, запустить
./scripts/ios.sh pid        # работает ли и с каким pid
./scripts/ios.sh shot       # снимок экрана телефона в dist/shots/
./scripts/ios.sh logs       # консоль приложения, поток в dist/logs/
./scripts/ios.sh watch      # то же deploy на каждое сохранение исходника
./scripts/ios.sh crashes    # крэш-репорты приложения в dist/crashes/
./scripts/ios.sh ipa        # подписанный .ipa в dist/ (для передачи, не для App Store)
./scripts/ios.sh debug      # lldb через debugserver, из настоящего терминала
```

Две вещи, которые xtool 1.24 делает не так, и скрипт обходит сам:

- установленное приложение называется `XTL-<TEAM>.dev.stead.app`, а не `dev.stead.app`
  из `xtool.yml` — по короткому id его не найти;
- `xtool dev run` на iOS 26/27 печатает «запущено» и выходит с кодом 0, но не
  запускает: его debugserver отвечает `DebugserverClient.Error.unknown`. Поэтому
  после установки скрипт сам поднимает приложение через DVT и проверяет pid.

Выбор устройства и канала: `IOS_UDID=<udid> ./scripts/ios.sh deploy`,
`IOS_TRANSPORT=usb|network|all` (по умолчанию `all`). Список устройств —
`./scripts/ios.sh devices`.

### Установка по Wi-Fi (`deploy-signed.sh`, без кабеля)

Кабель нужен один раз — включить телефону сетевой доступ (телефон разблокирован):

```sh
~/.local/pymd3/bin/pymobiledevice3 lockdown wifi-connections on
```

Дальше ставится как обычно, транспорт выбирается переменной; по умолчанию
(`usb`) поведение не меняется:

```sh
IOS_TRANSPORT=network ./scripts/deploy-signed.sh
# то же вручную: ~/.local/pymd3/bin/pymobiledevice3 apps install --mobdev2 dist/Stead.ipa
```

`--mobdev2` — телефон ищется по bonjour (mDNS, `_apple-mobdev2._tcp`) и
соединяется по TCP, мимо usbmuxd; если поиск не нужен, адрес задаётся прямо:
`--mobdev2-host 172.20.10.1`. `IOS_TRANSPORT=all` — то же, что `usb`:
`xtool install --network` на этом хосте не работает никогда (usbmuxd собран без
avahi, сетевых устройств не видит).

Ограничения:

- хост и телефон в одной подсети (одна сеть); телефон в Wi-Fi, а не в спящем
  режиме — иначе установка падает, повторить;
- подпись живёт 7 дней (бесплатный Apple ID) — по сети, как и по USB, раз в
  неделю переподпись и переустановка;
- Wi-Fi медленнее USB: замерено 405 МиБ за 27 с (34.6 МиБ/с) — для ежедневных
  итераций годится, но канал делится с остальной сетью;
- запуск после установки (`STEAD_LAUNCH=1`) и проверка pid идут через dvt по
  USB: по сети проверен только транспорт установки.

## Отладка: что есть и чего нет

Есть:

- **LLDB и точки останова.** `./scripts/ios.sh debug` поднимает debugserver на
  телефоне и отдаёт управление lldb: `breakpoint set -n`, `bt`, `po`. Нужен
  настоящий терминал (помощник pymobiledevice3 дёргает ioctl у stdout) и один
  раз `~/.local/pymd3/bin/pymobiledevice3 developer fetch-symbols download` —
  без символов первый attach читает системные библиотеки из памяти телефона и
  висит минутами. `lldb` берётся из пакетов Fedora, распакованных в
  `~/.local/lldb22` (тот, что в Swift-тулчейне, требует libedit.so.2 и
  libpython3.12 из Ubuntu и не стартует).
- консоль устройства через `syslog live -pn SteadApp` (`-m` / `-v` — фильтры,
  `-o` — файл). Показывает только то, что приложение само пишет: пустой экран в
  потоке — не поломка, а отсутствие `Logger`/`NSLog` в коде;
- крэш-репорты `.ips` (JSON с текстовым заголовком) — `./scripts/ios.sh crashes`;
- снимок экрана и pid — `shot` и `pid`: быстрее, чем логи, отвечают на вопрос
  «оно вообще живо и что показывает»;
- debug-сборка (`-c debug`): без оптимизаций, с assertions.

Чего нет: Xcode-отладчика с UI, Instruments и симулятора. Всё остальное — через
lldb в терминале, который не умеет разворачивать Swift-значения так же красиво,
как Xcode.

## Ограничения

- Боту к телефону можно, только если владелец разрешил: режим
  `~/.hermes/stead-device-mode` (`off` по умолчанию, `allow`, `auto` — ночью) и отказ
  с кодом 2 во всех точках входа. Подробно — `docs/device-mode.md`, решение —
  `docs/decisions/0013-device-mode-flag.md`.
- Бесплатный Apple ID: подпись живёт 7 дней, потом `deploy` ставит заново.
- Сборка через `xtool` — обход обычного пути Apple: SDK-лицензия подразумевает
  железо Apple. Для App Store всё равно нужен macOS-раннер CI
  (`.github/workflows/release.yml`), здесь — только итерации на своём телефоне.
- Ресурсы из `App/xtool.yml` должны существовать: отсутствующий файл роняет
  сборку на шаге `Planning...` с `NSCocoaErrorDomain Code=260`, называя один
  путь. `doctor` проверяет список заранее, генерирует артефакты
  `scripts/prepare-guest.sh`.
