# container-observability — журналы по сеансам, статистика, события и очистка

## Why

Фронтенду нужны журналы контейнеров с разделением по запускам (сеансам),
просмотр всего журнала без фиксированного предела 5000 строк, follow и
догрузка по смещению, статистика контейнера (память, CPU, сеть, uptime,
процессы), журнал событий движка и управляемая автоочистка журналов по
возрасту и размеру. Сейчас агент хранит один общий файл `log` без метаданных
сеансов, лимит 5000 строк виден в API, `/stats` и `/events` отсутствуют,
файл журнала растёт без ограничения.

## What Changes

- Агент пишет журнал каждого запуска в отдельный сеанс
  `stateDir/containers/<id>/sessions/<N>.log` с метаданными `<N>.json`
  (начало, конец, длительность, код выхода, прерывание).
- `GET /containers/<id>/logs` получает `tail=all`, `session=<N|latest|all>`,
  `offset=<байты>`, `follow=1`; `GET /containers/<id>/logs/sessions` отдаёт
  список сеансов; `DELETE /containers/<id>/logs?session=N` очищает сеанс,
  без `session` — все журналы контейнера (активный сеанс обнуляется).
- Новый `GET /containers/<id>/stats?stream=0|1` — память, CPU, сеть, uptime,
  число процессов (Docker-совместимая форма + готовые поля Stead).
- Новый журнал событий: поток `GET /events` (NDJSON, `since`/`until`/
  `filters`) и история `GET /_stead/events?limit=N`; агент пишет события
  контейнеров (create, start, stop, die, destroy, rename, error, logs-clear)
  в `stateDir/events.jsonl` с кольцевым ограничением.
- Автоочистка журналов по возрасту и размеру: настройки по умолчанию в
  `config/stead.json` (`logs.retentionDays=7`, `logs.maxTotalMB=200`), смена
  через `GET/POST /_stead/logs`, принудительная очистка
  `DELETE /_stead/logs` и `POST /_stead/logs/prune`; ротация активного
  сеанса по размеру; отчёт `totalBytes`/`sessionCount`/`freedBytes`.
- Клиент `DockerAPIKit` и `EngineController`: сеансы, чтение/стрим журнала,
  очистка, stats (+stream), события (+stream), настройки хранения.
