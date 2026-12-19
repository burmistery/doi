# Задачи: logs-progress-run-options

- [x] 1. Спека `logs-progress-run-options` и фиксация требований
- [ ] 2. `designer`: обновить макет — `s-enginelog` (одна строка с цветами,
      выпадающие фильтры категории и уровня debug/info/warning/error), баннер
      прогресса скачивания образа, расширенные настройки `s-create`/`s-edit`
      (все поля `docker run`), `?`-подсказки
- [x] 3. `dev`: `LogLevel.debug`/`SessionLog.debug` и debug-записи (OCI-загрузка,
      QMP, сессии журнала, синхронизация Docker); проверка
      `pullProgress.fraction` для OCI-загрузки (тесты `OCIKit`: доля растёт,
      при неизвестном размере `totalBytes = 0`); расширение
      `LocalContainer`/`CreateRequest`/агента под оставшиеся параметры
      `docker run` (entrypoint, hostname, workdir, extra hosts, DNS,
      capabilities, devices, read-only rootfs, pids-limit, ulimits,
      memory-swap, cpu-shares, init, stop-signal/timeout, healthcheck, expose);
      проверки `SteadCore` (83 теста), `DockerAPIKit` (35), `OCIKit` (79),
      `guest/agent` go test — ок; `./scripts/ios.sh build` — ок; на устройстве
      не проверено
- [x] 4. SwiftUI: журнал одной строкой с цветами, фильтры уровней и категорий
      выпадающими списками, разбор уровня `D`
- [x] 5. SwiftUI: прогресс-бар и объём/проценты при скачивании образа в форме и
      баннере Библиотеки
- [x] 6. SwiftUI: расширенные настройки формы — перезапуск, память, CPU,
      пользователь, privileged, метки, `/dev/shm`, журнал, тома, доп. порты;
      загрузка и сохранение при редактировании
- [ ] 7. Проверка: `./scripts/ios.sh build`, `./scripts/test.sh --fast`,
      проверка владельцем на iPhone
