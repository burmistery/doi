# api-compatibility

## ADDED Requirements

### Requirement: Интерактивный терминал и exec
Агент MUST реализовать `/containers/<id>/exec`, `/exec/<id>/start`
(включая hijack-поток и `Detach`), `/exec/<id>/resize`, `/exec/<id>/json`
и `/containers/<id>/attach`. `Tty`/`OpenStdin`/`Attach*` MUST учитываться
при создании и запуске контейнера.

#### Scenario: Выполнение команды
- **WHEN** клиент создаёт exec с `Cmd: ["echo","ok"]` и запускает его
- **THEN** поток содержит `ok`, а `GET /exec/<id>/json` отдаёт `Running:false`
  и `ExitCode:0`.

#### Scenario: Ресайз TTY
- **WHEN** клиент вызывает resize для активного exec
- **THEN** размер терминала задачи меняется без ошибки.

### Requirement: Операции с образами и системой
Агент MUST отдавать `/images/<name>/json`, `POST /images/<name>/tag`,
`GET /images/save` (OCI-архив), `POST /images/prune`, `POST /images/load`,
`GET /info`, `GET /system/df`, `POST /containers/<id>/pause|unpause|wait`,
`GET /containers/<id>/top` и `POST /containers/<id>/commit`.

#### Scenario: Тег и инспекция образа
- **WHEN** клиент ставит тег `local/app:v1` на существующий образ
- **THEN** `GET /images/local/app:v1/json` отдаёт размер, digest, слои и
  конфигурацию образа.

#### Scenario: Очистка неиспользуемых образов
- **WHEN** клиент вызывает `POST /images/prune`
- **THEN** агент удаляет образы без контейнеров и возвращает
  `SpaceReclaimed`.

### Requirement: Терминал в библиотеках и UI-слое
`DockerAPIKit` MUST давать потоковую сессию терминала (stdin, вывод,
resize, закрытие), а `EngineController` — публичные методы для интеграции
экрана терминала.

#### Scenario: Поток терминала
- **WHEN** UI вызывает `startTerminal` для контейнера
- **THEN** ввод уходит в процесс, вывод приходит замыканием, отмена
  закрывает exec и процесс завершается.
