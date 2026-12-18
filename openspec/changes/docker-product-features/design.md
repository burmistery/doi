# docker-product-features — design

## Тома и файлы

Тома — каталоги `/var/lib/stead/volumes/<имя>` на `data.img` (уже
монтируются как `MountSpec{Type:"volume"}`). Новые маршруты агента:

- `GET /volumes?filters=` — `{"Volumes":[DockerVolume],"Warnings":[]}`,
  `UsageData{Size,RefCount}`, `Mountpoint`, `CreatedAt`, `Labels`;
- `POST /volumes/create` `{Name,Labels}` — создать каталог;
- `GET/DELETE /volumes/<name>` — inspect/удалить (409 если используется
  контейнером, `force=1` разрешает);
- `GET /volumes/<name>/files?path=/` — `{"path","entries":[
  {name,path,isDir,size,mode,modifiedAt,symlink}]}`;
- `GET /volumes/<name>/files/content?path=/a/b&download=1` — содержимое
  (лимит 64 МиБ, `Content-Length`, `Content-Type`); `HEAD` — метаданные;
- `PUT /volumes/<name>/files/content?path=/a/b` — создать/перезаписать
  (`.part` + rename, атомарно);
- `POST /volumes/<name>/files/mkdir?path=/dir` — создать каталог;
- `POST /volumes/<name>/files/rename?from=&to=` — копирование/перемещение
  (`move=0` — копия);
- `DELETE /volumes/<name>/files?path=&recursive=1` — удалить файл/каталог.

Все пути нормализуются внутри корня тома: `..`, абсолютные пути и
симлинки, ведущие наружу, отклоняются. Загрузка — `PUT` с телом запроса.

## Сети/группы

`network.go` хранит сети в `stateDir/networks.json`. Встроенные `bridge`,
`host`, `none` всегда присутствуют; `bridge` — существующий мост `stead0`
(`config/stead.json`), пользовательские сети получают подсеть `172.21.N.0/24`
по порядку, мост `stgN`, шлюз `.1`. При создании сети агент поднимает мост
и iptables NAT/FORWARD; при удалении — убирает правила и каталог.

`managedContainer.NetMode` хранит имя сети (`bridge`, `host`, `none`,
пользовательское имя или имя группы). `ensureContainerNetworkLocked` создаёт
veth в нужный мост и выдаёт IP из подсети этой сети. После любого
изменения состава сети агент переписывает `/etc/hosts` всем контейнерам
сети: своё имя, имена и IP остальных контейнеров этой сети (для
остановленных — тоже, пока они не удалены). `resolv.conf` остаётся
`guestDNS` (внешний DNS через slirp), имена групп резолвятся через
`/etc/hosts`. `ExtraHosts` дополняет файл.

Docker API: `GET /networks`, `GET /networks/<name>`, `POST /networks/create`,
`DELETE /networks/<name>`, `POST /networks/<name>/connect`,
`POST /networks/<name>/disconnect`. Поддерживается одна сеть на контейнер
через `HostConfig.NetworkMode` или `NetworkingConfig.EndpointsConfig`;
подключение второй сети возвращает понятную ошибку 400, отключение
единственной — 409.

## Терминал и локальный API

- `/exec` создаёт процесс: `POST /containers/<id>/exec` с телом Docker
  (`Cmd`, `AttachStdin/Stdout/Stderr`, `Tty`, `Env`, `WorkingDir`, `User`).
  `POST /exec/<id>/start` с `Detach:false` отвечает `101 Switching Protocols`
  и после этого поток stdin/stdout/stderr (мультиплексирование Docker
  `8-byte header` для TTY=false, raw для TTY=true); `Detach:true` — 200.
  `POST /exec/<id>/resize?h=&w=` меняет размер TTY; `GET /exec/<id>/json`
  отдаёт `ID`, `Running`, `ExitCode`, `ProcessConfig`.
- Терминал контейнера — `containerd.Task.Exec` с `cio.WithStreams(stdin,
  stdout, stderr)`, `specs.Process{Args, Env, Cwd, Terminal}`; для TTY
  используется `cio.WithTerminal`. Отключение клиента убивает процесс по
  SIGKILL и закрывает IO.
- `POST /containers/<id>/attach` — attach к основному процессу (аналогичный
  поток), `POST /containers/<id>/pause|unpause`, `GET /containers/<id>/top`,
  `POST /containers/<id>/wait`, `POST /containers/<id>/commit` (снимок
  контейнера в образ).
- `/info`, `GET /system/df`, `/images/<name>/json`, `POST /images/<name>/tag`,
  `GET /images/save` (tar с `manifest.json` и OCI-слоями из content store),
  `POST /images/prune`, `POST /images/load` (принимает tar/OCI-архив и
  импортирует в containerd; для images.img основной путь остаётся iPhone).
- `EngineController`: `createExec/startTerminal` с потоковыми замыканиями,
  `terminalSession` (модель для UI), пауза, top, wait, commit, image
  inspect/tag/save/prune, system df/info.

## Сборка Dockerfile-подмножества

`POST /build?tag=<ref>&dockerfile=<path>` принимает tar-контекст (Docker
send-context) и тело/файл `Dockerfile` (или поле в tar). Парсер понимает
инструкции `FROM`, `ENV`, `ARG`, `WORKDIR`, `COPY`, `ADD` (локальные
файлы/каталоги/URL-архив tar/gzip), `RUN` (shell/exec), `CMD`,
`ENTRYPOINT`, `EXPOSE`, `LABEL`, `USER`, `VOLUME`. Сборка идёт над
снапшотом базового образа: каталог rootfs подготавливается containerd
snapshotter'ом, `RUN` выполняется задачей runc/crun в chroot/namespace
(через `containerd` task с rootfs базового образа), изменения фиксируются
`Diff`/`Commit` в новый снапшот, конфиг и манифест пишутся в content store,
образ регистрируется в `images` containerd с тегом. Multi-stage, build-cache,
`HEALTHCHECK`, `SHELL`, `ONBUILD` в первой версии не поддерживаются и
возвращают понятную ошибку 400. `EngineController.buildImage(tag:dockerfile:context:onProgress:)`
передаёт контекст через `DockerTransport.upload` / `sendFile`, отдаёт
прогресс в `BuildProgress`.

## Дополнительно

- **Текстовый рецепт** (`Sources/SteadCore/ContainerRecipe.swift`):
  `ContainerRecipe.encode(to:)` — компактный `stead1:` + zlib/base64url JSON
  (без секретов: env со значением-секретом по имени маскируется/вырезается
  по флагу; по умолчанию секреты не включаются), `parse(from:)` —
  принимает полный и компактный формат, возвращает ошибки с позицией;
  `ContainerRecipe` описывает контейнер, группу, тома, порты, env, команду,
  лимиты, `lan`.
- **Диагностика** (`Sources/SteadCore/Diagnostics.swift`): сбор файлов
  (engine log, sessions, status JSON, build/version, device model) в
  `DiagnosticsBundle` и ZIP-писатель без внешних зависимостей; CRC32,
  central directory; `EngineController.makeDiagnosticsBundle()`.
- **Ресурсы** (`Sources/SteadCore/ResourcePlanner.swift`): `memoryMB`
  из `os_proc_available_memory()` (iOS) с запасом под буферы/раскладку,
  шаг 512 МБ, минимум 1024, максимум конфигурации; `cpus` =
  `ProcessInfo.activeProcessorCount`, 2…8; `EngineController` применяет
  при старте и публикует `plannedMemoryMB`, `plannedCPUs`, `swapMB`.
  Swap в госте: `guest/agent/swap.go` создаёт/подключает swap-файл на
  `data.img` (`config.guest.swapMB`, по умолчанию 4096, до 8192 по месту),
  `mkswap`/`swapon` при загрузке, лог выбранного размера.
- **Диск и снимок**: `StateDisk.resize(to:)` расширяет sparse `data.img`;
  агент по `POST /_stead/resize` (или control-команде) запускает
  `resize2fs /dev/vdb`; `EngineController.extendDataDisk(toGB:)`,
  `recreateGoldenSnapshot()`, `resetEngine()` с отчётом освобождённых байт.
- **Каталог Docker Hub** (`Sources/SteadCore/DockerHubCatalog.swift`):
  клиент `hub.docker.com/v2/repositories/...` с кэшем в `stateDir`
  (`catalog-cache.json`, TTL 24 ч), офлайн-фолбэк, статические категории;
  `EngineController.catalogCategories`, `loadCatalog(category:refresh:)`.

## Проверка

- `go test ./...` в `guest/agent` (новые unit-тесты: пути томов, файловые
  операции, IPAM/подсети, hosts-файл, парсер Dockerfile, exec/attach
  хелперы).
- `swift test` в `.packages/DockerAPIKit`, `./scripts/test.sh --fast`,
  `./scripts/test.sh`, `./scripts/ios.sh build`.
- `scripts/test-docker-e2e.py` — сценарии томов/файлов, сетей/имён,
  exec, images inspect/tag/save/prune, system df, build простого образа;
  всё, что требует устройства, честно помечается в `tasks.md`.
