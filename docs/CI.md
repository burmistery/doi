# CI: что собирается, как скачать артефакт, как поставить на телефон

Два файла: `.github/workflows/ci.yml` (push в `main`, `develop`, `feature/*`,
pull request в `main` и `develop`, плюс ручной запуск) и
`.github/workflows/release.yml` (только вручную, нужен
Mac-подписи и секреты — см. ниже). Ветки и правила слияния — `docs/gitflow.md`.

## Адрес репозитория

13.12.2026 репозиторий переименован через `gh repo rename`: прежнее имя продукта
`doi` заменено на `stead`. Ветки, история, issues, прогоны и настройки Actions
сохранились; старые URL редиректятся, но все ссылки в документации обновлены на
новое имя — на редирект ничего не полагается.

| Что | Новый адрес |
|---|---|
| Репозиторий | <https://github.com/burmistery/stead> |
| Клон по SSH | `git@github.com:burmistery/stead.git` |
| Клон по HTTPS | `https://github.com/burmistery/stead.git` |
| Прогоны (Actions) | <https://github.com/burmistery/stead/actions> |
| Скачать артефакт из нового имени | `gh run download <run-id> -n stead-ios-unsigned -R burmistery/stead` |

Старое имя репозитория сохранено намеренно в одном месте —
`openspec/changes/archive/2026-12-12-rename-to-stead/`: это запись о самом
переименовании и доказательство соответствия старых и новых идентификаторов.
Живой код, `docs/`, `README.md`, workflow и скрипты старого адреса не содержат.

### Кэши Actions после переименования пришлось обнулить

Первый же прогон на новом имени упал в обоих job'ах:

```
error: precompiled file '/__w/stead/stead/.build/out/ModuleCache.noindex/…/SwiftShims-….pcm'
       was compiled with module cache path '/__w/doi/doi/.build/out/ModuleCache.noindex/…',
       but the path is currently '/__w/stead/stead/.build/out/ModuleCache.noindex/…'
error: missing required module 'SwiftShims'
```

Причина не в workflow: в предкомпилированных модулях (`.pcm`) и в
`.build/out` зашит абсолютный путь проекта. Кэш `actions/cache` живёт в
пространстве репозитория и переживает переименование, поэтому на новом имени он
отдаёт артефакты, собранные в `/__w/doi/doi` (Linux) и `/Users/runner/work/doi/doi`
(macOS), а Swift такой модуль не принимает. На macOS то же самое всплыло на шаге
`Тесты ядра на macOS`.

Лечится удалением кэшей (workflow править не нужно):

```sh
gh api "repos/burmistery/stead/actions/caches?per_page=100" --jq '.actions_caches[] | .id' \
  | xargs -n1 -I{} gh api -X DELETE repos/burmistery/stead/actions/caches/{}
```

Следующий прогон собирает с нуля (медленнее обычного) и сохраняет чистый кэш под
новым путём. Правило на будущее: после любой смены имени репозитория (а также
организации) кэши Actions удаляются сразу, иначе CI будет красным по причинам,
которые к коду отношения не имеют.

## Что делает CI

| Job | Runner | Что проверяет |
|---|---|---|
| `a11y` — «Подписи кнопок (доступность)» | `ubuntu-24.04` | `./scripts/a11y-labels.py`: у каждой иконочной кнопки есть `accessibilityLabel`. Отдельный job, потому что скрипту нужен `python3`, которого нет в контейнере `swift:6.4.2`; читает только исходники, поэтому секунды |
| `core` — «Ядро и тесты (Linux)» | `ubuntu-24.04`, контейнер `swift:6.4.2` | `swift test` пакета `SteadCore`: 289 тестов (быстрый набор, тот же, что `./scripts/test.sh --fast`). Отдельный шаг разбирает лог и валит прогон, если итоговой строки XCTest нет или не прошёл ни один тест |
| `app` — «Приложение (iOS, без подписи)» | `macos-26`, Xcode 26.6 | `xcodegen generate` → `xcodebuild` под `generic/platform=iOS` → проверка бандла (arm64, бандл-id, версия) → `.ipa` → `swift test` на macOS → артефакт |
| `tag` — «Тег версии (main)» | `ubuntu-24.04` | только на push в `main`: после зелёной сборки ставит тег `v<MARKETING_VERSION>` из `project.yml`. Уже существует — не двигает и не падает |

`core` и `app` — обязательные проверки PR: ruleset `gitflow` не даёт смержить PR
без обоих зелёными. На push в `feature/*` идёт только `core` (быстро, Linux):
macOS-сборка там стоила бы 20 минут runner'а без пользы — полная сборка будет на PR.
Локально те же два набора — `./scripts/test.sh --fast` и `./scripts/test.sh`
(цифры и правила в `docs/dev.md`).

Сборка идёт **на чистом runner'е**: ни `App/Frameworks/`, ни гостевых образов
там нет и быть не может — они не в git (см. `.gitignore`). Поэтому CI
собирает приложение, но не «полный» бандл с движком QEMU и образом гостя.

## Версии закреплены

| Инструмент | Как закреплён |
|---|---|
| Swift | тег образа `SWIFT_IMAGE: swift:6.4.2` |
| Xcode | `XCODE_VERSION: "26.6"` → `sudo xcode-select -s /Applications/Xcode_26.6.app` |
| XcodeGen | `XCODEGEN_VERSION: 2.44.1` + sha256 архива (`shasum -a 256 -c`) |
| Образы runner'ов | `runs-on: ubuntu-24.04`, `macos-26` |

Действия GitHub (`actions/checkout@v4`, `actions/cache@v4`,
`actions/upload-artifact@v4`) взяты по мажорному тегу — это официальные
действия, их мажорный тег обратно совместим.

## Секретов для CI не нужно

`ci.yml` собирает **без подписи** (`CODE_SIGNING_ALLOWED=NO`): у чужого
runner'а нет ни сертификата, ни provisioning profile. Подпись накладывается
локально — см. «Подпись и установка».

`release.yml` (TestFlight) без секретов бесполезен. Если понадобится —
завести в GitHub → Settings → Secrets and variables → Actions:

| Секрет | Где взять |
|---|---|
| `APPSTORE_API_KEY_ID` | App Store Connect → Users and Access → Integrations → App Store Connect API → Key ID |
| `APPSTORE_ISSUER_ID` | там же, Issuer ID |
| `APPSTORE_API_PRIVATE_KEY` | `.p8`-файл ключа, скачивается один раз при создании |
| `SIGNING_CERT_P12` | base64 от `.p12` сертификата распространения (Keychain Access → Export) |
| `SIGNING_CERT_PASSWORD` | пароль, заданный при экспорте `.p12` |
| `PROVISIONING_PROFILE` | base64 от `.mobileprovision` из developer.apple.com |

Секреты в репозиторий не кладутся никогда: только в Settings → Secrets.

## Как скачать артефакт

```sh
gh run list --workflow=ci.yml --limit 5
gh run watch <run-id> --exit-status      # ждать конца; код 1, если прогон упал
gh run download <run-id> -n stead-ios-unsigned -D /tmp/ci-art
```

В `/tmp/ci-art` окажется:

| Файл | Что это |
|---|---|
| `Stead-unsigned.ipa` | приложение под устройство, без подписи (zip: `Payload/Stead.app`) |
| `Stead-unsigned.ipa.sha256` | контрольная сумма — сверять после скачивания |
| `ci-info.txt` | коммит, ссылка на прогон, версии Xcode/XcodeGen, размер, `signed: нет` |

Сверить сумму:

```sh
shasum -a 256 -c /tmp/ci-art/Stead-unsigned.ipa.sha256
```

## Подпись и установка на iPhone (Linux-хост)

Скачанный `.ipa` не подписан — iOS его не поставит. Подпись тем же ключом,
которым подписывается локальная сборка (`xtool auth login` +
`scripts/deploy-signed.sh`):

```sh
set -e
ART=/tmp/ci-art
WORK=/tmp/ci-sign
rm -rf "$WORK" && mkdir -p "$WORK"
cd "$WORK"
unzip -q "$ART/Stead-unsigned.ipa"          # Payload/Stead.app

cp ~/xtool-identity/embedded.mobileprovision Payload/Stead.app/
~/.local/bin/rcodesign sign \
    --pem-file ~/xtool-identity/identity.pem \
    -e ~/xtool-identity/entitlements.plist \
    Payload/Stead.app

rm -f Stead-signed.ipa
zip -qry -y Stead-signed.ipa Payload
~/.local/bin/xtool install --usb Stead-signed.ipa
```

Дальше — как обычно: `./scripts/ios.sh launch`, `./scripts/ios.sh shot`,
`./scripts/ios.sh pid`. Установленное приложение называется
`XTL-GNWR3RGYB2.dev.stead.app` (xtool приписывает префикс команды).

Установка требует: телефон подключён по USB, экран разблокирован, режим
разработчика включён, `usbmuxd` запущен.

## Что этот артефакт НЕ содержит

| Чего нет | Почему | Как проверить, что это оно |
|---|---|---|
| образа гостя (`guest.img.zlib`, `data.img.zlib`) и ядра | 122 МБ, не в git | экран «Среда» напишет «не подготовлена», запуск гостя не пройдёт |
| dylib'ов QEMU (`App/Frameworks/`) | собираются `scripts/fetch-engine.sh` из UTM-системы, не в git | в бандле нет `Frameworks/` |
| подписи | у runner'а нет сертификата | `rcodesign print-signature-info` до подписи скажет, что подписи нет |

Значит: артефакт из CI доказывает, что **код собирается с нуля** и что
интерфейс запускается, но полноценно поднять контейнеры на нём нельзя.
Полный бандл (с движком и образом) собирается локально:
`./scripts/prepare-guest.sh && ./scripts/fetch-engine.sh && ./scripts/ios.sh deploy`.

Версия в CI-сборке (`CFBundleShortVersionString` = `1.0`, сборка `1`) почти
совпадает с локальной (`1.0.0 (1)`), поэтому «на глаз» артефакт не отличить.
Отличать по двум признакам: `ci-info.txt` с sha256 и ссылкой на прогон, и
отсутствие каталога `Frameworks/` внутри бандла (движок туда не попадает).
