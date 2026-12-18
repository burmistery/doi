# image-build

## ADDED Requirements

### Requirement: Сборка образа из Dockerfile-подмножества
Агент MUST реализовать `POST /build` с tar-контекстом и Dockerfile,
поддерживая `FROM` (локальный образ), `ENV`, `ARG`, `WORKDIR`, `COPY`,
`ADD`, `RUN`, `CMD`, `ENTRYPOINT`, `EXPOSE`, `LABEL`, `USER`, `VOLUME`.
Неподдерживаемые инструкции MUST возвращать 400 с понятным текстом.

#### Scenario: Сборка с RUN и COPY
- **WHEN** клиент отправляет контекст с `Dockerfile`
  (`FROM nginx:alpine`, `COPY index.html /usr/share/nginx/html/`)
- **THEN** создаётся образ с тегом, а файл присутствует в новом образе.

#### Scenario: Неподдерживаемая инструкция
- **WHEN** Dockerfile содержит `HEALTHCHECK`
- **THEN** агент отвечает 400 и не создаёт образ.

### Requirement: Сборка из приложения
`DockerAPIKit` и `EngineController` MUST предоставлять `buildImage` с
передачей контекста и прогрессом сборки, доступным для экрана `s-build`.

#### Scenario: Прогресс сборки
- **WHEN** UI запускает `buildImage(tag:dockerfile:context:)`
- **THEN** приложение получает обновления шагов сборки и итоговый id образа.
