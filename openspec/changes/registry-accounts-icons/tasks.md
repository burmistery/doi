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
- [x] 5. `Info.template.plist`: пустые `CFBundleAlternateIcons` (iPhone/iPad),
      `NSAppTransportSecurity` для http; `App/xtool.yml`: шаблон ресурсов иконок
- [x] 6. Сборка `./scripts/ios.sh build` и юнит-тесты `./scripts/test.sh`
- [ ] 7. Проверка Keychain, входа и http-реестра на iPhone — код и сборка
      готовы, на устройстве не проверено (владелец проверит позже)
- [ ] 8. Финальные имена и PNG вариантов иконок от frontend/designer —
      добавить записи в `CFBundleAlternateIcons` и строки в `xtool.yml`
