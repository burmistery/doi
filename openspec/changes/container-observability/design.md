# Дизайн: container-observability

## Хранение

- Каталог контейнера: `stateDir/containers/<id>/`.
- Журнал каждого запуска: `sessions/<N>.log`; метаданные —
  `sessions/<N>.json` (`id`, `startedAt`, `endedAt`, `durationMs`,
  `exitCode`, `interrupted`). Номер сеанса монотонно растёт от 1.
- Активный сеанс пишется через `sessionLogWriter` (ротация на сегменты
  `.log.1`, `.log.2`, ...; при превышении `maxTotalBytes` удаляются самые
  старые сегменты сеанса; при `maxTotalBytes=0` — без удаления).
- Настройки автоочистки — `stateDir/log-settings.json` (если файла нет или
  он битый, берутся константы из `config/stead.json`: 7 дней / 200 МБ).
- События — `stateDir/events.jsonl` (кольцо 500 событий, файл обрезается
  до последних 400 при превышении 512 КБ).
- При старте агента незавершённые сеансы (падение гостя) помечаются
  `interrupted=true`, `exitCode=-1`, `endedAt=now`; далее запускается
  очистка по расписанию (10 минут) и после завершения каждого сеанса.

## API агента

- `GET /containers/<id>/logs`: `tail` (по умолчанию 400, `all` — весь
  журнал), `session` (`latest` по умолчанию, номер, `all`), `offset`
  (байтовое смещение по склеенным сегментам выбранного сеанса), `follow=1`
  (поток до остановки контейнера; при перезапуске в новом сеансе follow
  переключается на новый сеанс). Возвращает `application/vnd.docker.raw-stream`.
- `GET /containers/<id>/logs/sessions`: `{containerId, name, running,
  totalBytes, legacy, sessions:[{id, startedAt, endedAt, durationMs,
  exitCode, interrupted, running, logBytes, segments}]}` (новые первыми).
- `DELETE /containers/<id>/logs[?session=N]`: 204; активный сеанс
  обнуляется, завершённые удаляются; нет сеанса — 404.
- `GET /containers/<id>/stats?stream=0|1`: Docker-форма
  (`memory_stats`, `cpu_stats`, `precpu_stats`, `pids_stats`, `networks`,
  `blkio_stats`, `storage_stats`) + `uptime_seconds`, `cpu_percent`,
  `memory_usage_bytes`, `memory_limit_bytes`, `state`, `started_at`,
  `finished_at`, `session_id`. CPU считается по дельте `/proc/<pid>/stat`
  за 100 мс по дереву процессов; память — сумма `VmRSS`; сеть —
  `/proc/<pid>/net/dev` минус `lo`; при `stream=1` — NDJSON раз в секунду.
- `GET /events`: NDJSON Docker-формата (`Type`, `Action`, `Actor`, `scope`,
  `time`, `timeNano`, `message`); `since`/`until` — unix-время или RFC3339;
  `filters` — JSON по `type`/`event`/`container`; без `since` — только новые,
  с `since` — сначала история из кольца, затем поток.
- `GET /_stead/events?limit=N&since=&until=`: `{events:[...]}` для журнала
  событий в приложении.
- `GET /_stead/logs`: `{totalBytes, sessionCount, containerCount,
  retentionDays, maxTotalBytes, defaults}`; `POST /_stead/logs`
  (`{retentionDays, maxTotalBytes|maxTotalMB}`) сохраняет настройки,
  сразу чистит и возвращает отчёт; `DELETE /_stead/logs` очищает журналы
  всех контейнеров; `POST /_stead/logs/prune` — очистка по текущим настройкам.

## Клиент и движок

- `DockerAPIKit`: `containerLogs(...session:offset:tailAll:)`,
  `streamContainerLogs`, `containerLogSessions`, `clearContainerLogs`,
  `containerStats`, `streamContainerStats`, `recentEvents`, `streamEvents`,
  `logStorage`, `updateLogSettings`, `pruneLogs`, `clearAllLogs`; типы
  `DockerLogSession`, `DockerLogSessionsResponse`, `DockerContainerStats`,
  `DockerContainerNetworkStats`, `DockerEvent`, `DockerLogStorage`.
- `EngineController`: обёртки `containerLogSessions`, `containerLogText`,
  `streamContainerLogs`, `clearContainerLogs`, `clearAllContainerLogs`,
  `containerStats`, `streamContainerStats`, `recentEvents`, `streamEvents`,
  `logStorage`, `updateLogRetention`, `pruneLogsNow`. Для контейнеров, ещё
  не созданных в Docker, методы возвращают понятную ошибку 409.
