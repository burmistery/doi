# Proposal: Модель контейнера, политики перезапуска и автостарт (блок 1A)

## Why

Фронтенд готовит экраны создания/редактирования/деталей контейнера
(`docs/design/ui-requirements.md`, п. 4–7, 19), но бэкенд умел только образ,
команду, один порт и `/dev/shm`. Нужны полноценная модель контейнера, честный
inspect, политики перезапуска, автозапуск на контейнер, адрес привязки портов
для LAN, проверка занятости портов, переименование, удаление с томами,
пересоздание без потери томов и клон.

## What Changes

- Глобальный `containers.autoStart` удалён из конфига и кода; автозапуск —
  поле контейнера `autoStart` (`AutoStart` в Docker API, метка
  `stead.auto_start`, `ContainerConfig.autoStart`).
- `LocalContainer` расширен: `mounts`, `ports` (`hostPort?`, `containerPort`,
  `protocol`), `lanAccess`, `autoStart`, `restartPolicy` (`mode`, `maxRetries`),
  `memoryLimitMB`, `nanoCpus`, `user`, `privileged`, `labels`, `groupID`,
  `logConfig`; старые `containerPort`/`hostPort` сохранены для совместимости.
- `DockerAPIKit`: `CreateRequest.HostConfig` (монтирования, память, nanoCPUs,
  privileged, networkMode, extraHosts, logConfig), `user`/`labels`/`autoStart`,
  полный `inspectContainer`, `renameContainer`, `removeContainer(volumes:)`,
  `DockerPort.hostIP`.
- `stead-agent`: `CreateHostConfig` со всеми полями, значения образа по
  умолчанию, `GET /containers/<id>/json`, `POST /containers/<id>/rename`,
  `DELETE /containers/<id>?v=1` (тома удаляются, только если не заняты другим
  контейнером), `409` при занятом порте, политики перезапуска с попытками и
  backoff, `RestartCount` в inspect, привязка портов `0.0.0.0`/`127.0.0.1`.
- `EngineController`: `CreateHostConfig` из модели, `lanAccess` в адресе
  привязки и `hostfwd`, переоформление правила при смене LAN и после
  перезапуска, проверка конфликтов портов до старта, `renameContainer`,
  удаление с томами, `editContainer` (пересоздание без удаления томов),
  `cloneContainer`, `setContainerAutoStart`, `setContainerLanAccess`,
  отложенные удаления `removeVolumes` и переименования.
- `CatalogMerge` показывает в строке контейнера несколько портов, тома и
  автозапуск.
