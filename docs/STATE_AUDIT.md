# Ревизия репозитория Stead: 12.12.2026

Первый шаг цикла: ревизия → чистка → аудит спек → тест на телефоне → дизайн →
доработка → повторный тест → CI. Здесь только то, что получено командами на этой
машине и на этом телефоне. Команда и её вывод — рядом с каждой цифрой; там, где
вывода нет, стоит «не проверялось».

Репозиторий: `~/Projects/Stead`, ветка `main`, коммит до начала работы `b719fe8`.

---

## 1. Git-состояние и что почищено

### Как было

| что | факт |
|---|---|
| ветки | одна: `main` (впереди `origin/main` на 79 коммитов, `git branch -vv`) |
| stash | пусто (`git stash list` — ни строки) |
| незакоммиченное | 14 изменённых файлов, 1167 вставок / 265 удалений (`git diff --stat`) |
| не в git | 19 путей: 4 новых файла приложения, 3 новых файла ядра, 3 файла тестов, `docs/qa/`, `docs/scenarios.md`, 6 изменений OpenSpec, `scripts/devcheck.py` |
| `.git` | **126 МБ** при 8,4 МБ содержимого (`du -sh .git`, сумма блобов истории) |

Незакоммиченное — это не мусор, а готовая работа по трём изменениям
(`unique-container-names`, `container-groups`,
`in-app-browser-and-background-status`) плюс `devcheck.py` из
`add-device-automation`. Она собрана, проходит тесты и уже стоит на телефоне,
поэтому вошла в историю отдельными коммитами, а не была удалена.

### Мусор в истории

`git fsck --lost-found` нашёл висячий коммит `5215c5c` — версию коммита
`9b0a686` до правки. В нём лежали артефакты сборки, попавшие в git по ошибке:

```
100644 blob b74b624… 117086258  App/xtool/DoIApp.app/guest.img.zlib
100755 blob 2591aa8…  11076096  App/xtool/DoIApp.app/vmlinuz
100755 blob f730043…   1347584  App/xtool/DoIApp.app/DoIApp
```

Дерево этого коммита отличается от `9b0a686` только этими файлами
(`git diff --stat 5215c5c 9b0a686`), то есть ничего уникального в нём нет.

```
git reflog expire --expire-unreachable=now --all
git gc --prune=now
du -sh .git   → 126M было, 1,1M стало
git fsck      → пусто
```

Сейчас в дереве самый крупный файл — `App/Sources/Stead/AppModel.swift` (96 КБ),
бинарников нет. В достижимой истории остался один артефакт —
`App/xtool/DoIApp.app/DoIApp` (1,2 МБ) в старом коммите; переписывать историю
ради 1,2 МБ не стал.

### `.gitignore`

Не хватало того, что перечислено в задаче. Добавлено (коммит `5764111`):
`*~`, `*.bak`, `*.orig`, `*.rej`, `*.log`, `.idea/`, `.vscode/`, `*.xcuserstate`,
`*.ipa`, `*.dSYM/`, `*.xcresult/`, `.directory`. Заодно из репозитория убран
`.directory` — файл иконки каталога из менеджера KDE, к проекту не относится.

### Коммиты этой ревизии

| # | коммит | что внутри |
|---|---|---|
| 1 | `5764111` | `.gitignore` + удалён `.directory` |
| 2 | `b2eb313` | ядро: принадлежность контейнера сервису и уникальные имена + `ServiceIdentityTests` |
| 3 | `4884a04` | ядро: группы сервисов (модель, цвета, состав) + `ServiceGroupTests` |
| 4 | `4501140` | ядро: адреса сервиса (loopback / внешний) + `ServiceAddressTests` |
| 5 | `e90dd38` | fix: `Content-Type` в `POST /volumes/create` + тест |
| 6 | `e4970f8` | приложение: группы, встроенный браузер, фон, свои контейнеры |
| 7 | `ecdb06b` | установка без запуска + `scripts/devcheck.py` |
| 8 | `71a1039` | шесть изменений OpenSpec |
| 9 | `edeb53e` | документация: `state.md`, `architecture.md`, `scenarios.md`, `docs/qa/` |

Оговорка по пункту 6: `AppModel.swift` и `Views.swift` несут правки трёх
изменений сразу, и разделить их можно только правкой отдельных хунков — это
ровно та операция, где ломается поведение. Поэтому приложение идёт одним
коммитом с перечислением всех трёх изменений в сообщении.

После чистки: `git status --short` — пусто.

### Мусор, который остался (не в git)

`dist/` — 500 МБ артефактов, всё под `.gitignore`. Из них два старых ipa от
прежнего имени продукта: `dist/DoIApp.ipa` (127 МБ, 11 дек 22:35) и
`dist/DoIApp-rc.ipa` (160 МБ, 11 дек 23:55). Не удалял: это чужой прогон, а
места они занимают только на диске. Решение — за владельцем.

Файлов вида `tmp*`, `fix*`, `run_*.py`, `*.bak`, `*.orig`, `*.rej`, `*~` в дереве
нет вообще (`find` по этим шаблонам не дал ничего, кроме `dist/*.ipa`).
`scripts/test.sh` — не мусор: его вызывает `scripts/ios.sh` и он входит в цикл
сборки. `IDEA.md` (36 байт, одна строка «Запуск Docker на IOS/iPadOS») —
исходная заметка, перекрытая `README.md`; кандидат на удаление, но это документ,
а не мусор, поэтому оставлен.

---

## 2. Костыли и код-запах

`TODO` / `FIXME` / `HACK` / `XXX` / `WORKAROUND` / «костыль» в дереве **нет ни
одного**:

```
git grep -InE "TODO|FIXME|HACK|XXX|WORKAROUND|костыл" -- .   → 0 строк
```

Захардкоженных IP-адресов нет (`git grep` по IPv4 даёт только `127.0.0.1` и
`0.0.0.0` в комментариях и умолчаниях). Ниже — то, что действительно нашлось.

| файл:строка | что не так | риск | предложение |
|---|---|---|---|
| `App/Sources/Stead/DockerLog.swift:34` | в `docker-api.log` пишется тело `POST /containers/create` (до 400 символов) | **высокий**: тело содержит `Env`, то есть `POSTGRES_PASSWORD=…` попадёт в файл на телефоне, в syslog и на экран «Диагностика». Подтверждено: в журнале с устройства 114 строк `POST /containers/create` с телом, в 77 из них поле `Env` | вырезать из тела значения `Env` перед записью (оставлять только имена переменных) |
| `App/Sources/Stead/DockerLog.swift:40` | в журнал пишутся первые 800 байт ответа демона | средний: ответы `POST /secrets/*`, `/auth` и тел ошибок с токенами | те же правила: не писать тела ответов на пути с учётными данными |
| `App/Sources/Stead/DockerLog.swift:83` | `logger.notice("\(line, privacy: .public)")` + `NSLog` | средний: то же тело уходит в системный журнал без ограничений | `privacy: .private` для тела, `.public` только для метода и пути |
| `App/Sources/Stead/Views.swift:1782` | `if let url = running.url` — `url` не используется; единственное предупреждение сборки (`warning: value 'url' was defined but never used`) | низкий, но читается как «открыть в Safari этот адрес», а адрес берётся из другого места | проверять `running.url != nil` без привязки |
| `App/Sources/Stead/AppModel.swift:139`, `App/Sources/Stead/QEMUEngineHost.swift:37` | `private let dockerPort = 23750` объявлено дважды | низкий: смена порта в одном месте тихо разводит приложение и движок | одна константа в `SteadCore` |
| `App/Sources/Stead/Views.swift:209`, `:1155`, `:1418` | интервал опроса `Task.sleep(for: .seconds(15))` продублирован трижды | низкий: три разных экрана опрашивают демон вразнобой | общая константа или один опрос в `AppModel` |
| `App/Sources/Stead/AppModel.swift:109` (8 с), `:171` (5 с), `App/Sources/Stead/QEMUEngineHost.swift:237` (3 с), `:293` (2 с), `AppModel.swift:1433` (2 с) | фиксированные ожидания под TCI вместо ожидания события | средний: на медленном устройстве шаг считается завершённым раньше, чем демон ответил | ждать ответа демона или состояния контейнера, числа оставить только как таймаут |
| `App/Sources/Stead/AddServiceView.swift:328` | `Task.sleep(for: .milliseconds(400))` для подсказки о порте | низкий: подсказка не успевает на тормозах | debounce на изменение ввода вместо задержки |
| `App/xtool.yml:3`, `project.yml:39`, `scripts/deploy-signed.sh:15`, `scripts/devcheck.py:41` | имя пакета задано в четырёх местах: `dev.stead.app`, `dev.stead.app`, `XTL-GNWR3RGYB2.dev.stead.app`, `XTL-GNWR3RGYB2.dev.stead.app` | низкий: переименование продукта правит четыре файла, а забытое место молча ищет не тот бандл | один файл-источник, остальные читают его |
| `README.md:10`, `docs/architecture.md:3` | ссылаются на `openspec/changes/add-ios-container-runtime/`, а изменение съехало в `openspec/changes/archive/2026-12-12-add-ios-container-runtime/` | низкий: читатель идёт по несуществующему пути | поправить путь на `openspec/changes/archive/2026-12-12-…` |
| `docs/architecture.md:7`, `:59` | в схеме и таблице указан каталог `Sources/SteadApp/`, которого нет; экраны лежат в `App/Sources/Stead/` | низкий: таблица «где что лежит» врёт первому, кто по ней пойдёт | заменить на `App/Sources/Stead/` |
| `IDEA.md` (корень) | одна строка про идею продукта, перекрыта `README.md` | нет | удалить или перенести в `docs/` |

Мёртвых веток и закомментированных блоков кода не нашёл: удалённых строк без
замены 265, и это в основном заменённый текст интерфейса, а не закомментированный
код. Фиче-флагов и `if true` нет.

---

## 3. Секреты

Проверка по дереву, по истории и по файлам-кандидатам:

| проверка | результат |
|---|---|
| файлы-кандидаты (`keystore`, `*.p12`, `*.p8`, `*.mobileprovision`, `google-services.json`, `.env`, `*.pem`, `id_rsa`, `*.jks`) | **не найдено** — `git ls-files` не даёт ни одного |
| приватные ключи и токены в истории (`BEGIN … PRIVATE KEY`, `ghp_`, `gho_`, `sk-`, `AKIA`) | **не найдено** — `git grep` по всем 120 коммитам пуст |
| пароли в коде (`password = "…"`, `api_key: "…"`, `token = "…"`) | **не найдено**; единственное совпадение — тестовая строка `POSTGRES_PASSWORD: secret` в `Tests/SteadCoreTests/ComposeTests.swift:14`, это фикстура |
| секреты CI | используются правильно: `.github/workflows/release.yml:40-42`, `:84-86` берут `secrets.*` из репозитория, значений в файле нет |

Требует ротации: **ничего**. Утечки нет.

Отдельно: репозиторий **публичный** (`gh repo view` → `"visibility":"PUBLIC"`),
поэтому любой секрет в истории был бы виден всем. Сейчас история чистая, и это
аргумент не класть ключи в дерево никогда.

Механизм утечки при этом есть, хоть и не сработал: см. первую строку таблицы
раздела 2. Пароль, введённый в `Env` сервиса, окажется в `docker-api.log`. На
текущем устройстве `curl`-проверка показала, что все `Env` пока пустые
(`"Env":[]` в журнале), но защита держится на том, что пользователь не вводил
пароль, а не на коде.

---

## 4. Спеки vs факт

Все семь изменений проходят `openspec validate --strict`. Отметки в `tasks.md`
отстают от кода: реализованное часто не отмечено, потому что «проверка на
устройстве» стоит в той же строке. Ниже — по каждой спеке.

| пункт | статус | комментарий |
|---|---|---|
| `unify-entity-tabs` 18/18 | готово | `openspec list` показывает «✓ Complete»; не архивировано |
| `unique-container-names` 1.1–1.4 | готово | `ContainerOwnership.swift` (156 строк), `ContainerName.unique/clone/conflictingService`, 12 тестов в `ServiceIdentityTests` |
| `unique-container-names` 2.1, 2.2 | готово, не отмечено | `removeContainersWithoutService` (`AppModel.swift:506`) удаляет только то, что резолвер не отдал ни одному сервису |
| `unique-container-names` 3.1 | готово | `QEMUEngineHost.startService` принимает `replaceContainerID` и удаляет лишь свой контейнер (метка `stead.service` сверяется) |
| `unique-container-names` 3.2, 3.3 | готово в коде, не отмечено | `AppModel.swift:872` — имя через `ContainerName.unique`; `cloneService` считает занятыми имена контейнеров других владельцев |
| `unique-container-names` 4.1, 4.2 | 4.1 готово; 4.2 не отмечено | ошибка `nameTaken` в модели и в форме (`AddServiceView` поле имени показывает занявшего) |
| `unique-container-names` 5.2 | **не сделано** | прогон клона на устройстве не выполнялся |
| `container-groups` 1.1–1.4, 2.1, 2.3 | готово | `ServiceGroup.swift` (166 строк), `ServiceGroupStore.swift`, 10 тестов в `ServiceGroupTests` |
| `container-groups` 2.2, 3.1–3.3 | готово в коде, не отмечено | `AppModel` держит `groups`, очередь `downloadOffers`, `startBatch` с лимитом два запуска |
| `container-groups` 4.1–4.6, 5.1–5.4, 6.1–6.2 | готово в коде, не отмечено | `GroupViews.swift`: `GroupBlockView`, `GroupPickerView`; `startGroup` (`AppModel.swift:1576`) |
| `container-groups` 7.1, 7.2 | **не сделано** | прогон на устройстве не выполнялся |
| `in-app-browser-and-background-status` 1.1, 1.3–1.5 | готово в коде, не отмечено | `BrowserView.swift` (384 строки): `decidePolicyFor` (`:120`), `didStartProvisionalNavigation` (`:141`), `didFailProvisionalNavigation` (`:155`), `BrowserSessionStore` (`:176`) |
| `in-app-browser-and-background-status` 1.2, 1.7 | готово | `ServiceAddress` + 5 тестов; `docs/architecture.md` описывает границу |
| `in-app-browser-and-background-status` 1.6 (ATS) | **не проверено** | в собранном `Info.plist` ключа `NSAppTransportSecurity` нет вовсе; нужен ли он — решает прогон на устройстве, а он не состоялся |
| `in-app-browser-and-background-status` 2.1–2.4 | готово в коде; 2.4 отмечено | `openURL` в карточке и на экране сервиса заменён окном просмотра, «Открыть в Safari» — отдельным пунктом с подтверждением |
| `in-app-browser-and-background-status` 3.1–3.4 | готово в коде, не отмечено | `RootView` ловит `scenePhase` (`SteadApp.swift`), `PauseNotifier.swift` (62 строки), тумблер «Уведомлять о приостановке» (`Views.swift:1670`) |
| `in-app-browser-and-background-status` 4.1, 4.2 | 4.1 готово, 4.2 **нет** | 8 кейсов в `docs/qa/2026-12-12-in-app-browser.md` стоят BLOCKED: телефон заблокирован кодом |
| `add-device-automation` 1.1, 2.1–2.3 | готово | `scripts/devcheck.py` (392 строки), установка без запуска в `deploy-signed.sh` и `ios.sh` |
| `add-device-automation` 1.2, 1.3, 3.1, 3.2 | **не сделано** | нет `edit-field`, `assert-a11y`, `assert-api`; `accessibilityIdentifier` в интерфейсе не проставлены |
| `add-device-automation` 4.1–4.3, 5.1–5.4 | частично | `docs/qa/` заведён и первый файл кейсов есть; шаблона, партии по вкладкам и отчёта PASS/FAIL нет |
| `post-mvp-roadmap` 0/47 | план, не работа | `skip_specs`, требований не меняет |
| `sales-scenarios` 0/37 | план, не работа | ждёт готовой сборки; карточки `t_ec41c113`, `t_dcea28d4` |
| `docs/state.md` | соответствует коду | сверял по файлам: `service-groups.json`, `BrowserView.swift`, `ServiceAddress.swift`, `PauseNotifier` — всё названо и существует |

---

## 5. Незавершённые задачи

По убыванию того, что мешает следующему шагу цикла.

| приоритет | задача | где | почему |
|---|---|---|---|
| **P0** | разблокировать телефон и прогнать 8 кейсов браузера/фона | `docs/qa/2026-12-12-in-app-browser.md` | все BLOCKED: экран блокировки, Stead в фоне |
| **P0** | решить по ATS (1.6) | `openspec/changes/in-app-browser-and-background-status/tasks.md` | ключа нет в `Info.plist`; без прогона неизвестно, нужен ли |
| **P1** | группы на устройстве: 7.1, 7.2 | `container-groups/tasks.md` | очередь запусков и облачко проверяются только глазами |
| **P1** | клон и два контейнера одного образа на устройстве: 5.2 | `unique-container-names/tasks.md` | главный баг изменения проверен тестами, но не на телефоне |
| **P2** | `accessibilityIdentifier` и `assert-a11y` / `assert-api` | `add-device-automation` 1.3, 3.1, 3.2 | без них кейс падает по глазам агента, а не по коду возврата |
| **P2** | шаблон кейса и партия по вкладкам | `add-device-automation` 4.1–4.3 | `docs/qa/` начат одним файлом |
| **P3** | архивировать `unify-entity-tabs` | `openspec list` | 18/18, но `openspec archive` сливает дельты в `openspec/specs/` — это решение, а не уборка |

### Пересечение с blocked-карточками

| карточка | пересечение с этим циклом | что делать |
|---|---|---|
| `t_ec41c113` — сценарии и хайп-демо на устройстве (blocked) | **пересекается**: ей нужна собранная подписанная сборка. Она есть — `dist/Stead.ipa`, 228 884 339 байт, 12.12 18:37, и стоит на телефоне с 18:44 | не входит в цикл 2/6: замеры демо (binfmt, Steam, v86, RetroArch, llama.cpp) — отдельная ветка работ после теста приложения |
| `t_dcea28d4` — тексты витрины (blocked, дочерняя к `t_ec41c113`) | **пересекается частично**: источник — `docs/scenarios.md` и kill-лист, они в репозитории и синхронны с `sales-scenarios` | сами тексты App Store от устройства не зависят, но ждут вердиктов из `t_ec41c113` |
| `t_784a49ac` — падение туннеля на телефоне (blocked) | **не пересекается**: это VPN на Happ/Cloudflare (`~/Projects/VPN`), к Stead отношения не имеет | отдельная ветка, в этом цикле не трогать |

---

## 6. Среда: как собрать, поставить, запустить

Проверено на этой машине 12.12.2026, Fedora 44, без Mac.

### Инструменты

```
swift --version    → Swift version 6.4.2 (swift-6.4.2-RELEASE), x86_64-unknown-linux-gnu
xtool --version    → xtool 1.24.0   (/home/burmistery/.local/bin/xtool)
pymobiledevice3    → /home/burmistery/.local/pymd3/bin/pymobiledevice3 (на PATH не стоит)
gh --version       → gh version 2.97.0 (2026-07-31)
```

### Сборка

| команда | что делает | время (замер) |
|---|---|---|
| `./scripts/test.sh` | тесты `SteadCore` через SwiftPM; на Linux `App` не компилируется | **13,66 с** первый прогон, 12,12 с повторный; `Executed 80 tests, with 0 failures` |
| `./scripts/ios.sh build` | `.app` через `xtool dev build` | **3,07 с** инкрементально; **17,01 с с нуля** (`Build complete! (14.86 secs)`) |
| `./scripts/deploy-signed.sh` | подпись + ipa + установка, **без запуска** | не запускал в этой карточке: приложение уже стоит и работает, а подпись ходит на сервер меток Apple |
| `./scripts/ios.sh launch` | запуск установленного | не запускал: телефон заблокирован |
| `./scripts/ios.sh shot` / `./scripts/devcheck.py shot` | кадр экрана телефона | работает (см. ниже) |

Сборка с нуля: убрал `App/.build` и `App/xtool`, собрал заново — **0 ошибок**, одно
предупреждение (`Views.swift:1782`, неиспользуемый `url`).

Артефакт сборки:

```
App/xtool/Stead.app          — .app целиком, собирает xtool
App/xtool/Stead.app/Stead    — Mach-O 64-bit arm64 executable (file, 6 204 016 байт)
dist/Stead.ipa               — подписанный ipa от 12.12 18:37, 228 884 339 байт
```

`.apk` и Gradle в проекте нет: это iOS-приложение на Swift, собирается xtool.
Задание писалось по шаблону Android — `./gradlew`, `adb devices`, `dumpsys` тут
неприменимы, их место занимают `xtool` и `pymobiledevice3`.

### Устройство

```
pymobiledevice3 usbmux list
  DeviceName      iPhone_vburmistrov
  ProductType     iPhone17,2          (iPhone 16 Pro)
  ProductVersion  27.2.1   BuildVersion 24B156
  ConnectionType  USB
  Identifier      00008140-001A5C280C08801C

xtool devices
  iPhone_vburmistrov [usb]: 00008140-001A5C280C08801C
```

`adb devices` тут нет — устройство iOS. Архитектура: приложение собирается под
arm64 (`file` на бинарнике выше).

Установленный пакет против только что собранного:

| | bundle id | версия | состояние |
|---|---|---|---|
| установлено | `XTL-GNWR3RGYB2.dev.stead.app` | `CFBundleShortVersionString` 1.0.0 | работает, pid **2710** (`pymobiledevice3 developer dvt process-id-for-bundle-id`) |
| собрано | `dev.stead.app` (xtool при установке добавляет префикс команды) | 1.0.0 | `App/xtool/Stead.app` |

Версии совпадают, и на устройстве работает сборка из этого дерева: в контейнере
приложения файл `Library/Application Support/Guest/service-groups.json` записан
12.12 в 18:50, а группы появились только в этой правке. Инкрементальная сборка
перед этим была пустой (`Build complete! (0.99 secs)`), то есть исходники с тех
пор не менялись.

Экран телефона на 19:04 (`dist/shots/dev-190432.png`, снят `devcheck.py shot`) —
**экран блокировки с замком**, телефон заряжается, включена точка доступа.
Приложение в фоне. Отсюда все кейсы на устройстве и стоят BLOCKED: нужен
разблокированный телефон и Stead на переднем плане.

Телефон оставлен как был: не перезагружал, приложение не убивал, ничего поверх
не ставил.

### GitHub

```
gh auth status   → Logged in to github.com account burmistery (keyring),
                   protocol ssh, scopes: gist, read:org, repo
git remote -v    → origin git@github.com:burmistery/doi.git (fetch/push)
git ls-remote    → отвечает, HEAD aeb2e19   (SSH на чтение работает)
gh repo view     → name doi, visibility PUBLIC, defaultBranch main,
                   pushedAt 2026-12-11T20:10:56Z
```

Вывод выше — как его напечатали команды 12.12.2026, в день ревизии. 13.12.2026
репозиторий переименован `gh repo rename`: `doi` → `stead`, старые адреса
редиректятся. Исторический срез не переписывается; актуальные адреса — `docs/CI.md`,
раздел «Адрес репозитория».

Репозиторий доступен, `gh` авторизован. Локально **88 коммитов не отправлено**
(`git rev-list --count origin/main..main`) — push в этой карточке не делал, он
запрещён без явной необходимости.

CI: `.github/workflows/ci.yml` — ядро на `ubuntu-24.04` в контейнере `swift:6.4.2`
(`swift test --parallel`) и приложение на `macos-15` (xcodegen + xcodebuild).
`gh run list --limit 5` — последние пять прогонов `completed / success`, самый
свежий 12.11 в 20:10 (12 м 41 с). То есть CI зелёный на том, что запушено, и
ничего не знает про 88 новых коммитов.

---

## 7. Риски и что мешает стабильности

1. **Пароли сервисов попадают в журнал на устройстве.** `docker-api.log` пишет
   тело `POST /containers/create` целиком, а там `Env`. Проверено на живом
   журнале: 114 таких строк с телом, в 77 из них поле `Env`. Сейчас все `Env`
   пустые, но первый же сервис с паролем (Postgres, MinIO, Nextcloud) запишет
   его в файл, в syslog и на экран «Диагностика». Это самое серьёзное из
   найденного.
2. **88 коммитов вне CI.** Работа трёх изменений проверена только локально:
   `swift test` (80 тестов) и `xtool` сборка. macOS-джоба с `xcodebuild` этот
   код не видела ни разу.
3. **Телефон заблокирован.** Всё, что требует переднего плана, стоит: 8 кейсов
   браузера/фона, группы, клоны, очередь запусков. Следующая карточка начнётся с
   того же места, пока телефон не разблокируют.
4. **Сборка под TCI.** Один запрос к демону — 15–25 с, отсюда `Task.sleep` на
   2–8 с в путях запуска. На медленном устройстве шаг считается завершённым
   раньше ответа демона; это уже один раз давало «нет образа» на живом образе.
5. **Память.** Гость держит 2 ГБ, каждая страница браузера — процесс WebKit
   рядом. Две страницы — предел, и он держится соглашением в коде, а не проверкой
   на устройстве.
6. **Дубли констант.** Порт 23750 и bundle id заданы в двух-четырёх местах.
   Переименование продукта уже один раз оставило `DoIApp.ipa` рядом с `Stead.ipa`
   — на диске до сих пор 288 МБ (275 МиБ) от прежнего имени.
7. **Документация местами врёт.** `README.md:10` и `docs/architecture.md:3` ведут
   на несуществующий путь изменения, `docs/architecture.md:59` — на
   несуществующий каталог `Sources/SteadApp/`. Первый, кто пойдёт по ссылке,
   решит, что спеки потеряны.
8. **История была раздута в 100 раз.** Один коммит с артефактами дал 128 МБ в
   `.git`; вычищено, но `.gitignore` до этой правки такие файлы не закрывал
   вообще.
