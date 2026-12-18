# Design: Модель контейнера 1A

## Модель и хранение

`LocalContainer` сериализуется в текущем формате, но декодирование терпимо к
записям, сделанным до появления новых полей: обязательны только `id` и
`imageReference`, остальные поля получают значения по умолчанию из `init`
(`arguments`/`command`/`environment` — `[]`, `lanAccess`/`autoStart` — `false`,
`restartPolicy`/`logConfig` — умолчания, вложенные `ContainerMount`/
`PortMapping`/`ContainerRestartPolicy`/`ContainerLogConfig` — тоже с
умолчаниями). Старый одиночный порт `containerPort`/`hostPort` при отсутствии
`ports` переносится в `ports` (один TCP-порт). `RecipeContainer` остаётся
строгим. `ContainerPortRules` проверяет диапазоны,
дубли внутри контейнера, служебные порты телефона (2375–2377, порты Docker
API/контроля), протокол `tcp` и конфликты между контейнерами.

В Docker API уходит `HostConfig.Mounts` (именованные тома), `Memory`,
`NanoCpus`, `Privileged`, `NetworkMode`, `ExtraHosts`, `LogConfig`,
`RestartPolicy`, `PortBindings` с `HostIp` из `lanAccess`, а также `User`,
`Labels`, `AutoStart`.

В госте полная конфигурация хранится в метке containerd `stead.config`
(`ContainerConfig`) и в отдельных метках (`stead.auto_start`,
`stead.restart_max`, `stead.restart_count`, `stead.started_at`,
`stead.finished_at`, `stead.exit_code`, `stead.desired`). Поэтому inspect и
восстановление после перезапуска гостя не теряют настройки.

## Политики перезапуска

`finishTask` после выхода задачи вызывает `shouldRestartAfterExit`: `no` —
никогда; `on-failure` — только при ненулевом коде, пока число перезапусков
меньше `MaximumRetryCount` (0 — без ограничения); `always` и `unless-stopped`
— при любом коде. Явная остановка (`Stopping` или `Desired=stopped`) отменяет
перезапуск. Задержка — экспоненциальный backoff от 500 мс до 30 с.
`RestartCount` увеличивается перед перезапуском, пишется в метку и отдаётся
в inspect; ручной старт/автозапуск сбрасывают счётчик. Пока идёт ожидание,
состояние `restarting`, `State.Restarting = true`.

## LAN и hostfwd

`lanAccess=false` по умолчанию (в новых записях, рецептах и контейнерах из Docker API/групп) — порт на `127.0.0.1` (только iPhone);
`lanAccess=true` — на `0.0.0.0` (LAN и iPhone). Для контейнеров из API/групп
значение хранится в `lanAccessOverrides` (`id:<dockerID>`/`name:<имя>`),
`HostIP` из ответа Docker на телефон не влияет. `EngineController`
запоминает адрес привязки каждого проброшенного порта в
`forwardedBindAddresses`; при смене `lanAccess` старое правило
`tcp:<old>:<port>` снимается, новое `tcp:<new>:<port>-:<port>` добавляется, а
после перезапуска ВМ `hostfwd` собирается заново по живому списку
контейнеров.

## Редактирование и клон

`editContainer` принимает копию локальной записи (`containerDraft`), валидирует
её и пересоздаёт Docker-контейнер с тем же id записи: старый контейнер
удаляется `force=true, volumes=false` (именованные тома в
`/var/lib/stead/volumes` сохраняются), новая запись получает `state=pending` и
`dockerID=nil`, затем `syncWithDocker(onlyContainerID:)` создаёт контейнер с
новыми настройками; если контейнер работал, он запускается снова. При
выключенной ВМ старое удаление ставится в очередь `PendingDeletes` без
`removeVolumes`, а пересоздание выполняется при включении ВМ. `cloneContainer`
копирует настройки под новым именем, снимает публикацию портов (`hostPort=nil`,
чтобы не конфликтовать с оригиналом) и пока использует те же тома.
