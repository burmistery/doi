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
- [x] 5. `Info.template.plist`: `NSAppTransportSecurity` для http и только
      `CFBundlePrimaryIcon` (без `CFBundleAlternateIcons` — решение владельца
      19.12); `App/xtool.yml`: 4 PNG `AppIcon`; `make-appicon.sh` рендерит
      только `AppIcon` из финального SVG `icon-a-cosmos-gold.svg`; старые
      `SteadDark`, `SteadLight`, `SteadNeon` и `SteadFirst` удалены
- [x] 6. Сборка `./scripts/ios.sh build` и юнит-тесты `./scripts/test.sh`
- [ ] 7. Проверка Keychain, входа и http-реестра на iPhone — код и сборка
      готовы, на устройстве не проверено (владелец проверит позже)
- [x] 8. Иконка v1: одна `AppIcon` (финальный SVG
      `docs/design/app-icons/final/icon-a-cosmos-gold.svg`), в `.app` 4 PNG,
      в Info.plist нет `CFBundleAlternateIcons`, сборка зелёная
