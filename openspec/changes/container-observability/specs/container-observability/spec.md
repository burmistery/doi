# container-observability

## ADDED Requirements

### Requirement: Сеансы журнала контейнера
Агент MUST вести журнал каждого запуска контейнера отдельным сеансом в
`stateDir/containers/<id>/sessions`. Метаданные сеанса MUST содержать время
начала и конца, длительность, код выхода и признак прерывания. Список
сеансов MUST возвращаться через `GET /containers/<id>/logs/sessions`.

#### Scenario: Запуск создаёт новый сеанс
- **WHEN** контейнер запускается (в том числе после перезапуска политикой)
- **THEN** агент создаёт сеанс с новым номером, пишет вывод в его файл и
  показывает в списке `running=true`, `startedAt` и `logBytes`.

#### Scenario: Завершение фиксирует код выхода
- **WHEN** задача контейнера завершается с кодом `N`
- **THEN** метаданные сеанса получают `endedAt`, `durationMs` и `exitCode=N`.

#### Scenario: Падение гостя
- **WHEN** агент стартует и находит сеанс без `endedAt`
- **THEN** сеанс помечается `interrupted=true`, `exitCode=-1`, `endedAt=now`.

### Requirement: Чтение журнала без видимого лимита строк
`GET /containers/<id>/logs` MUST поддерживать `tail=all`, выбор сеанса
(`session=<N|latest|all>`), догрузку по `offset` и поток `follow=1`.

#### Scenario: Весь журнал
- **WHEN** клиент запрашивает `GET /containers/<id>/logs?tail=all`
- **THEN** агент отдаёт все строки выбранного сеанса, не ограничивая их 5000.

#### Scenario: Выбор сеанса
- **WHEN** клиент передаёт `session=<N>`
- **THEN** агент отдаёт журнал сеанса `N`; для несуществующего сеанса —
  404, для нечислового значения — 400.

#### Scenario: Follow переживает перезапуск
- **WHEN** контейнер остановлен и перезапущен в новом сеансе во время
  `follow=1` на `session=latest`
- **THEN** поток дописывает остаток старого сеанса и продолжает новый.

### Requirement: Очистка журналов
`DELETE /containers/<id>/logs` MUST очищать журнал контейнера; с параметром
`session=N` — только этот сеанс. Активный сеанс MUST обнуляться без удаления
из списка.

#### Scenario: Очистка одного сеанса
- **WHEN** клиент вызывает `DELETE /containers/<id>/logs?session=2` для
  завершённого сеанса
- **THEN** файл и метаданные сеанса удаляются, остальные сеансы остаются.

#### Scenario: Очистка всех журналов контейнера
- **WHEN** клиент вызывает `DELETE /containers/<id>/logs` у работающего
  контейнера
- **THEN** завершённые сеансы удаляются, файл активного сеанса
  обнуляется, а новые строки продолжают записываться.

### Requirement: Статистика контейнера
Агент MUST отдавать `GET /containers/<id>/stats` с памятью, CPU, сетью,
uptime и числом процессов в Docker-совместимой форме и с готовыми полями
Stead (`memory_usage_bytes`, `memory_limit_bytes`, `cpu_percent`,
`uptime_seconds`, `state`).

#### Scenario: Stats запущенного контейнера
- **WHEN** клиент запрашивает `GET /containers/<id>/stats?stream=0`
- **THEN** ответ содержит положительные `memory_usage_bytes`,
  `memory_limit_bytes`, `uptime_seconds`, `pids_stats.current` и сеть `eth0`.

#### Scenario: Потоковая статистика
- **WHEN** клиент запрашивает `stream=1`
- **THEN** агент пишет NDJSON-замеры примерно раз в секунду и закрывает
  поток после остановки контейнера.

### Requirement: Журнал событий движка
Агент MUST записывать события контейнеров (create, start, stop, die,
destroy, rename, error, logs-clear) и отдавать поток `GET /events`
(NDJSON Docker-формата с `since`, `until`, `filters`) и историю
`GET /_stead/events?limit=N`.

#### Scenario: История событий
- **WHEN** клиент запрашивает `GET /_stead/events?limit=100`
- **THEN** агент возвращает последние события JSON-массивом по порядку.

#### Scenario: Фильтр потока событий
- **WHEN** клиент запрашивает `/events?since=...&until=...&filters={"event":["start"]}`
- **THEN** агент возвращает только события с `Action=start` за указанный
  интервал и закрывает поток по `until`.

### Requirement: Автоочистка и лимиты журналов
Журналы MUST очищаться по возрасту (`logs.retentionDays`, по умолчанию 7)
и общему размеру (`logs.maxTotalMB`, по умолчанию 200), с возможностью
смены через `GET/POST /_stead/logs` (0 — без ограничения) и ручной очистки
`DELETE /_stead/logs` / `POST /_stead/logs/prune`. Активный сеанс MUST
ротироваться по размеру и не удаляться целиком. Отчёт MUST содержать
`totalBytes`, `sessionCount`, `freedBytes`.

#### Scenario: Смена настроек
- **WHEN** клиент отправляет `POST /_stead/logs` с `retentionDays=30` и
  `maxTotalBytes=500МБ`
- **THEN** настройки сохраняются в `stateDir/log-settings.json`, очистка
  выполняется сразу, ответ содержит новые значения и счётчики.

#### Scenario: Неверные настройки
- **WHEN** клиент отправляет отрицательный `retentionDays`
- **THEN** агент отвечает 400 и не меняет настройки.

#### Scenario: Очистка всех журналов
- **WHEN** клиент вызывает `DELETE /_stead/logs`
- **THEN** занятый журналами объём становится нулевым, а `freedBytes`
  показывает освобождённое место.
