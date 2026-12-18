# Дизайн: registry-accounts-icons

## Схема реестра

`RegistryHostPolicy.scheme(for:allowInsecure:storedAllowInsecure:)` даёт `http`
для локальных/приватных хостов (`localhost`, `127.0.0.1`, `127.*`, `*.local`,
`10.*`, `192.168.*`, `172.16–31.*`, `::1`) и при явном переключателе
(`RegistryCredentials.allowInsecure`, `RegistryClient(allowInsecure:)`,
`insecureHosts`), иначе `https`. `RegistryClient` строит все адреса `/v2/...`
от `baseURL(for:)`; `RegistryCredentials.allowInsecure` хранится в Keychain
вместе с логином и токеном.

## Вход и проверка

- Keychain: `kSecClassGenericPassword`, service `dev.stead.app.registry`,
  account = `RegistryCredentials.host(for: server)` (для Docker Hub —
  `registry-1.docker.io`), `kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`,
  data = JSON `{login, token, allowInsecure}`.
- `accounts()` отдаёт `RegistryAccount` (Docker Hub первым, затем по
  алфавиту) с маской `RegistryCredentials.maskToken`; токен наружу не
  возвращается и не пишется в журнал.
- `RegistryCredentialVerifier`: `GET <scheme>://<host>/v2/` с Basic. 200 —
  успех; 401/403 с `WWW-Authenticate: Bearer` — запрос токена с теми же Basic
  (Docker Hub проверяет пароль на auth-сервисе), 200 с токеном — успех;
  401/403 без Bearer или отказ token-эндпоинта — `.invalidCredentials`
  («Неверный логин или токен»); 429/TOOMANYREQUESTS — `.rateLimited`;
  тело ошибок очищается `RegistrySecrets.maskBearer`/`mask` от токена.
- `EngineController.saveRegistryCredential`: проверяет поля, вызывает
  верификатор с `URLSessionRegistryTransport`, при ошибке возвращает её
  текст, при успехе пишет в Keychain и обновляет `registryAccounts`.
- `downloadImage` передаёт `registryCredentials` в `RegistryClient`. В catch
  ошибка `RegistryError` сохраняет строку в `operationError`, а при
  `needsRegistrySignIn` заполняет `registrySignIn` (`registry`, `displayHost`,
  `title`, `message`, `isDockerHub`) для кнопки входа; при новом скачивании
  и после успешного сохранения/удаления того же реестра сбрасывается.

## Иконка приложения v1

Решение владельца 19.12: подарочная альтернативная иконка в v1 не активна.
Единственная иконка v1 — `AppIcon` из финального SVG
`docs/design/app-icons/final/icon-a-cosmos-gold.svg` (копия в
`scripts/appicon.svg`); она основная для всех и считается подарочной за v1.
`App/Support/Info.template.plist` не содержит `CFBundleAlternateIcons` (только
`CFBundlePrimaryIcon` в `CFBundleIcons` и `CFBundleIcons~ipad`); ATS разрешает
открытый http (`NSAllowsArbitraryLoads`), потому что клиент сам ограничивает
http локальными адресами и явным переключателем. `App/xtool.yml` перечисляет
4 PNG `AppIcon`; `scripts/make-appicon.sh` рендерит только их (из
`scripts/appicon.svg`), `scripts/ios.sh` перегенерирует перед каждой сборкой
(`App/Resources/*` в `.gitignore`). Старые `SteadDark`, `SteadLight`,
`SteadNeon` не возвращаются; обычные и платные иконки — в v2.

## Отметка «был на первой версии» (для иконок v2)

Правило владельца 19.12 (окно по дате отменено): отметка ставится один раз при
первом запуске сборки из App Store с мажорной версией 1.x и сохраняется
навсегда, в том числе после обновления на 2.x; кто установил сразу 2.x —
иконку не получает; тестовые сборки (TestFlight/песочница — `sandboxReceipt`,
отладка/xtool — без чека) отметку не ставят. «Из App Store» определяется по
`appStoreReceiptURL` с именем файла `receipt` и реально существующим файлом;
версия — по `CFBundleShortVersionString` (`majorVersion == 1`). Fail closed:
не опознали сборку или версию — не ставим. Логика — `FirstVersionBadge` в
`SteadCore` (`majorVersion`, `isAppStoreBuild`, `shouldMark`, тесты
`FirstVersionBadgeTests`). Хранение — локально `UserDefaults` и в iCloud
key-value, ключ `stead.firstVersion` (`FirstVersionBadge.localDefaultsKey` /
`iCloudKey`); `EngineController.hasFirstVersion` (published) и
`markFirstVersionIfNeeded()` (вызывается в `init`, безопасен для `.task` из
UI). В v1 UI отметку не использует — она сохраняется для иконок v2. Entitlement `com.apple.developer.ubiquity-kvstore-identifier` лежит в
`App/Support/Stead.entitlements`; xtool entitlement-файл не читает, поэтому в
`App/xtool.yml` его нет; `scripts/sign-ipa.sh` подписывает entitlements из
профиля Apple и предупреждает, если профиль не содержит iCloud key-value
(тогда отметка только локальная; нужен профиль с включённым iCloud Key-value
storage у App ID).
