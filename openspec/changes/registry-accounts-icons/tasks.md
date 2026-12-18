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
- [x] 5. `Info.template.plist`: `CFBundleAlternateIcons` с `SteadDark`,
      `SteadLight`, `SteadNeon` (iPhone/iPad) и `NSAppTransportSecurity` для
      http; `App/xtool.yml`: 12 PNG вариантов; `make-appicon.sh` и `ios.sh`
      рендерят/проверяют все 16 иконок
- [x] 6. Сборка `./scripts/ios.sh build` и юнит-тесты `./scripts/test.sh`
- [ ] 7. Проверка Keychain, входа и http-реестра на iPhone — код и сборка
      готовы, на устройстве не проверено (владелец проверит позже)
- [x] 8. Варианты `SteadDark`/`SteadLight`/`SteadNeon` (PNG от frontend)
      внесены в `CFBundleAlternateIcons` и `xtool.yml`; сборка зелёная,
      в `.app` 12 PNG и plist обеих платформ
