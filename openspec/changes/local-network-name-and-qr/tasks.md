# Tasks

## 1. Модель в ядре

- [x] 1.1 `Sources/SteadCore/Discovery/DevicePresence.swift`: `NetworkRoute` (интерфейс, адрес, вид сети) и `DevicePresence` (Wi-Fi, мобильная, адрес для другого устройства). Проверка: `DevicePresenceTests` — мобильная сеть не даёт `shareableAddress`, Wi-Fi важнее мобильной, туннели и loopback отброшены.
- [x] 1.2 `Sources/SteadCore/Discovery/BonjourRecord.swift`: имя экземпляра `Stead — <устройство>`, обрезка до 63 байт, TXT `version` и `ports=…`, чистка имён портов, кодирование TXT-данных. Проверка: `BonjourRecordTests`.
- [x] 1.3 `Sources/SteadCore/Discovery/OpenElsewhere.swift`: адрес только из Wi-Fi, `.noWifi` в мобильной сети, подсказка про Bonjour, кандидат `<имя>.local`, три шага инструкции. Проверка: `OpenElsewhereTests`.
- [x] 1.4 `Tests/SteadCoreTests/OpenElsewhereTests.swift`: 15 тестов на все правила. Проверка: `./scripts/test.sh` — тесты ядра зелёные.

## 2. Приложение

- [x] 2.1 `App/Sources/Stead/BonjourPublisher.swift`: публикация `_stead._tcp` через `NetService` с TXT-записями; повтор с тем же составом портов ничего не делает. Проверка: `./scripts/ios.sh build`.
- [x] 2.2 `App/Sources/Stead/LocalNetwork.swift`: перечисление интерфейсов, `presence()`, адрес для другого устройства — только Wi-Fi. Проверка: сборка.
- [x] 2.3 `AppModel`: имя телефона, версия, порты для TXT, `refreshBonjour()`; публикация на старте и при изменении портов (`SteadApp.swift`). Проверка: сборка.
- [x] 2.4 Кнопка карточки «Открыть на другом устройстве» (иконка и пункт меню) открывает `OpenElsewhereView`: адрес с копированием, QR-код, подсказка про имя в сети, `.local` после успешного резолва. Проверка: сборка.
- [x] 2.5 Экран «Как открыть с ноутбука» — три шага; ссылка из шита и из настроек. Настройки различают Wi-Fi и мобильную сеть и честно пишут, что из мобильной доступа нет. Проверка: сборка.
- [x] 2.6 Info.plist: `NSBonjourServices = _stead._tcp`, `NSLocalNetworkUsageDescription`; `infoPath` в `App/xtool.yml`, те же ключи в `project.yml`. Проверка: `App/xtool/Stead.app/Info.plist` после сборки содержит оба ключа.

## 3. Проверка

- [x] 3.1 `./scripts/test.sh` — 688 тестов, 0 падений (кроме известных плавающих замеров `PortPickerTests` под нагрузкой).
- [x] 3.2 `./scripts/ios.sh build` — `App/xtool/Stead.app` собирается.
- [x] 3.3 Формат записи виден в avahi: локальная публикация тем же именем и TXT — `avahi-browse -rt _stead._tcp` показывает `port = [1024]`, `txt = ["ports=…" "version=…"]`. Проверялся формат, не телефон.
- [ ] 3.4 На устройстве (гейт `~/.hermes/stead-device-mode` = `off`, не проводилось): разрешить локальную сеть, `avahi-browse -rt _stead._tcp` с ноутбука видит `Stead — iPhone vburmistrov` с портами, QR с телефона читается и открывает контейнер, `<имя>.local` резолвится, без Wi-Fi — сообщение об отсутствии доступа. Проверяет владелец.
