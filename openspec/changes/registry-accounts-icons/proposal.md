# registry-accounts-icons — вход в реестры и место под альтернативные иконки

## Why

Владелец добавил скачивание образов с пользовательских реестров и вход в
Docker Hub, а также смену иконки приложения. Без учётных данных закрытые
образы и лимиты Docker Hub недоступны, локальные реестры по http требуют
неявной схемы, а экрану «Реестры» нужны сохранённые записи без токена.
Для смены иконки нужны `CFBundleAlternateIcons` и место в ресурсах сборки.

## What Changes

- `OCIKit`: `RegistryCredentials.allowInsecure`, `RegistryHostPolicy`
  (http для `localhost`, `127.0.0.1`, `*.local`, `10.*`, `192.168.*`,
  `172.16–31.*` и явного переключателя), `RegistryClient` с per-host схемой
  и флагами `allowInsecure`/`insecureHosts`, `RegistryCredentialVerifier`
  (проверка `GET /v2/` с Basic и Bearer-обменом).
- `SteadCore`: `RegistryAccount` (host, login, maskedToken, isDockerHub,
  allowInsecure, displayHost, signInTitle) и `RegistryCredentialsKeychain`
  (Keychain: service `dev.stead.app.registry`, account = канонический хост,
  токен только в Keychain и не логируется).
- `EngineController`: `registryAccounts`, `registrySignIn`, методы
  `saveRegistryCredential(server:login:token:allowInsecure:) async -> String?`,
  `removeRegistryCredential(server:) -> String?`, `refreshRegistryAccounts()`;
  скачивание передаёт Keychain в `RegistryClient`, отказ с
  `needsRegistrySignIn`/`signInTitle` приходит в `registrySignIn`.
- `Info.template.plist`: пустые `CFBundleAlternateIcons` в `CFBundleIcons`
  и `CFBundleIcons~ipad`, ATS-разрешение для http-реестров; `xtool.yml` —
  прокомментированный шаблон ресурсов для вариантов иконок.
