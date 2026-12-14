# Tasks

## 1. Вариант образа из многовариантного манифеста

- [x] 1.1 `Sources/SteadCore/Docker/Client.swift`: запрос скачивания несёт
  `platform=linux/arm64`; проверка — `DockerClientTests.testPullAsksForARM64Variant`
  сверяет запрос целиком.
- [x] 1.2 `Sources/SteadCore/Docker/ImagePlatform.swift`: распознавание отказа
  `no matching manifest for linux/arm64`; проверка — `MissingARM64Tests`.
- [x] 1.3 `App/Sources/Stead/AppModel.swift`: отказ по архитектуре показывается
  человеческим текстом в блоке загрузки, проверка архитектуры стоит и на пути
  «Нет образа. Скачать?»; проверка — `./scripts/ios.sh build` и текст
  `downloadFailure`.

## 2. Причина вместо сырого вывода и мёртвой кнопки

- [x] 2.1 `Sources/SteadCore/Docker/ContainerDiagnosis.swift`: признак
  `exec format error`, объяснение, код выхода из `Status`, причина завершения,
  условие доступности браузера; проверка — `ContainerDiagnosisTests` (13 тестов).
- [x] 2.2 `App/Sources/Stead/AppModel.swift` и `Views.swift`: карточка показывает
  причину завершения, иконка браузера только у `running` с портом; проверка —
  `./scripts/ios.sh build`.
- [x] 2.3 `App/Sources/Stead/Views.swift`: экран контейнера показывает раздел
  «Что случилось» — код выхода, объяснение архитектуры, последние строки лога;
  проверка — `./scripts/ios.sh build`.

## 3. Лог в реальном времени

- [x] 3.1 `Sources/SteadCore/Docker/LogFollower.swift`: слияние снимков хвоста
  без повторов, период опроса 0,7 с; проверка — `LogFollowerTests` (7 тестов).
- [x] 3.2 `App/Sources/Stead/Views.swift`: экран контейнера опрашивает лог на
  вкладке «Логи» и обновляет показ без стирания прочитанного; проверка —
  `./scripts/ios.sh build`.

## 4. Проверка

- [x] 4.1 `./scripts/test.sh` — 310 тестов, 0 падений.
- [x] 4.2 `./scripts/ios.sh build` — приложение собирается.
- [ ] 4.3 Устройство: `busybox`/`alpine` дают приглашение, лог идёт раз в
  секунду, иконка у завершившегося контейнера заменена причиной — передано
  `qa` (устройство только с разрешения владельца).
