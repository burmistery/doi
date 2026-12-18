# Задачи: registry-accounts-icons

- [x] 1. `OCIKit`: `allowInsecure`, `RegistryHostPolicy`, per-host схема
      `RegistryClient`, `RegistryCredentialVerifier`, маска токена в ошибках
- [x] 2. Тесты `OCIKit`: разбор `ghcr.io/team/app:1.0` и `host:5000/app:1`,
      http для локальных/приватных/явного переключателя, 429 без входа и
      успех с входом, 401/429 в верификаторе, маска токена (79 тестов, 0 падений)
- [x] 3. `SteadCore`: `RegistryAccount`, `RegistryCredentialsKeychain`
      (Security, service `dev.stead.app.registry`, account = хост)
- [x] 4. `EngineController`: `registryAccounts`, `registrySignIn`,
      `saveRegistryCredential`, `removeRegistryCredential`,
      `refreshRegistryAccounts`, передача Keychain в `downloadImage`
- [x] 5. `Info.template.plist`: `CFBundleAlternateIcons` с единственным
      вариантом `SteadFirst` (iPhone/iPad) и `NSAppTransportSecurity` для
      http; `App/xtool.yml`: 4 PNG варианта; `make-appicon.sh` и `ios.sh`
      рендерят/проверяют 8 иконок (основная `AppIcon` из финального SVG
      `icon-a-cosmos-gold.svg` и `SteadFirst`); старые `SteadDark`,
      `SteadLight`, `SteadNeon` удалены (решение владельца 18–19.12)
- [x] 6. Сборка `./scripts/ios.sh build` и юнит-тесты `./scripts/test.sh`
- [ ] 7. Проверка Keychain, входа и http-реестра на iPhone — код и сборка
      готовы, на устройстве не проверено (владелец проверит позже)
- [x] 8. Иконки первой версии: основная `AppIcon` (финальный SVG
      `docs/design/app-icons/final/icon-a-cosmos-gold.svg`), альтернативная
      только `SteadFirst`; в `.app` 8 PNG и plist обеих платформ, сборка
      зелёная
