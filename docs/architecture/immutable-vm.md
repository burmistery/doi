# Immutable Alpine VM и состояние на стороне iOS: анализ и план

- Дата: 2026-12-14
- База: `origin/develop`, коммит `5447e9d`
- Задача: `t_d26b7a0a` (инвентаризация) → `t_04a12e9a` (проект под целевую
  архитектуру владельца: ephemeral VM, образы с iPhone read-only в Docker без
  копирования, контейнеры в сбрасываемом rw-слое; только исследование и документ)
- Метод: чтение кода и артефактов дерева, разбор поставляемой `libqemu-aarch64-softmmu.dylib`,
  распаковка `rootfs.tar.zst`/`initramfs-virt` из `~/.cache/stead/guest`, разбор
  `dockerd`/`containerd` и `/etc/containerd/config.toml` из `rootfs.tar.zst`.
  `qemu-system-aarch64` на Linux-хосте не установлен (`command not found`), поэтому
  `-device help` не запускался и живого `guest-smoke.sh`/монтирования 9p не было;
  возможности проверены по самому dylib (символы и строки), по гостевому образу и
  его конфигу. Живого прогона на iPhone в этой задаче не было — это `qa`/этап 2.

## Что есть сейчас

> **Решение от 2026-12-15 (PR #74):** доставка образов с iPhone — **ISO 9660
> (level 3) + Joliet на read-only virtio-blk** (`Store/oci.iso`,
> `-drive ...,if=virtio,format=raw,readonly=on`). **9p/VirtFS не используется**:
> смонтированная 9p-шара блокирует миграцию (`savevm`/`migrate`), поэтому путь
> удалён из `shim.c`, Swift и `guest/init`. Подробности и сравнение вариантов —
> в разделе [«Образы и снимки: совместимость»](#образы-и-снимки-совместимость).

### 1. Слои данных

| Что | Где | Кто хозяин | Примечание |
| --- | --- | --- | --- |
| Системный образ | `Library/Application Support/Guest/guest.img` — распакован из `guest.img.zlib`, ext4 2 ГиБ (`scripts/prepare-guest.sh:30`) | сборка приложения | имена и штамп: `Sources/SteadCore/Engine/GuestDisk.swift:23-25`, распаковка: `App/Sources/Stead/GuestImage.swift:76` |
| Диск данных | `.../Guest/docker-data.img` — разреженный ext4 16 ГиБ (`scripts/prepare-guest.sh:31`, `data.img.map.json` `"size": 17179869184`) | `dockerd`/`containerd` изнутри гостя | `GuestImage.swift:181`, константа `GuestDisk.swift:24`; защищён от сброса (`GuestDisk.swift:33`) |
| OCI-хранилище образов | `.../Application Support/Store/oci/{oci-layout,index.json,blobs/sha256/<hex>}` | приложение | `App/Sources/Stead/ImageStore.swift:26`, `Sources/SteadCore/OCI/ImageLayout.swift:109` |
| Плоский список образов | `Store/images.json` | приложение | `Sources/SteadCore/OCI/ImageCatalog.swift` |
| Каталог томов | `Store/volumes/` | приложение | создаётся (`ImageStore.swift:34,44`), но в `develop` нигде не монтируется: в `shim.c` нет `-virtfs` |
| Метаданные контейнеров/сервисов | `Guest/custom-services.json`, `Guest/bindings.json`, `Guest/ports.json` и т. п. | приложение | `App/Sources/Stead/CustomServiceStore.swift:8,16`, `AppModel.swift:4829` |
| Снимок ВМ | `savevm`/манифест | приложение | диск данных в снимок не входит: `snapshot=off` у `id=data` (`App/Sources/QEMUShim/shim.c:777`) |

Системный rootfs уже переводится в read-only после старта службами: `/tmp` и `/var/log` —
tmpfs, `/var/lib/containerd` — симлинк на диск данных, `/etc/resolv.conf` — симлинк в `/run`
(`guest/build.sh`, `guest/init/stead-lockdown`). То есть **системный образ уже почти
иммутабелен**, но весь исполняемый и изменяемый слой Docker пока лежит внутри ext4
`docker-data.img`.

### 2. Образы на iPhone: скачивание, дедупликация, импорт

- **Скачивание без движка**: `RegistryClient` тянет манифест и блобы по OCI Distribution API;
  блобы — сжатые слои и конфиги как пришли из реестра. `ImageLayout`:
  - `storeBlob` и `adopt` кладут файл `blobs/sha256/<hex>` атомарно (tmp + rename), при занятом
    digest второй файл не создаётся — дедупликация по content digest бесплатна
    (`ImageLayout.swift:186,209`);
  - `index.json` пишется атомарно во временный файл и rename (`ImageLayout.swift:283` и ниже);
  - `reachableDigests` обходит манифест/конфиг/слои, поэтому `removeImage` удаляет только
    блобы, на которые больше не ссылается ни один образ (`ImageLayout.swift:283`).
- **Импорт в Docker**: `AppModel.runImport` (`AppModel.swift:6362`) собирает
  `docker-archive` из OCI-layout во временный файл `Store/oci/tmp/import-*.tar`
  (`makeImportArchive`, `AppModel.swift:6615`, `DockerArchive.write`,
  `Sources/SteadCore/OCI/DockerArchive.swift:67`): `manifest.json` + `<hex>/json` +
  `<hex>/layer.tar`, слои не распаковываются и не пересжимаются. Затем
  `QEMUEngineHost.importImage` (`QEMUEngineHost.swift:590`) → `DockerClient.loadImage` →
  `POST /images/load` (`Sources/SteadCore/Docker/Client.swift:328`) через
  `hostfwd` `127.0.0.1:<dockerPort>` → `socat` в гостя (`:2375`) → `/var/run/docker.sock`.
  После ответа демона проверяется `docker image inspect`; при старте среды очередь
  недостающих образов запускает `importQueuedImagesAtEngineStart` (`AppModel.swift:6630`).
- После успешной загрузки в Docker **блобы из `Store/oci` сейчас не удаляются**: удаление
  блобов есть только в явном удалении образа (`deleteStoredImage`, `AppModel.swift:3559`).
  Это расхождение с ADR 0011 («блобы — транзит»), но факт текущего кода: образ может
  занимать место дважды (сжатые блобы на iOS и распакованные слои в `docker-data.img`).
- Замеренные в карточках/журналах времена `docker load` — **95–450 с** на образ; в коде
  есть разбивка по этапам (`Sources/SteadCore/OCI/ImageImportTimings.swift`): сборка архива,
  передача, распаковка демоном, проверка. Причина времени — не сеть, а связка «передача
  через slirp/loopback (`docs/benchmarks/spike-tci.md`: 21–22 Мбит/с) + распаковка и
  контрольные суммы слоёв под TCI».

### 3. Конфигурация QEMU сейчас

`App/Sources/QEMUShim/shim.c:766-836` запускает:

- `-M virt -cpu max -accel tcg,thread=single -smp N -m M` — только TCI-интерпретатор;
- два диска: `if=virtio,format=raw,cache=writeback` — `id=root` (`guest.img`) и
  `id=data` (`docker-data.img`, `snapshot=off`) (`:772-777`);
- сеть: `-netdev user,...,hostfwd=tcp:127.0.0.1:P-:2375,hostfwd=tcp:127.0.0.1:P+2-:2376`
  и `-device virtio-net-pci,netdev=net0` (`:780-782,815-816`);
- при наличии `Store/oci.iso` — третий диск:
  `-drive file=<oci.iso>,if=virtio,format=raw,readonly=on,id=images` (ISO 9660 +
  Joliet, гость монтирует его в `/mnt/steadimg`);
- `-kernel`, `-initrd`, `-append "console=ttyAMA0 root=/dev/vda rw loglevel=7"`,
  `-display none`, `-serial file:...`, `-L <bios>`, `-qmp tcp:127.0.0.1:...`,
  опционально `-incoming file:...`, `-no-reboot` (`:791-836`).

**Ни `-virtfs`, ни `-fsdev`, ни virtiofs-устройств в `shim.c` нет.** 9p/VirtFS
не используется: он блокирует миграцию, пока смонтирован; принят ISO 9660+Joliet
на ro virtio-blk — см. раздел [«Образы и снимки: совместимость»](#образы-и-снимки-совместимость).
Других пробросов ФС в гостя сейчас не существует.

### 4. Гость: initramfs, OpenRC и stead-*

- `guest/build.sh` собирает Alpine 3.25 с `docker` 29.10.2, `containerd` 2.4.3, `runc` 1.6.0,
  `openrc`, `socat`, `zstd`, `util-linux`, `e2fsprogs`, `linux-virt`, `mkinitfs`.
- initramfs грузит `virtio_blk` и `ext4`, монтирует `/dev/vda` и делает `switch_root`.
- `guest/init/stead-data` делает `e2fsck -p /dev/vdb` (при ошибке `-fy`), затем монтирует
  `/dev/vdb` в `/var/lib/docker`; при отказе r/w-монтаж запрещается.
- `guest/init/stead-docker` отдельно поднимает `containerd`, ждёт его сокет (до 900 с),
  затем запускает `dockerd --containerd /run/containerd/containerd.sock`, повторяя попытки
  и печатая этапы в `console.log`.
- `stead-agent` — `socat TCP-LISTEN:2375 ... UNIX-CONNECT:/var/run/docker.sock`;
  `stead-control` — `socat TCP-LISTEN:2376 ... EXEC:/usr/local/bin/stead-control-handler`,
  обработчик понимает единственную команду `sync` (хост зовёт его перед паузой/снимком);
  `stead-lockdown` переводит `/` в ro; `stead-status` пишет диагностику в консоль.

## Проверенные возможности QEMU/ядра

### Как проверялось

1. `App/Frameworks/libqemu-aarch64-softmmu.dylib` (189 421 488 байт, sysroot
   `Sysroot-ios-tci-arm64`, QEMU 10.0.12 — строка `QEMU emulator version 10.0.12`):
   `llvm-nm`, `strings`, точечный `llvm-objdump` по символу `_qemu_fsdev_add`.
2. `~/.cache/stead/guest/rootfs.tar.zst` и `initramfs-virt`: состав пакетов
   (`/lib/apk/db/installed`), `/lib/modules/7.3.8-0-virt/modules.dep`, бинарники.
3. `App/Sources/QEMUShim/shim.c` и `guest/init/*` — что реально передаётся в QEMU сейчас.
4. `qemu-system-aarch64` на Linux-хосте отсутствует, живого `-device help` не было.

### QEMU 10.0.12 (наша iOS-сборка, TCI)

**Есть (символы/строки в dylib, не только упоминания в help):**

- `virtio-9p-pci` и `virtio-9p-device`: `_do_qemu_init_virtio_9p_pci_register`,
  `_do_qemu_init_virtio_9p_register`, `_virtio_9p_class_init`, `_virtio_9p_device_realize`.
- `fsdev`/`-virtfs local`: `_qemu_fsdev_add` (реальная реализация: читает `id`,
  `fsdriver`, проверяет `fsdev: No id specified`/`No fsdriver specified`, ищет драйвер),
  `_fsdev_init_func`, `_get_fsdev_fsentry`, `_qemu_fsdev_opts`, `_qemu_virtfs_opts`;
  строки `-virtfs local,path=...,mount_tag=...,security_model=mapped-xattr|mapped-file|passthrough|none`,
  `9p-local.c`, `9P2000.L`, `9p2000.u`. То есть **`-virtfs local` и `virtio-9p-pci` в
  сборке присутствуют**; это in-process 9p-сервер, отдельный демон не нужен.
- virtio-блочные/сетевые/прочие устройства: `virtio-blk-pci`, `virtio-net-pci`,
  `virtio-scsi-pci`, `virtio-serial-pci`, `virtio-balloon-pci`, `virtio-rng-pci`,
  `virtio-gpu-pci`, `virtio-crypto-pci`, `virtio-iommu-pci`, `virtio-snd-pci`.

**Нет (проверено символами и строками):**

- **virtiofs отсутствует**: нет `vhost-user-fs`, `virtio-fs-pci`, `virtio-fs-device`,
  `virtiofs` ни в символах, ни в строках dylib.
- Нет `vhost-user-blk` как устройства (`_vhost_user_blk*` символов нет; встречаются только
  строки-имена в тексте).
- Нет `virtiofsd`: в `App/`, `~/.cache/stead/engine`, `~/sysroot-work/sysroot-iOS-TCI-arm64`
  файла/бинарника `virtiofsd` не найдено. Для virtiofs нужен отдельный `virtiofsd`-процесс
  и vhost-user-устройство; в нашей сборке нет ни того, ни другого.
- Живое монтирование 9p в госте на iPhone не проверялось: в `shim.c` `-virtfs` не
  передаётся, в `guest/init` нет `mount -t 9p`.

### Гостевое ядро и userspace

Alpine 3.25, `linux-virt` 7.3.8-r0, модули `7.3.8-0-virt`:

- В rootfs `/lib/modules/7.3.8-0-virt/kernel/` есть:
  - `fs/9p/9p.ko.gz`, `net/9p/9pnet.ko.gz`, `net/9p/9pnet_virtio.ko.gz`,
    `net/9p/9pnet_fd.ko.gz`; в `modules.dep`: `9p → 9pnet → netfs`, `9pnet_virtio → 9pnet`;
  - `fs/fuse/fuse.ko.gz`, `fs/fuse/virtiofs.ko.gz`, `fs/fuse/cuse.ko.gz`;
  - `fs/overlayfs/overlay.ko.gz`;
  - `fs/erofs/erofs.ko.gz`;
  - `fs/nfs/nfs.ko.gz`, `nfsv3.ko.gz`, `nfsv4.ko.gz` (и зависимости `lockd`, `sunrpc`);
  - `fs/netfs/netfs.ko.gz`.
- В initramfs лежат `virtio_blk`, `ext4`, `fuse`, `virtiofs`, `overlayfs`; **9p и erofs в
  initramfs не попали**. Загружать их можно `modprobe` из rootfs после `switch_root`
  (`/sbin/modprobe -> ../bin/kmod` есть), но на устройстве это ещё не проверено.
- Userspace образа: **нет** `stargz-snapshotter`, `nydus-snapshotter`/`nydusd`,
  `fuse3`/`fusermount3`, `erofs-utils`/`mkfs.erofs`, `ctr`. Есть `dockerd` 29.10.2,
  `containerd` 2.4.3, `runc` 1.6.0. В `/etc/containerd/config.toml` снапшоттер
  `overlayfs`; в бинарниках `containerd` есть встроенные плагины erofs
  (`io.containerd.snapshotter.v1.erofs`, `io.containerd.differ.v1.erofs`), в `dockerd`
  встречаются строки про containerd-snapshotter и `stargz-snapshotter/estargz`, но
  демонов-снапшоттеров, FUSE-утилит и инструментов создания erofs-слоёв в образе нет.
- Модули 9p/fuse/overlay/erofs/nfs — модули, а не встроены в ядро; добавление 9p-томов
  или erofs потребует явного `modprobe` в init-скрипте (и проверки на устройстве).

### Docker 29 и containerd 2.4.3 в образе (проверено по бинарникам и конфигу)

- `dockerd` 29.10.2 содержит строку «`"containerd-snapshotter" is now the default
  and no longer needed to be set`»: хранилище образов по умолчанию — **containerd
  image store** (не старый graphdriver). `dockerd` запускается с
  `--containerd /run/containerd/containerd.sock` (`guest/init/stead-docker`), то есть
  использует standalone `containerd` 2.4.3 из образа.
- `/etc/containerd/config.toml` (сгенерирован `containerd config default`):
  `version = 4`, `root = '/var/lib/containerd'`, `state = '/run/containerd'`;
  `io.containerd.cri.v1.images.snapshotter = 'overlayfs'`;
  `io.containerd.metadata.v1.bolt.content_sharing_policy = 'shared'`;
  `io.containerd.snapshotter.v1.overlayfs.root_path = ''` (значит, каталог снапшотов
  по умолчанию — внутри root); плагины `io.containerd.snapshotter.v1.erofs`,
  `io.containerd.differ.v1.erofs`, `io.containerd.mount-handler.v1.erofs` включены.
  Отдельной секции `[plugins.'io.containerd.content.v1.content']` в конфиге по
  умолчанию нет: content store — локальный (плагин `plugins/content/local`,
  `NewStore`/`NewLabeledStore`), его каталог — стандартный
  `<root>/io.containerd.content.v1.content` с `blobs/sha256/<hex>` и `ingest/`;
  метаданные — boltdb `<root>/io.containerd.metadata.v1.bolt/meta.db`.
- В `containerd` есть строки `update not supported on immutable content store` и
  `readonly must be true while mount image`, но **настраиваемого read-only content
  store в конфиге нет** (в `config.toml` секции content store нет, ключей
  `readonly`/`shared` для content plugin в бинарнике не найдено). «Подключить
  OCI-каталог как content store» штатной опцией нельзя — можно только смонтировать
  каталог/оверлей поверх пути content store.
- В `containerd` есть плагин снапшоттера `overlayfs` с полем `root_path` (его можно
  вынести на другой диск), а вот **отдельного «внешнего lowerdir» у snapshotter
  нет**: overlayfs-снапшоттер отдаёт lowerdir только из собственных каталогов
  снапшотов.
- В образе **нет `ctr`** (пакеты `containerd`, `docker*` есть, бинарника `ctr` в
  rootfs нет). Значит, для посева записей образов в containerd нужен либо пакет с
  `ctr`, либо свой маленький helper, либо API движка — в этапах это отдельная
  работа.

### Что явно не поддерживается (по результатам проверки, не по предположениям)

1. **virtiofs в текущем движке** — устройства `vhost-user-fs`/`virtio-fs` в dylib нет,
   `virtiofsd` в бандле/кэше/сискруте нет. Использовать virtiofs сейчас нельзя.
2. **Чтение ext4 с iOS** — iOS не умеет читать `guest.img`/`docker-data.img`; содержимое
   этих файлов доступно только гостю.
3. **Docker напрямую из OCI-layout** — движок читает только свой store и
   `POST /images/load`; прямого «смонтируй OCI-layout как склад» нет.
4. **OverlayFS/containerd metadata на 9p** — overlayfs требует xattr/whiteouts/атомарных
   rename, containerd держит metadata в bolt DB (mmap, flock, single-writer); 9p не даёт
   надёжной POSIX-семантики для этого. В `develop` это уже зафиксировано как причина
   держать `/var/lib/docker` на блочном диске (ADR 0010/0011).
5. **Lazy pulling «из коробки»** — ни stargz-snapshotter, ни nydus-snapshotter, ни FUSE3,
   ни erofs-utils в Alpine-образе нет; стандартные образы из реестра не являются
   eStargz/Nydus; containerd в гостевом конфиге использует overlayfs.
6. **9p сейчас не подключён** — `-virtfs` не передаётся, тома `Store/volumes/` не
   монтируются; это только план/следующие этапы.
7. **Управление контейнерами без демона** — создать/запустить/остановить/удалить
   контейнер, exec, логи, сеть без `dockerd` невозможно (процесс и namespace живут в ядре
   Linux-гостя); на iOS можно хранить только определения/тома/образы и метки на удаление.

## Целевая архитектура

Требование владельца (дословно):

> - **QEMU + Alpine + Docker всегда неизменяемы**: выключили ВМ — состояние ВМ
>   сброшено, внутри не осталось ни образов, ни контейнеров.
> - **Docker-образы хранятся, скачиваются и управляются на iPhone** (при выключенной
>   ВМ). В Docker они «как-то монтируются» **без копирования**, чтобы ускорить
>   (live-режим через overlayfs): подключили — образы появились в `docker images`
>   сразу, без `docker load`.
> - **Контейнеры (метаданные + writable layers) — в отдельном rw-слое/образе**,
>   который накладывается поверх Alpine. Удалили слой — пропали контейнеры в Docker,
>   но определения остались на iPhone, и их легко пересоздать.

Ниже — разложение этой картины на слои и что для каждого нужно. Это **проект**:
код приложения/гостя по этому документу не менялся, рекомендация и этапы — к
утверждению.

### Три слоя (и что именно эфемерно)

| Слой | Что в нём | Где живёт | Что при выключении ВМ | Что при «сбросить контейнеры» |
| --- | --- | --- | --- | --- |
| **Базовый (система)** | Alpine, `dockerd`, `containerd`, `guest/init`, модули ядра | `guest.img` (ext4, virtio-blk) | не меняется никогда; корень монтируется ro (целевое — ro с загрузки или overlay с tmpfs-верх) | не трогается |
| **Образы** | OCI-манифесты/конфиги/слои, `index.json`, дедуп по digest | iPhone `Store/oci/` и `Store/oci.iso`; в гость — **read-only** через virtio-blk (ISO 9660+Joliet); 9p/VirtFS не используется (блокирует миграцию); в VM — только эфемерный content store и записи containerd | всё эфемерное внутри ВМ (tmpfs) исчезает; образы остаются на iPhone | образы остаются на iPhone; после старта снова видны в Docker |
| **Контейнеры (rw-слой)** | containerd metadata (`meta.db`), снапшоты/upperdir'ы контейнеров, `/var/lib/docker` (containers, volumes, networks, buildkit) | `docker-data.img` (ext4, virtio-blk, `snapshot=off`) | **сохраняется**, пока файл не удалён: это отдельный накладываемый слой, а не состояние ВМ | **удаляется**: контейнеров в Docker нет; определения и тома-каталоги на iPhone — целы |
| **Определения и тома пользователя** | сервисы, порты, привязки, папки с данными | iPhone: `custom-services.json`, `bindings.json`, `ports.json`, `adopted-volumes.json`, `Store/volumes/` | не меняются | не меняются; контейнеры пересоздаются из определений по запуску |

Ключевая граница: **«внутри ВМ» не хранит ни одного образа и ни одного
контейнера, кроме как в отдельном сбрасываемом rw-слое**. Образы — данные iPhone,
подключённые read-only; состояние Docker/containerd — в rw-слое (tmpfs для
эфемерного image store + `data.img` для контейнеров). Выключение ВМ сбрасывает
всё эфемерное (память, root, tmpfs, content store); rw-слой контейнеров живёт
отдельно и стирается явной командой, после чего Docker пуст по контейнерам, а
образы при следующем старте снова приходят с iPhone.

### Что для этого уже есть и чего не хватает

**Есть (проверено по коду/артефактам):**

1. iOS-склад образов: `Store/oci/{oci-layout,index.json,blobs/sha256/<hex>}` с
   атомарной записью (tmp+rename), дедупом по digest (`ImageLayout.storeBlob/adopt`)
   и удалением только недостижимых блобов (`reachableDigests`/`removeImage`);
   `Store/images.json` — плоский список; `Store/volumes/` — каталоги томов.
2. Определения контейнеров на iPhone: `custom-services.json` (имя, образ, env,
   порты, тома, команда, опции), `bindings.json` (`containerID` + отпечаток
   настроек), `ports.json`, `adopted-volumes.json`; `startService` уже создаёт
   контейнер заново, если привязки нет или контейнера нет в списке движка.
3. Гость: `guest.img` — ext4, после старта `stead-lockdown` переводит `/` в ro,
   `/tmp` (64 МБ) и `/var/log` (16 МБ) — tmpfs; `/var/lib/docker` — ext4 на
   `docker-data.img` (virtio-blk, `snapshot=off`); `/var/lib/containerd` сейчас
   симлинк на `/var/lib/docker/containerd`.
4. Docker 29.10.2 в образе уже использует **containerd image store** (см.
   «Проверенные возможности»): содержимое образов адресуемо по digest в content
   store containerd, а не в старом `overlay2/`.
5. В сборке QEMU 10.0.12 есть `virtio-9p-pci` и `fsdev`/`-virtfs local`
   (in-process 9p-сервер); в Alpine-образе есть модули `9p`, `9pnet`,
   `9pnet_virtio`; в ядре есть `overlayfs`, `erofs`, `fuse`.

**Не хватает (объём работ — в этапах):**

1. **`-virtfs` в `shim.c` нет**; 9p ни разу не монтировался; модули 9p в
   initramfs не попали (нужен `modprobe` из rootfs после `switch_root`).
2. **virtiofs в сборке отсутствует** (`vhost-user-fs`/`virtio-fs` в dylib нет,
   `virtiofsd` нет) — сейчас единственный проброс ФС это 9p.
3. **Content store containerd не умеет read-only внешний каталог**: нужен overlayfs
   с lowerdir = OCI-блобы с 9p (ro) и upperdir = локальный tmpfs; это не
   настройка конфига, а монтирование в гостевом init.
4. **Посева записей образов нет**: containerd надо сообщить «образ <тег> → манифест
   <digest>» без копирования слоёв; в образе нет `ctr`, своего helper'а нет.
5. **Сброс `docker-data.img` не оформлен**: сейчас диск защищён от сброса
   (`GuestDisk.protectedNames`), кнопки/сценария «сбросить контейнеры» нет,
   сверки устаревших `bindings.json` после сброса нет.
6. **Определения и тома на iPhone не переживают сброс**: определения уже JSON'ы,
   но `createVolume` создаёт docker-том в `data.img`, а не каталог в
   `Store/volumes`; проброса `Store/volumes` в контейнер (9p rw) пока нет.

Что из этого — этап 1, что — 2–5, расписано в «Этапах». Ниже — сравнение
вариантов «образы видны Docker без копирования».

## Сравнение вариантов

Оценка «доступно» — по нашей сборке QEMU 10.0.12 и Alpine 3.25 на 14.12.2026.
Времена — **расчётные оценки** (живого замера нет, `qemu-system-aarch64` на
хосте отсутствует): сегодня `docker load` одного образа идёт **95–450 с**
(передача через slirp 21–22 Мбит/с + распаковка/контрольные суммы под TCI).
«Время до 2 образов в `docker images`» — от `docker отвечает` до ответа
`GET /images/json` с обоими тегами; замер обязателен в этапе 2.

| Вариант | Как монтируется | POSIX-операции для containerd | `bolt` / single-writer | Время до 2 образов в `docker images` | Риски целостности | Доработки: iOS / гость | Вердикт |
| --- | --- | --- | --- | --- | --- | --- | --- |
| **1. Content store на ro-шаре + посев записей** | `Store/oci` → 9p ro (`-virtfs local,readonly=on`) → lowerdir overlayfs поверх `/var/lib/containerd/io.containerd.content.v1.content`; upper/work — tmpfs (или локальный диск) | блобы: open/stat/read/pread (mmap не нужен), readdir с d_type с ro-lower; запись: mkdir, create, write, fsync, rename `ingest/`→`blobs/sha256/`, unlink — только на upper; hardlink/xattr/chmod для блобов не требуются | bolt на ro/9p **нельзя** (mmap + flock + single-writer); записи образов создаются в локальном `meta.db` через API containerd (или `ctr`), не правкой файла | **~3–15 с** (читаются только манифест+конфиг, килобайты; 2 записи в bolt); слои не читаются | overlayfs с lower на 9p не проверен; xattr на tmpfs-upper; ожидания Docker к записям (namespace `moby`, labels) не проверены; целостность блобов на 9p | iOS: политика склада/GC, мало кода; гость: `-virtfs`, `modprobe`/mount 9p, раскладка/оверлей, helper посева, `ctr` в образ | **взять механизм 1 — часть варианта 4** |
| **2. Предраспакованные слои как lowerdir** (деревья слоёв или stargz/erofs на iPhone) | ro-каталог с деревьями слоёв → 9p; либо erofs-образ через loop | snapshotter `overlayfs` **не имеет настройки внешнего lowerdir**: только свои `snapshots/<id>/fs`; посев его bolt-метаданных вручную хрупок; деревья на 9p не дают xattr/uid/gid/hardlink/whiteout; run-чтения с 9p медленные | bolt локальный; но нужно синтезировать записи snapshotter'а (недокументированно, версионно) | ~3–15 с, **если** удастся посеять снимки; первый запуск без распаковки, но каждый файл контейнера — 9p-запрос под TCI | несоответствие метаданных snapshotter'а; нет xattr/прав на 9p; iOS не умеет `mkfs.erofs`/xattr/uid; место: распакованные деревья ~2–3× от сжатого (100 МБ образ ≈ 250–350 МБ на iPhone, erofs + выравнивание) | iOS: большой (распаковка/упаковка/xattr/квоты) или невозможный для erofs; гость: свой snapshotter/патч или ручной посев | **отвергнуть сейчас**; вернуться, только если этап 2 покажет, что распаковка доминирует, и найдётся способ готовить erofs не на iPhone |
| **3. Lazy pulling (stargz / Nydus / erofs)** | FUSE-снапшоттер (`fusermount3`, `/dev/fuse`) или nydusd; erofs через loop; сеть к реестру | FUSE-демон на каждый page fault; xattr/права — через FUSE; erofs требует готовых erofs-слоёв | bolt локальный; снапшоттер-демон — второй эмулируемый процесс | **десятки секунд–минуты** до первого запуска (загрузка чанков по сети/9p под TCI) + подъём демона; для произвольных образов из реестра без переупаковки не работает | нет компонентов в образе (`stargz/nydus`, `fuse3`); стандартные образы не lazy; FUSE под TCI медленный и ест RAM (jetsam при 2048 МБ); интернет вместо склада iPhone | большой: бинарники/конфиги/переупаковка образов; гость: FUSE/erofs, снапшоттер | **отвергнуть на текущем этапе** |
| **4. Гибрид (рекомендуется): immutable root + content store overlay + `data.img` только для контейнеров/volumes** | корень `guest.img` ro (+ tmpfs для `/tmp`, `/var/log`, `/run`); `Store/oci` → 9p ro (lowerdir content store); upper content store — tmpfs; containerd metadata/snapshots и `/var/lib/docker` — ext4 на `data.img` (virtio-blk, rw, сбрасываемый) | контейнеры/снапшоты/тома — полноценная ext4: rename, hardlink, xattr (`security.capability`, `trusted.overlay.*`), chmod/chown, mknod, mmap, flock — всё поддерживается; образы-блобы — только чтение с ro-lower | `meta.db` локально на ext4, один писатель — containerd гостя; посев записей образов через API при старте (идемпотентно) | **~3–15 с** после `docker отвечает`; после сброса rw-слоя — снова ~3–15 с, без импорта и сети; первый запуск контейнера — распаковка слоёв из ro-блобов в ext4 (замер) | tmpfs-upper ест RAM (ограничить размер); overlayfs lower на 9p; когерентность склада, пока ВМ запущена; потери docker-томов при сбросе | iOS: средний (склад/GC, сброс, сверка, предупреждения); гость: средний (`-virtfs`, 9p, раскладка/оверлей, посев, сброс) | **принять** |
| **4б. Только immutable root + сбрасываемый `data.img`, без overlay content store** | как сейчас (`docker load`), плюс сброс диска | всё на ext4 | локально | 2×95–450 с (как сейчас `docker load`) — цели «сразу без load» не даёт | те же риски `load`; два места хранения | малый: iOS (сброс/сверка), гость (формат при старте) | **этап 1 (база), затем замена механизмом 1 в этапе 2** |

### 1. Content store containerd на read-only шаре

**Как монтируется.** `Store/oci` (каталог с `oci-layout`, `index.json`,
`blobs/sha256/<hex>`) пробрасывается одним
`-virtfs local,path=<Store/oci>,mount_tag=stead-oci,security_model=none,readonly=on`
в `shim.c` (virtio-9p-pci + in-process `fsdev local` в dylib есть; в госте
`modprobe 9pnet_virtio` и `mount -t 9p -o ro,version=9p2000.L,msize=...`).
В гостевом init поверх пути content store создаётся overlayfs:
`lowerdir=/mnt/stead-oci` (раскладка `blobs/sha256` у OCI layout совпадает с
раскладкой content store; `index.json`/`oci-layout` для content store просто
лишние файлы), `upperdir`/`workdir` — на tmpfs (эфемерно) или на диске.
Другие каталоги containerd (`io.containerd.metadata.v1.bolt`,
`io.containerd.snapshotter.v1.overlayfs`) остаются локальными.

**POSIX для containerd.** Content store читает блобы через open/stat/read/pread
(`plugins/content/local.readerAt` — `file.ReadAt`, mmap не нужен), проверяет
размер; новые блобы пишутся в `ingest/`, затем атомарный `rename` в
`blobs/sha256/`; удаление — unlink/whiteout в upper. Hardlink/xattr/chmod для
самого content store не требуются (это простые файлы; права/метки — в bolt).
Lock-файлы content store и ingest живут на upper (tmpfs/ext4), где `flock`
настоящий; на ro-lower блокировок нет. Overlayfs нужен d_type от readdir
lower-ФС и xattr на upper.

**Bolt и single-writer.** `meta.db` (bolt) использует mmap, `flock` и
единственного писателя; его нельзя открыть read-only с 9p и нельзя
копировать/править с iOS. Записи образов (`reference → target digest`) создаёт
сам containerd в namespace `moby` по запросу через свой сокет: на старте helper
читает `index.json` с 9p, проверяет наличие манифеста и конфига в content store
и создаёт/обновляет запись образа. Байты слоёв при этом не пишутся вовсе.
Прямая правка bolt (как и «предсозданный `meta.db`» с iOS) — отвергается:
версия схемы/банок зависит от версии containerd и это single-writer.

**Время.** Оценка: 2 образа — чтение двух манифестов/конфигов (единицы–десятки
КБ) + создание 2 записей + ответ `GET /images/json` ≈ **3–15 с** после
«docker отвечает» (нужен замер; сейчас 2×`docker load` = 190–900 с). Первый
`docker run` всё равно распаковывает слои в снапшоттер на локальный диск —
это отдельное время (десятки–сотни секунд под TCI), его замеряем отдельно.

**Риски.** overlayfs с lower на 9p в нашей сборке не проверен; xattr на
tmpfs-upper; неясно, какие именно labels/имена ждёт Docker 29 от записей
containerd (проверяется тестом `docker images`/`inspect`/`run`); целостность
блобов на 9p (не обрезаны ли, совпадает ли sha256) и когерентность, пока iOS
меняет `Store/oci`. Доступно: 9p в QEMU и ядре есть, но не смонтирован;
для overlayfs понадобится верх с xattr (tmpfs или ext4).

**Доработки.** iOS: почти ничего технически (склад уже OCI-layout; нужна
политика «не удалять блобы после load», GC только без работающей ВМ и без
удаления используемых блобов). Гость: `-virtfs` в `shim.c`, `modprobe`+mount 9p,
раскладка `/var/lib/containerd` с overlay content store, helper посева (или
`ctr` в образе — его сейчас нет), обработка ошибок с fallback на `docker load`.

### 2. Предварительно распакованные слои как lowerdir

**Идея.** На iPhone держать не только сжатые OCI-блобы, но и распакованные
деревья слоёв; в госте монтировать ro-каталог(и) через 9p и подставить как
lowerdir контейнера (или erofs-образы через loop). Это убрало бы распаковку
при запуске.

**Что мешает.** (а) `containerd` overlayfs-снапшоттер не умеет брать внешний
lowerdir: он строит `lowerdir` из собственных `snapshots/<id>/fs` под
`root_path`; настройки «вот тебе каталог слоя на 9p» нет (проверено по
`config.toml` и бинарнику: есть только `root_path` и `mount_options`).
Посев записей снапшоттера в `meta.db` вручную — недокументированно, версионно
и требует знать внутренние ключи снимков; писать в bolt с iOS нельзя, а внутри
гостя это тот же хрупкий обход API. (б) Распакованное дерево на 9p не
сохраняет нормально xattr (`security.capability`), владельцев/права,
whiteout'ы/hardlink'и; каждый `open` файла контейнера — 9p-запрос под TCI,
запуск и работа контейнера будут медленными. (в) iOS не умеет создавать
erofs-образы (`mkfs.erofs` — ELF-бинарник, его нет в образе и на iOS его не
запустить); erofs-снапшоттер в containerd и `erofs.ko` в rootfs есть, но
готовых erofs-слоёв из обычных образов реестра взять неоткуда. (г) Место:
распакованные деревья обычно в **2–3 раза** больше сжатых блобов (текст/JSON
до ~5×, уже сжатые данные ~1×) плюс выравнивание; 2 образа по 100 МБ сжатых —
это ~0,5–0,7 ГБ на iPhone вместо 200 МБ, дубли слоёв между образами частично
снимаются дедупом по digest, но деревья всё равно надо поддерживать и чистить.

**Вердикт.** Сейчас отвергнуть: нет штатного способа «узнать о слоях без
ingest» у containerd, цена в iOS и в хрупкости snapshotter-метаданных высокая.
Возвращаться только как к кэшу после этапа 2, если замер покажет, что
распаковка — основной остаток времени, и если появится способ готовить
erofs/распакованные слои (например, однократная конвертация в госте с
сохранением на iPhone — это уже копия один раз, но не на каждый старт).

### 3. Lazy pulling (stargz / Nydus / erofs)

**Что требуется.** Для stargz — `containerd-stargz-grpc` (снапшоттер-демон),
`fuse3`/`fusermount3`, `/dev/fuse`, поддержка FUSE в ядре (модуль `fuse.ko`
в rootfs есть), и образы, переупакованные в eStargz. Для Nydus — `nydusd` и
`nydus-snapshotter`, конвертация образов. Для erofs — слои в erofs-формате
(их ещё надо создать), `erofs.ko` (есть), loop-устройства; differ
`io.containerd.differ.v1.erofs` умеет конвертировать при распаковке, но это
та же распаковка/копия, а не lazy.

**Почему не сейчас.** В образе нет ни одного из этих компонентов (нет
`stargz-snapshotter`, `nydus-snapshotter/nydusd`, `fuse3`, `mkfs.erofs`).
Стандартные образы в реестре — обычный tar+gzip, не eStargz/Nydus/erofs;
lazy на них не включается без переупаковки. Образы по целевой картине уже
скачаны целиком на iPhone — lazy pull по сети противоречит offline-хранилищу,
а чтение чанков с 9p под TCI не быстрее чтения блоба. FUSE-демон — ещё один
эмулируемый процесс и page-fault'ы, при фиксированных 2048 МБ это прямой
риск jetsam. **Отвергнуть**; erofs-снапшоттер держать в уме как возможный
путь только при готовых erofs-слоях (см. вариант 2).

### 4. Гибрид (рекомендуемый): immutable root + образы с iPhone + rw-слой контейнеров

**Монтирование.**
- `guest.img` — корень ro (сейчас `stead-lockdown` делает `remount,ro`; цель —
  не писать в него вообще; `/tmp`, `/var/log`, `/run` — tmpfs).
- `Store/oci` — 9p ro (`-virtfs local,readonly=on`) в `/mnt/stead-oci`.
- `/var/lib/containerd` — tmpfs (или несколько tmpfs-точек): content store
  `io.containerd.content.v1.content` — overlayfs (`lowerdir=/mnt/stead-oci`,
  `upperdir`/`workdir` в tmpfs); `io.containerd.metadata.v1.bolt` и
  `io.containerd.snapshotter.v1.overlayfs` — bind/symlink на ext4 `data.img`.
- `/var/lib/docker` — ext4 `data.img` (virtio-blk, rw, `snapshot=off`):
  containers, volumes, networks, buildkit, состояние dockerd.
- Сброс rw-слоя = удалить/пересоздать `docker-data.img` (явной командой с
  подтверждением; гость при старте форматирует пустой диск, как уже умеет
  `stead-data` при отсутствии сигнатуры).

**POSIX.** Контейнеры, распакованные слои, тома и `meta.db` живут на настоящей
ext4: rename, hardlink, symlink, xattr, chmod/chown, mknod, mmap, flock — как
требует overlayfs snapshotter и bolt. Read-only часть (content store blobs) —
только чтение с 9p, без xattr/hardlink. Overlayfs для content store имеет
upper на tmpfs/ext4.

**Bolt / single-writer.** `meta.db` — локальный (ext4 `data.img`), открывает
только `containerd` гостя. Посев записей образов при каждом старте: если
запись уже есть — пропуск (идемпотентно); после сброса `data.img` — создаются
заново из `index.json` с iPhone, без копирования слоёв.

**Время.** 2 образа в `docker images`: оценка **3–15 с** после «docker
отвечает»; после сброса и перезагрузки — столько же. Распаковка слоёв при
первом `docker run` — из ro-блобов в ext4, без сети и `docker load`; замер в
этапе 2. Сброс rw-слоя и повторный подъём — без повторной загрузки с iPhone.

**Риски.** tmpfs-upper для content store ест RAM (нужен предел размера,
например 64–128 МБ; большие `docker pull` в гостя не рассчитаны — образы
скачиваются на iPhone); overlayfs lower на 9p; когерентность при изменении
`Store/oci` во время работы ВМ; потери named/anonymous томов в `data.img` при
сбросе (пользовательские данные — в `Store/volumes`, этап 4).

**Доработки.** iOS: политика склада/GC, кнопка сброса с подтверждением и
предупреждением о томах, сверка `bindings.json` и статусы; `shim.c` — один
`-virtfs`; гость: `modprobe`/mount 9p, раскладка `/var/lib/containerd` с
overlay и bind'ами, helper посева, подгрузка `ctr`/helper'а, порядок служб
(сначала `stead-data`, потом containerd/seed, потом dockerd).

### 5. «Удалили rw-слой — контейнеры исчезли, определения на iPhone остались»

**Где хранятся определения.** Уже на iPhone:
- `Guest/custom-services.json` (`CustomServiceStore`) — имя, образ, env,
  порты, тома, команда, опции сервиса;
- `Guest/bindings.json` — `containerID` + `fingerprint(service)` (привязка
  сервиса к контейнеру); после сброса id недействителен;
- `Guest/ports.json`, `Guest/adopted-volumes.json` — запомненные порты и
  записи о томах;
- `Store/volumes/<имя>/` — папки с данными (каталоги iPhone);
  `Store/oci/` + `Store/images.json` — образы.

**Что происходит при сбросе.** `data.img` удалён/пуст → в Docker нет ни
контейнеров, ни rw-слоёв, ни docker-томов, ни сети; при старте сбрасываются
и записи containerd о контейнерах/снапшотах (они были в `data.img`). Образы
из `Store/oci` доступны (этап 2+ — сразу через overlay/посев; этап 1 — через
`docker load`). `dockerd` начинает с чистым `/var/lib/docker`.

**Сверка при старте (что дописать).**
1. После `docker отвечает` получить `GET /containers/json?all=1`; для каждой
   записи `bindings[serviceID]`: если `containerID` отсутствует в списке —
   привязку удалить/пометить устаревшей, не пытаться стартовать/инспектировать
   этот id.
2. Не создавать и не запускать контейнеры автоматически: определение остаётся
   в списке со статусом «остановлен / нет в Docker»; `startService` при нажатии
   «Запустить» уже создаёт контейнер заново из `CatalogService` и перезаписывает
   `bindings` (ветка «привязки нет / контейнера нет» — `AppModel.swift:4430+`);
   в журнале «создаю контейнер … из …».
3. Контейнеры в Docker без определения (сироты) не удалять молча — показывать
   (как в ADR 0011); после сброса их нет.
4. Тома: `createVolume` сейчас создаёт docker-том в `data.img` (и
   `automaticVolumeBindings` тоже) — **они исчезают при сбросе**. Пользовательские
   тома (папки) должны быть каталогами `Store/volumes/<имя>/` на iPhone,
   проброшенными в контейнер (9p rw, этап 4) — они переживают сброс. Перед
   сбросом показывать список docker-томов, которые будут потеряны, и требовать
   подтверждение; пустой/явно подтверждённый сброс — только по команде, никогда
   автоматически (инвариант ADR 0009/0011 «не удалять данные молча»).
5. Если пользователь создал контейнер с named volume, а образ всё ещё
   объявляет `VOLUME` — после сброса том пересоздастся пустым; интерфейс
   должен честно сказать это до сброса.

**Доработки.** iOS: пункт «Сбросить контейнеры» с подтверждением и списком
потерь; сверка привязок/статусов; в перспективе перенос пользовательских
томов в `Store/volumes`; никаких изменений в `custom-services.json` при
сбросе. Гость: форматирование пустого `data.img` при старте (уже есть
`blkid`-ветка в `stead-data`; `stead-data` должен принимать «пустой диск» как
новый слой, а не ошибку), пересоздание структуры каталогов; helper посева
образов.

## Рекомендация

**Однозначная рекомендация: вариант 4 (гибрид) с механизмом варианта 1.**

- **Неизменяемый базовый слой.** `guest.img` — только чтение (никогда не пишется:
  root ro, `/tmp`/`/var/log`/`/run` — tmpfs; проверка sha256 до/после прогона).
  Выключили ВМ — вся эфемерная часть (память, root, tmpfs, эфемерный image
  store) исчезла.
- **Образы — данные iPhone, а не ВМ.** `Store/oci` (OCI Image Layout, дедуп
  блобов по digest, GC по достижимости) — единственный канонический склад
  образов. В гость он попадает **read-only** одним `-virtfs` (virtio-9p,
  `readonly=on`): virtiofs в сборке QEMU нет и `virtiofsd` нет, поэтому 9p —
  единственный доступный транспорт; его нужно включить и проверить на живом
  госте в этапе 2.
- **Образы видны Docker без `docker load`.** В госте content store containerd
  (`/var/lib/containerd/io.containerd.content.v1.content`) — это overlayfs:
  `lowerdir` = смонтированный ro OCI-каталог (раскладка `blobs/sha256`
  совпадает), `upperdir`/`workdir` = tmpfs (эфемерно). При старте helper
  (API containerd или `ctr`, которого пока нет в образе) читает `index.json`
  и создаёт записи образов в namespace `moby`, ссылающиеся на уже видимые
  манифест/конфиг; **байты слоёв не копируются**. Docker 29 уже работает с
  containerd image store по умолчанию — `docker images` показывает образы
  сразу; `docker run` распаковывает слои из ro-блобов по требованию уже в
  локальный rw-слой (это отдельный, честно измеряемый шаг).
- **Контейнеры — в сбрасываемом rw-слое.** `docker-data.img` (virtio-blk ext4,
  `snapshot=off`) держит `meta.db` containerd, снапшоты/upperdir'ы и
  `/var/lib/docker` (containers, volumes, networks, buildkit). Корень,
  content store и записи образов в нём не нужны (образы пересоздаются с
  iPhone каждым стартом). Сброс — только явная команда с подтверждением:
  файл удаляется/пустеет, гость форматирует его при старте; в Docker нет
  контейнеров; **определения и папки-тома на iPhone целы**, контейнеры
  пересоздаются из определений при запуске (существующая ветка `startService`).
- **Сверка и честность.** При старте устаревшие `bindings.json` (id, которого
  нет в движке) сбрасываются; контейнеры не запускаются и не пересоздаются
  молча; статусы «нет Docker / остановлен / запущен / ошибка»; предупреждение
  перед сбросом о docker-томах, которые исчезнут (пользовательские данные —
  в `Store/volumes`, 9p rw, этап 4).
- **Порядок внедрения.** Этап 1 (сейчас, без 9p и без смены движка) — склад
  OCI на iPhone как канонический (не транзит), immutable root, сбрасываемый
  rw-диск контейнеров, сверка/статусы. Этап 2 — `-virtfs` ro + overlay content
  store + посев: образы в `docker images` без `docker load`. Затем этап 3 —
  полный целевой режим (сброс контейнеров, образы возвращаются сами), этап 4 —
  тома-каталоги на iPhone, этап 5 — только по замеру/условиям входа.

Схема целевого состояния:

```
iPhone (Store/, Guest/*.json)                    Гость Alpine (root ro, эфемерный image store)
  Store/oci: index.json + blobs/sha256/<hex> ── 9p ro ──► /mnt/stead-oci
  images.json, custom-services.json,                    │ overlayfs lowerdir
  bindings.json, ports.json, adopted-volumes.json       ▼
  Store/volumes/<имя>/ ── 9p rw (этап 4) ───────►  /var/lib/containerd/
                                                      io.containerd.content.v1.content  (tmpfs upper; образы видны, без копий)
  QEMU (TCI)                                          io.containerd.metadata.v1.bolt   ─┐
    virtio-blk guest.img (ro, система)                io.containerd.snapshotter.v1.overlayfs ─┤ data.img (ext4, rw, сбрасываемый)
    virtio-blk docker-data.img (rw, контейнеры)   ◄───────────────────────────────────────┘  /var/lib/docker
    virtio-9p — Store/oci ro (этап 2), Store/volumes rw (этап 4)
    virtio-net slirp + hostfwd Docker API
```

**Почему не другие:**

- **Не «вариант 1 отдельно».** Content store на ro-шаре без гибрида оставляет
  образы и контейнеры в одном `data.img`: сброс диска уносит и то, и другое,
  а выключение ВМ не сбрасывает image store (он на диске). Механизм 1 ценен
  именно внутри варианта 4.
- **Не «вариант 4б» (immutable root + сброс, но `docker load`).** Это только
  этап 1: он не даёт «образы появились в `docker images` сразу без `docker load`»
  (остаётся 95–450 с на образ) и держит копию слоёв внутри ВМ.
- **Не вариант 2 (предраспакованные слои как lowerdir).** У overlayfs-снапшоттера
  containerd нет внешнего lowerdir; посев его bolt-метаданных хрупок и
  версионен; деревья на 9p ломают xattr/права/whiteout'ы и медленны в работе;
  iOS не умеет делать erofs (`mkfs.erofs` — ELF, не запускается на iOS); место
  на iPhone растёт в 2–3 раза. Возврат — только после замера этапа 2 и при
  появлении способа готовить распакованные/erofs-слои вне iPhone.
- **Не вариант 3 (lazy pull stargz/Nydus/erofs).** В образе нет ни одного
  компонента (FUSE3, stargz/nydus-снапшоттеров, `mkfs.erofs`); стандартные
  образы не lazy; сеть противоречит offline-складу iPhone; FUSE-демон под TCI
  медленный и ест RAM при фиксированных 2048 МБ (jetsam).
- **Не virtiofs сейчас.** Устройств `vhost-user-fs`/`virtio-fs` в dylib нет,
  `virtiofsd` нет — это отдельная задача сборки движка; до неё 9p и fallback
  на текущий `POST /images/load` при любой ошибке 9p/посева.
- **Не data-root на 9p, не «полностью stateless ВМ без диска».** Overlayfs и
  bolt требуют полноценной POSIX-ФС (xattr, mmap, flock); 9p для этого
  непригоден, а без rw-диска контейнеры и их rw-слои негде держать. `data.img`
  остаётся, но его роль сужается до сбрасываемого слоя контейнеров.

## Этапы

Порядок: этап 1 — база без 9p и без изменения QEMU (чтобы текущее хранилище не
сломалось и офлайн-управление стало честным); этап 2 — образы в Docker без
`docker load`; этап 3 — полный целевой режим сбрасываемого rw-слоя; этап 4 —
тома-каталоги на iPhone; этап 5 — опциональные ускорения/новый транспорт только
после чисел. В каждом этапе — измеримые критерии; числа под TCI снимаются на
машине с `qemu-system-aarch64` (Linux-смоук) или на устройстве (`qa`), потому
что `qemu-system-aarch64` на хосте разработки сейчас не установлен.

### Этап 1 (сейчас, без 9p и без ломки текущего хранилища). Канонический OCI-склад, immutable root, сбрасываемый слой контейнеров

Что делать:
1. **OCI Image Layout на iPhone — канонический источник образов.** Зафиксировать
   в спеке/ADR: `Store/oci` — постоянный склад (не «транзит»: блобы после
   загрузки в Docker не удаляются), дедуп по digest (`ImageLayout.storeBlob/adopt`
   уже не создаёт второй файл), `removeImage`/`reachableDigests` удаляют только
   недостижимые блобы; GC — только при выключенной ВМ (или без используемых
   блобов); `images.json` согласован с `index.json`. Скачивание/удаление/список —
   без движка (уже есть; починить расхождение ADR 0011 «транзит» → «склад»).
2. **Неизменяемый root гостя.** Закрепить и проверить: `/` после старта — `ro`,
   `/tmp`/`/var/log` — tmpfs, `guest.img` не меняется за прогон; всё изменяемое —
   на `docker-data.img` и в tmpfs. Цель — не писать в root вообще (проверка
   sha256 `guest.img` до/после).
3. **Сбрасываемый rw-диск контейнеров.** Явная команда «Сбросить контейнеры»
   (с подтверждением; никогда не автоматически): удалить/обнулить
   `docker-data.img`; гость при старте форматирует пустой диск (как уже умеет
   `stead-data` по `blkid`). Определения и `Store/volumes` не трогаются.
4. **Сверка после сброса/старта.** Устаревшие `bindings.json` (id, которого нет
   в `GET /containers/json?all=1`) сбрасываются/игнорируются; контейнеры не
   создаются и не запускаются молча; статус определения — «остановлен / нет в
   Docker»; запуск пересоздаёт контейнер из `CatalogService` (существующая ветка
   `startService`). Образы на этом этапе доставляются временно прежним
   `POST /images/load` (из канонического `Store/oci`); **отсутствие `docker load`
   — ближайший следующий шаг (этап 2)**.
5. **UI/предупреждения.** Перед сбросом показать, какие docker-тома
   (`createVolume`/`automaticVolumeBindings` в `data.img`) будут потеряны;
   пользовательские данные — в `Store/volumes` (этап 4). Статусы без выдуманных
   состояний.

Измеримые критерии успеха:
1. **Дедуп и GC:** два образа с общим слоем → в `Store/oci/blobs/sha256` один
   файл слоя (число файлов и суммарный размер меньше суммы образов на размер
   общего слоя; тест `ImageLayoutTests`); удаление одного образа не удаляет
   общий блоб, удаляет только его уникальные блобы; после успешного `load`
   блобы остаются (канонический склад), повторный `docker load` не требуется
   для списка на iPhone при выключенном движке.
2. **Immutable root:** `sha256sum guest.img` до и после прогона (старт движка →
   `docker load` образа → создание/запуск/остановка контейнера) совпадает;
   внутри гостя `grep ' / ' /proc/mounts` содержит `ro`, `touch /stead-test`
   завершается ошибкой; меняется только `docker-data.img` (и tmpfs).
3. **Сброс rw-слоя:** при выключенном движке есть 2 сервиса с контейнерами и
   файл в `Store/volumes/<имя>/` (sha256 зафиксирован); выполняем «Сбросить
   контейнеры» → после старта `GET /containers/json?all=1` пуст (0
   контейнеров); `custom-services.json`, `bindings.json`, `ports.json`,
   `adopted-volumes.json` побайтно целы; файл в `Store/volumes` с тем же
   sha256; нажатие «Запустить» создаёт контейнер заново (в журнале «создаю
   контейнер … из …»), сетевых запросов в реестр нет; повторный сброс
   идемпотентен; без явной команды диск не сбрасывается (тест + проверка
   `GuestDisk.protectedNames`/нового флага).
4. **Сверка привязок:** после сброса устаревшие `bindings[*].containerID`
   отсутствуют в `bindings.json` или игнорируются; контейнеры-сироты (если появились) не удаляются молча; `./scripts/test.sh` — `Executed N tests, with
   0 failures`; `./scripts/guest-smoke.sh` (на машине с qemu) доходит до
   `docker отвечает`.
5. **Откат:** revert коммитов этапа; схема хранения/пути `Store/oci`,
   `custom-services.json`, `Store/volumes` не изменились; `shim.c` не изменён
   (`git diff -- App/Sources/QEMUShim` пуст).

### Этап 2 (после этапа 1). Образы с iPhone видны Docker без `docker load`

Что делать: добавить в `shim.c` (за флагом) один
`-virtfs local,path=<Store/oci>,mount_tag=stead-oci,security_model=none,readonly=on`;
в госте — `modprobe 9pnet_virtio` (и `9p`/`9pnet`), монтаж `9p` read-only в
`/mnt/stead-oci`. Перестроить раскладку `/var/lib/containerd` в гостевом init:
content store `io.containerd.content.v1.content` — overlayfs с
`lowerdir=/mnt/stead-oci`, `upperdir`/`workdir` на tmpfs (с ограничением
размера); `metadata.v1.bolt` и `snapshotter.v1.overlayfs` — на `data.img`
(ext4). Добавить в образ `ctr` (пакета/бинарника нет) или свой минимальный
helper, который после готовности containerd-сокета читает `/mnt/stead-oci/index.json`
и создаёт/подтверждает записи образов в namespace `moby` (только манифест/конфиг;
идемпотентно; при отсутствии блоба — пропуск образа с записью в консоль). При
любой ошибке 9p/overlay/посева — fallback на текущий `POST /images/load`, среда
всё равно стартует. Проверить `docker images`, `docker image inspect`, `docker run`
(распаковка слоёв из ro-блобов в ext4 `data.img`).

Измеримые критерии успеха:
1. **9p ro:** в госте (Linux-смоук/устройство) `mount | grep stead-oci` — тип
   `9p`, опция `ro`; запись в `/mnt/stead-oci/...` завершается ошибкой
   (`EROFS`/`EACCES`); `sha256sum` манифеста, конфига и одного слоя совпадает с
   digest из `index.json`, размеры совпадают; при снятом `-virtfs` гость всё
   равно доходит до `docker отвечает` (fallback).
2. **Без `docker load`:** образ скачан на iPhone при выключенной ВМ; после
   старта движка в `docker-api.log`/журнале нет `POST /images/load` и нет
   запросов в реестр за слоями; `GET /images/json` содержит оба тестовых образа
   с правильными именами/тегами/digest; время от строки `docker отвечает` до
   ответа со обоими образами — **≤15 с** (три прогона, замер и фактические числа
   в журнал; ориентир: было 2×95–450 с при `load`).
3. **Нет копирования слоёв при посеве:** прирост занятого места на rw-слое
   (`data.img`) и в tmpfs-upper за время посева **≤1 МБ на образ**; в upper
   content store нет файлов с digest'ами слоёв (перечислить
   `find <upper> -type f`); счётчики чтения 9p показывают только манифест/конфиг
   (единицы–десятки КБ на образ); байты слоёв не записываются (сверка по
   `/proc/diskstats` гостя до/после посева или по счётчику helper'а).
4. **Запуск из ro-блобов:** `docker run` тестового образа (например 100 МБ,
   5 слоёв) доходит до готовности контейнера; время первого запуска (чтение с
   9p + распаковка в ext4) записано (три прогона) и **не хуже** текущего полного
   `docker load + run` более чем на 10%; сетевых запросов к реестру нет;
   `docker image inspect` совпадает по config/digest.
5. **Цена для ВМ:** время до `docker отвечает` не выросло более чем на 10%;
   RSS QEMU/гостя не вырос более чем на 64 МБ (замер на Linux-смоуке/в журнале);
   `./scripts/test.sh` — `Executed N tests, with 0 failures`;
   `./scripts/guest-smoke.sh` зелёный; откат — снять `-virtfs`/флаг, вернуть
   `docker load`.

### Этап 3 (после этапа 2). Полный целевой режим: сброс rw-слоя убирает контейнеры, образы возвращаются сами

Что делать: развести состояние окончательно — эфемерная часть (tmpfs: content
store upper и записи образов в `meta.db`, если выбран tmpfs-вариант) пересоздаётся
каждым стартом, а `docker-data.img` держит только контейнеры (Docker
`containers/`, `volumes/`, `networks/`, `buildkit/`, снапшоты и `meta.db` или
его контейнерная часть); после сброса диска посев образов из `Store/oci`
восстанавливает `docker images` без импорта и без сети; `stead-data` принимает
пустой диск; привязки сверяются. Обновить спеку/ADR под целевую раскладку.

Измеримые критерии успеха:
1. После «Сбросить контейнеры» и холодного старта с образом на iPhone:
   `GET /images/json` снова содержит оба образа **≤15 с** после `docker отвечает`,
   в журнале 0 `POST /images/load`, 0 сетевых запросов в реестр;
   `GET /containers/json?all=1` пуст; определения и файлы `Store/volumes` целы
   (sha256 до/после совпадает); запуск сервиса пересоздаёт контейнер (в журнале
   «создаю контейнер … из …»).
2. Внутри ВМ после выключения/сброса нет образов: `du` tmpfs-upper content store
   после посева ≤1 МБ на образ, в upper нет файлов слоёв; `data.img` после
   сброса не содержит слоёв/контейнеров; при следующем старте всё снова из
   `Store/oci`.
3. Три цикла «сброс → старт → образы ≤15 с → запуск контейнера → остановка» без
   ошибок в `console.log`/журнале; RAM QEMU ≤ +64 МБ к эталону этапа 2;
   `./scripts/test.sh` (0 failures) и `./scripts/guest-smoke.sh` зелёные.
4. Откат: снять режим сброса/посева флагом, вернуть `data.img` со всем
   data-root (этап 1).

### Этап 4 (после этапа 3). Тома-каталоги на iPhone (9p rw) и сохранность данных при сбросе

Что делать: один `-virtfs` на `Store/volumes` (rw), монтаж в
`/mnt/stead-volumes`; контейнер получает том bind-монтированием каталога с
iPhone; создание/удаление каталога тома — на iOS (при выключенном движке или
остановленном контейнере); том не копируется в `data.img`. Пользовательские
тома переживают сброс rw-слоя; docker-тома в `data.img` явно помечены как
удаляемые при сбросе.

Измеримые критерии успеха:
1. Контейнер записывает файл в `/mnt/stead-volumes/<имя>/...`; файл с тем же
   sha256 виден в `Store/volumes/<имя>/...` на iPhone; после остановки и
   повторного старта контейнера/движка и после сброса rw-слоя файл на месте.
2. Матрица операций на 9p-томе: create/read/write/append/rename/delete —
   проходят; chmod/chown, symlink, hardlink, xattr, `flock`/`fcntl`, SQLite —
   результат каждого зафиксирован в документе/тесте; при неподдержке — явное
   ограничение, запасной путь — named volume на `data.img` (но он умирает при
   сбросе, о чём сказано в UI).
3. 20 циклов «записать 10 МБ → прочитать → сверить sha256» без потерь;
   удаление каталога тома при выключенном движке освобождает место;
   `./scripts/test.sh` и `guest-smoke.sh` зелёные; ошибка монтирования 9p не
   блокирует старт (тома недоступны, движок готов), откат — снять `-virtfs`.

### Этап 5 (отложено, только по условиям входа). Предраспакованные/erofs-слои, lazy pull, virtiofs

**Условия входа (все обязательны):** этапы 2–3 дали числа, и распаковка слоёв
при первом запуске контейнера — основной остаток времени (например, >30% от
времени до готовности контейнера или >60 с на тестовом образе 100 МБ); для
virtiofs — в новой сборке `libqemu-aarch64-softmmu.dylib` есть
`vhost-user-fs`/`virtio-fs` и в бандле есть запускаемый на iOS `virtiofsd`;
для erofs/предраспакованных слоёв — найден способ готовить их вне iPhone
(например, однократная конвертация в госте с сохранением на iPhone) и есть
`mkfs.erofs`/снапшоттер; для stargz/nydus — компоненты в образе и переупакованные
образы. Пока условий входа нет — этап не начинать.

**Критерий успеха после входа:** на одном тестовом образе (100 МБ, 5 слоёв)
время до готовности контейнера меньше базового (этап 2/3) **не менее чем на
30%**; рост RSS QEMU **не более 64 МБ**; объём чтения/записи по счётчикам IO
объяснён и не превышает выбранный бюджет; матрица POSIX (rename/hardlink/
xattr/chmod/mmap/flock) и целостность (sha256) проходят; иначе этап закрывается
как отклонённый с числами замера.

## Риски

1. **Jetsam и память (фиксированные 2048 МБ).** Ресурсы гостя в приложении
   зафиксированы: `GuestResources.fixedMemoryMB = 2048`, 2 vCPU; при этом
   проверенная граница — 1024 МБ (с 1536 МБ система убивала приложение,
   см. `Localization.swift`, `MemoryBudget.swift`; после jetsam память
   уменьшается не более 2 попыток — `t_85030b5f`). Любой tmpfs-upper (content
   store), 9p-кэш страниц, лишний FUSE/snapshotter-демон увеличивают RSS и
   приближают jetsam. Меры: ограничить tmpfs-upper (64–128 МБ), не распаковывать
   слои в tmpfs (снапшоты — только на ext4 `data.img`), измерять RSS QEMU на
   каждом этапе (порог +64 МБ), не добавлять демоны без замера; при jetsam —
   откат флага.
2. **Производительность эмуляции (TCI).** Один поток интерпретатора; сеть
   slirp 21–22 Мбит/с; `docker load` 95–450 с; каждый syscall 9p и page fault
   FUSE — дорогие переключения. «Образы видны сразу» не означает «контейнер
   стартует сразу»: первый `docker run` читает сжатые слои с 9p и распаковывает
   их в ext4 — это может занять десятки–сотни секунд. Критерии этапов 2–3
   требуют замера (`≤15 с` до `docker images`, время до готовности контейнера не
   хуже текущего `load + run` более чем на 10%); при провале — fallback на
   `POST /images/load` флагом.
3. **Версии containerd и предсозданные метаданные.** Docker 29.10.2
   (`containerd-snapshotter` по умолчанию) + containerd 2.4.3 + конфиг
   `/etc/containerd/config.toml`; `meta.db` — bolt с mmap/flock и одним
   писателем. Нельзя готовить `meta.db`/бакеты на iOS и нельзя править bolt
   мимо containerd: схема зависит от версии, а гонка с containerd ломает БД.
   Посев — только через API containerd внутри гостя, идемпотентно, с проверкой,
   что Docker 29 видит записи (`docker images`/`inspect`/`run`); при обновлении
   containerd/docker тест посева обязателен; при несовместимости — fallback
   `load`; никаких «предсозданных» bolt-файлов из другой версии.
4. **Надёжность 9p/virtiofs в нашей сборке QEMU.** `virtio-9p-pci` и
   `fsdev`/`-virtfs local` в dylib есть только по символам/строкам; в `shim.c`
   `-virtfs` никогда не передавался, живое монтирование на устройстве не
   проверялось. В Alpine модули `9p/9pnet/9pnet_virtio` есть в rootfs, но не в
   initramfs (нужен `modprobe` после `switch_root`). Overlayfs с lower на 9p не
   проверен: нужны d_type в readdir, понятная семантика `security_model=none`,
   read-only; если overlayfs не примет 9p-lower или 9p нестабилен — этап 2
   останавливается, работает fallback `load`, а транспорт меняется только с
   новой сборкой QEMU/virtiofs (virtiofs в dylib отсутствует, `virtiofsd` нет).
5. **Целостность и когерентность склада.** iOS пишет `index.json`/блобы атомарно
   (tmp+rename, проверка digest при скачивании), но ВМ может работать, пока
   приложение меняет `Store/oci` (удаление/GC/докачка): 9p-клиент может видеть
   устаревший каталог/обрезанный файл, а containerd доверяет digest-именам.
   Правила: не менять/не удалять используемые блобы при работающей ВМ (GC —
   только при выключенной ВМ или с проверкой lease/эпохи); в госте сверять
   размер/sha256 манифеста, конфига и выборочно слоя; при ошибке — пропуск
   образа и fallback `load`. Overlayfs-upper content store требует xattr на
   tmpfs (ядро 7.3.8; не проверено) — при отказе верх делать на маленьком ext4
   (loop) или эфемерном подкаталоге `data.img`, очищаемом при старте.
6. **Копирование всё равно есть при первом запуске.** Content store blobs не
   копируются (критерий по IO/размеру upper), но snapshotter overlayfs
   распаковывает слои в ext4 `data.img` при первом `docker run` (это копия
   распакованных данных, без сети и без `docker load`). «Мгновенный старт любого
   образа» эта архитектура не обещает. Ускорение — только этап 5 по числам
   (предраспакованные/erofs-слои, см. вариант 2, с его ценой на iPhone).
7. **Потеря томов при сбросе rw-слоя.** `docker-data.img` содержит docker-тома
   (`createVolume`, `automaticVolumeBindings`, named/anonymous) — сброс их
   удаляет. Пользовательские данные должны лежать в `Store/volumes/<имя>/`
   (9p rw, этап 4) и переживать сброс; до этого UI обязан показывать список
   теряемых томов и требовать подтверждение. Сброс — только явная команда,
   никогда автоматически (ADR 0009/0011); определения на iPhone
   (`custom-services.json`, `ports.json`, `adopted-volumes.json`) не трогаются,
   `bindings.json` чистится от устаревших id; сироты не удаляются молча.
8. **iOS: жизненный цикл, песочница, место.** Приложение в фоне приостанавливается
   вместе с ВМ; 9p-сервер работает в процессе приложения и читает файлы
   песочницы, пока ВМ запущена (защита данных/блокировка экрана — проверить);
   `cache=writeback` и обрывы требуют `sync` (уже есть `stead-control`); снимок
   ВМ с `tmpfs`-content store и разными версиями `Store/oci` может дать
   несогласованность после restore — инвалидировать снимок при изменении
   склада/диска (`markGuestChanged`), `docker-data.img` в снимок не входит
   (`snapshot=off`). Место: сжатые блобы на iPhone + распакованные слои в
   `data.img` (дублирование сохраняется до отложенного кэша этапа 5); дедуп по
   digest и сброс rw-слоя уменьшают; контролировать `ImageStore.availableBytes`.
9. **Оценки временны́х чисел не проверены.** 3–15 с, 2×95–450 с, +10%/30%, +64 МБ —
   расчётные ориентиры из имеющихся данных (21–22 Мбит/с, 95–450 с, конфиг
   ядра/бинарников); живого замера под TCI не было (`qemu-system-aarch64` на
   хосте отсутствует, режим устройства `off`). Первый шаг этапа 2 — снять
   базовые числа на Linux-смоуке/устройстве до включения новых механизмов,
   зафиксировать в журнале/`docs/qa/` и только потом сравнивать с порогами.

## Образы и снимки: совместимость

- Дата проверки: 2026-12-15, задача `t_ae139dad`
- Проверено по: `~/.cache/stead/engine/frameworks/libqemu-aarch64-softmmu.dylib`
  (QEMU 10.0.12, символы `llvm-nm`, дизассемблер `llvm-objdump`),
  `App/Sources/QEMUShim/shim.c`, `guest/init/*`, `~/.cache/stead/guest/rootfs.tar.zst`
  (`/boot/config-7.3.8-0-virt`, busybox 1.38.0, модули, `ctr`), `scripts/guest-smoke.sh`.
- Живого прогона на этот раз не было: `qemu-system-aarch64` на Linux-хосте
  отсутствует, телефон не трогали. Выводы по QEMU — из кода dylib; пункты,
  требующие прогона, помечены «проверить смоуком».

### Факт: почему 9p ломает снимки

В QEMU 10.0.12 блокировку миграции ставит не `-virtfs` сам по себе, а
**монтирование шары гостем**:

- `_v9fs_attach` (0x6f6d8) при первом attach ставит `migrate_add_blocker`
  (0x6f83c) с текстом `Migration is disabled when VirtFS export path '%s' is
  mounted in the guest using mount_tag '%s'` и запоминает номер корневого fid
  (`s->root_fid`, смещение `0x1cc8`).
- `_v9fs_clunk` (0x718cc) при clunk **корневого fid** (`fid == s->root_fid`)
  вызывает `migrate_del_blocker`.
- В `_v9fs_device_unrealize_common`/`_virtio_9p_device_unrealize` удаления
  блокировки нет; QMP-команды `fsdev_del` в dylib тоже нет (есть только
  `device_del`/`device_add`, `qemu_fsdev_add` — только опция командной строки).

Следствие: блокировка действует **только пока шара смонтирована в госте**.
Гость сейчас монтирует `/mnt/steadimg` службой `stead-images` на старте и не
размонтирует до выключения — поэтому любой `savevm`/`migrate` (а наш шим снимает
состояние именно QMP `migrate` в файл, `shim.c:1157-1161`) отказывает. После
гостевого `umount /mnt/steadimg` (clunk корневого fid) блокировка снимается без
QMP `device_del` и перепатчивания QEMU. Перед снимком нужно лишь гарантировать,
что шара размонтирована (и не монтируется обратно в этот момент).

### Read-only virtio-blk: что умеет сборка

- `_virtio_blk_get_features` (0x2851094) вызывает `_blk_is_writable` и, если
  диск не доступен на запись, оставляет feature bit `0x20` (`VIRTIO_BLK_F_RO`);
  при записи — сбрасывает. То есть `-drive ...,if=virtio,readonly=on` даёт
  гостю честный read-only блочный диск (`vdb`/`vdc`).
- В `_virtio_blk_device_realize`/`_virtio_blk_class_init`/`_virtio_blk_load_device`
  вызовов `migrate_add_blocker` нет; состояние устройства мигрируется
  (`_vmstate_virtio_blk` в dylib есть). Блочные устройства в поток состояния не
  входят (их содержимое не копируется), поэтому ro-диск снимок не ломает.
  **Проверить смоуком:** снять `migrate`-файл с подключённым ro-диском и
  восстановить (`-incoming`).
- Ядро гостя (`/boot/config-7.3.8-0-virt`), все ФС — модули `=m`:
  `CONFIG_ISO9660_FS=m`, `CONFIG_JOLIET=y`, `CONFIG_ZISOFS=y`, `CONFIG_VFAT_FS=m`,
  `CONFIG_SQUASHFS=m`, `CONFIG_EROFS_FS=m`; `.ko.gz` лежат в rootfs (в initramfs
  попали `isofs` и `squashfs`, остальные грузятся `modprobe` после `switch_root`).
- В госте теперь есть `/usr/bin/ctr` (24,8 МБ, Alpine-пакет containerd-ctr);
  `mkfs.erofs`/`mksquashfs` в образе нет (есть только `mkfs.ext4/bfs/cramfs/minix/vfat`).

### Чем iOS может собрать образ

На iOS нет `mkfs.*` (ELF-утилиты не запустить), готового Swift-писателя ФС в
репозитории нет. Блобы в `Store/oci` — уже сжатые OCI-слои, поэтому сжатие
squashfs/erofs почти ничего не даёт; нужен **несжатый** образ.

- **ISO 9660 level 3 + Joliet** — самый простой для записи на Swift: сектора по
  2048 Б, нет таблиц размещения/цепочек кластеров, файлы пишутся подряд,
  имена в Joliet — UCS-2 до 64 символов (ровно хватает на 64-hex digest),
  файл до 4 ГиБ. Ядро монтирует `isofs` с Joliet (`CONFIG_JOLIET=y`).
  Метаданные (PVD/SVD, path table, directory records) можно переписать,
  дописав новые данные в конец, но проще пересобирать образ целиком.
- **squashfs/erofs** — формат с таблицами inode/каталогов/фрагментов; писатель
  на Swift — сотни строк и целый класс расхождений со спецификацией; «заранее собранный
  пустой образ + дописывание» для read-only squashfs не работает (метаданные
  надо пересобирать). Для erofs возможна сборка в госте (добавив `erofs-utils`
  в `guest/build.sh`), но образ 377 МБ под TCI собирается медленно, а вернуть
  его на iPhone без 9p rw нельзя — это снова копия/канал. Сейчас отвергнуть.
- **FAT32** — писатель на Swift тоже возможен (таблицы FAT, LFN), но длинные
  имена/цепочки кластеров сложнее ISO; файл >4 ГиБ запрещён.
- **Порядок обновления:** образ собирается на iPhone при скачивании/удалении
  образа (или при следующем старте ВМ), атомарно (tmp + rename). Если ВМ
  запущена, новый образ подхватится только после перезапуска (или нового
  `-drive` в следующих аргументах QEMU); подменять файл in-place под
  работающим QEMU нельзя. Двойное место на iPhone снимается, если образ
  становится основным хранилищем блобов (тогда `Store/oci` читается из него
  или заменяется, но dedup/GC усложняются) — это отдельное решение.

### Почему не собрался tar расклада с 9p

Причина в `guest/init/stead-images-import:232`:

```
tar -cf /tmp/stead-images-full.$$.tar -C "$OCI" oci-layout blobs -C "$stage" index.json 2>/dev/null
```

Причин две, обе подтверждены:

1. **busybox tar 1.38.0 не умеет несколько `-C`.** В госте `/bin/tar ->
   /bin/busybox`. Проверено запуском гостевого busybox через
   `qemu-aarch64-static`: `busybox tar -cf out.tar -C d1 a -C d2 b` падает
   `tar: a: No such file or directory` (действует только последний `-C`, т.е.
   `$stage`, где нет `oci-layout` и `blobs`); в архив попадает только `b`.
   GNU tar с interleaved `-C` несовместим, а `2>/dev/null` скрывает ошибку.
2. **Полный tar с блобами не помещается в `/tmp`.** `/tmp` — tmpfs 64 МБ
   (`guest/init/stead-lockdown:51`: `mount -t tmpfs -o size=64m tmpfs /tmp`),
   а `blobs` — 377 МБ на образ; даже после исправления `-C` запись упадёт по
   ENOSPC (и съест память гостя), ошибка снова будет скрыта `2>/dev/null`.

Это нужно чинить для **любого** варианта, если импорт идёт через `ctr`:
- собирать индекс/метаданные без `blobs` (один `-C` или subshell);
- не писать tar в `/tmp`: либо потоком в `ctr images import --no-unpack -`
  (проверить, что `ctr` читает `-`; иначе — временный файл на `data.img`,
  например `/var/lib/docker/.stead-import.tar`), либо после копирования
  блобов на `data.img`;
- не глотать stderr (`say` с текстом ошибки), чтобы причина была видна в консоли;
- помнить, что `ctr images import` должен создать content-записи в `meta.db`
  (полный импорт; метаданные без блоба этих записей не создают — проверено в
  `t_9da494e6`).

### Таблица вариантов

| Вариант | Savevm / снимки | Копирование байт | Время первого появления | iOS | Доработки |
| --- | --- | --- | --- | --- | --- |
| **1. 9p смонтирована постоянно (как сейчас)** | **нет**: blocker висит, пока смонтирована; `migrate` в файл отказывает | 0 (bind-mount блобов) | ~единицы–десятки с (после починки tar/потока) | ничего | починить tar/поток; не держать смонтированной |
| **2. 9p временно: mount → импорт → umount** | **да после umount** (clunk корневого fid снимает blocker); пока смонтирована — нет | 0 (bind-mount) | ~единицы–десятки с | ничего | импорт и `umount` до первой съёмки; флаг «есть новые образы» хосту, чтобы не монтировать зря; чинить tar |
| **3. Однократная копия в `data.img` из 9p** | **да** (после копии 9p размонтирована/не передаётся на следующих стартах) | 377 МБ один раз ≈ **55 с** при 7 МБ/с; дальше 0 | ~1 мин (первый образ), далее секунды | ничего | скрипт копирования/манифест «что уже на диске»; место на `data.img`; починить tar; без `docker load` |
| **4. ro virtio-blk, ISO 9660+Joliet** | **да по коду** (`VIRTIO_BLK_F_RO` по `blk_is_writable`, no blocker, `vmstate_virtio_blk`); проверить смоуком | 0 при старте ВМ; на iOS — однократная сборка образа (копия блобов в файл) при скачивании/обновлении | ~секунды (mount+bind-mount) после сборки образа | Swift-писатель ISO 9660 (средний объём, без внешних утилит), пересборка при выключенной ВМ | `-drive ...,readonly=on` в `shim.c`; `modprobe isofs`, mount ro, bind-mount блобов; снять/не монтировать 9p; тест savevm+restore |
| **5. ro virtio-blk, squashfs/erofs** | **да по коду** (то же блочное устройство) | 0 при старте ВМ; сборка образа на iOS/в госте | ~секунды | Swift-писатель squashfs/erofs — сложно; готового нет; «пустой + дописывание» не работает | много: писатель или канал «гость собрал → iPhone», `mkfs` в образе, тесты формата |
| **6. Патч QEMU «разрешить savevm при 9p»** | формально да, фактически **нет** | 0 | — | — | опасно: после restore у гостя мёртвый 9p-маунт (fid/открытые файлы клиента в ядре не совпадают с новым хостом/fsdev), возможна порча; не делать |
| **7. VirtioFS** | нет в сборке (0 строк `vhost-user-fs`/`virtiofsd` в dylib); нужна пересборка QEMU + `virtiofsd`; vhost-user-fs не мигрируем | 0 | — | нужен порт `virtiofsd` | отложить |
| **8. Текущий `docker load`** | да | копия всех слоёв через slirp | 95–450 с на образ | — | не цель; только аварийный флаг, не пользовательский путь |

### Рекомендация и первый шаг

**Цель (без `docker load`): вариант 4 — read-only virtio-blk с ISO 9660+Joliet.**
Блочный диск мигрируем, снимки с ним совместимы, гость ничего не копирует и
не держит 9p; iOS пишет образ на Swift без внешних утилит (Joliet покрывает
64-символьные digest-имена), а уже сжатые OCI-блобы не требуют сжатия ФС.
**Временный рабочий путь (без `docker load`): вариант 3** (однократная копия в
`data.img`, затем bind-mount с локального диска; 55 с при первом появлении
образа, дальше секунды) — он не требует нового формата на iOS и уже почти
собран; вариант 2 (временная 9p + `umount` после импорта) — минимальная правка
существующего кода, чтобы снимки заработали сразу. `docker load` оставить
только аварийным флагом, не путём по умолчанию.

**Первый шаг (немедленно, без нового формата):**
1. Починить `guest/init/stead-images-import`: не тарить `blobs` в `/tmp`
   (один `-C`, поток в `ctr` или временный tar на `data.img`, stderr в консоль);
   после импорта **размонтировать `/mnt/steadimg`** (снять blocker) и не
   монтировать её без нужды; проверить `savevm` → `migrate`-файл → `-incoming`
   на Linux-смоуке с ro-диском и без смонтированной 9p.
2. Затем прототип варианта 4 на Linux-смоуке: собрать тестовый ISO (на хосте),
   подключить `-drive file=image.iso,if=virtio,format=raw,readonly=on`,
   смонтировать в госте (`modprobe isofs`), bind-mount блобов в content store,
   убедиться, что `docker images`/`docker run` работают и `savevm`/restore
   проходят; после этого — Swift-писатель ISO на iOS и отказ от 9p.
