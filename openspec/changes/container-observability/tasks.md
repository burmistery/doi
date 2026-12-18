# Задачи: container-observability (1B)

## Реализация

- [x] 1.1 `guest/agent/logs.go`: сеансы (`sessions/<N>.json|log`), ротация
      писателя по размеру, чтение tail по сегментам, `offset`, prune по
      возрасту/размеру, настройки `log-settings.json`
- [x] 1.2 `guest/agent/logs_http.go`: `GET/DELETE /containers/<id>/logs`,
      `GET /containers/<id>/logs/sessions`, `GET/POST/DELETE /_stead/logs`,
      `POST /_stead/logs/prune`, фоновая очистка
- [x] 1.3 `guest/agent/stats.go`: `/containers/<id>/stats` (память, CPU,
      сеть, uptime, pids), `stream=1`, /proc-парсеры
- [x] 1.4 `guest/agent/events.go`: кольцо событий + `events.jsonl`,
      `/events` (since/until/filters), `/_stead/events`; события create,
      start, stop, die, destroy, rename, error, logs-clear
- [x] 1.5 `guest/agent/runtime.go`, `main.go`: сеанс на запуск, финализация
      сеанса в `finishTask`, пометка прерванных при старте, `LogPath`/`SessionID`
      в inspect
- [x] 1.6 `config/stead.json`, `scripts/gen_config.py`: `logs.retentionDays=7`,
      `logs.maxTotalMB=200`; `gen-config.sh`, gofmt-чистый `config_gen.go`
- [x] 1.7 `DockerAPIKit`: `DockerObservability.swift` (сеансы, чтение/стрим,
      очистка, stats/стрим, события/стрим, настройки хранения) + 5 тестов
- [x] 1.8 `EngineController.swift`: обёртки наблюдаемости для UI
- [x] 1.9 `openspec/changes/container-observability` и валидация strict

## Проверка

- [x] 2.1 `guest/agent`: `go test ./...` — тесты сеансов, ротации, очистки,
      prune по возрасту/размеру, настроек, `/proc`-статистики, событий и
      фильтров (все зелёные)
- [x] 2.2 `DockerAPIKit`: `swift test` — 25 тестов, 0 падений
- [x] 2.3 `./scripts/test.sh` — `Executed 50 tests, with 0 failures`
- [x] 2.4 `./scripts/ios.sh build` — сборка приложения зелёная
- [x] 2.5 `./scripts/prepare-guest.sh` и e2e `scripts/test-docker-e2e.py` на
      QEMU-стенде — `E2E OK` (сеансы, tail=all, session, offset, stats,
      follow, код выхода сеанса, `/events` + фильтр, `/_stead/events`,
      `/_stead/logs` настройки и очистка)
- [ ] 2.6 Проверка в приложении на iPhone — код и сборка готовы, на
      устройстве не проверено (GUI не трогали; подключит frontend)
