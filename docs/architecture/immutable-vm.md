# Immutable Alpine VM и состояние на стороне iOS: анализ и план

- Дата: 2026-12-14
- База: `origin/develop`, коммит `5447e9d`
- Задача: `t_d26b7a0a` (только анализ и документ, код приложения не менялся)
- Метод: чтение кода и артефактов дерева, разбор поставляемой `libqemu-aarch64-softmmu.dylib`,
  распаковка `rootfs.tar.zst`/`initramfs-virt` из `~/.cache/stead/guest`.
  `qemu-system-aarch64` на Linux-хосте не установлен (`command not found`), поэтому
  `-device help` не запускался; возможности проверены по самому dylib (символы и строки)
  и по гостевому образу. Живого прогона на iPhone в этой задаче не было — это `qa`.

## Что есть сейчас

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
- `-kernel`, `-initrd`, `-append "console=ttyAMA0 root=/dev/vda rw loglevel=7"`,
  `-display none`, `-serial file:...`, `-L <bios>`, `-qmp tcp:127.0.0.1:...`,
  опционально `-incoming file:...`, `-no-reboot` (`:791-836`).

**Ни `-virtfs`, ни `-fsdev`, ни virtiofs-устройств в `shim.c` нет.** Других пробросов
ФС в гостя сейчас не существует.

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

## Сравнение вариантов (таблица)

Оценка «доступно» — по нашей сборке QEMU и Alpine-образу на 14.12.2026.

| Вариант | POSIX (rename, hardlinks, xattr, chmod, mmap, locks) | Годится для data-root / overlay2 / containerd metadata | Доступно сейчас | Офлайн-управление с iOS | Скорость под TCI | Вердикт |
| --- | --- | --- | --- | --- | --- | --- |
| **virtio-blk ext4 (`docker-data.img`)** | полная (это настоящая ext4 в ядре) | **да**; так и работает | **да** (текущая схема) | нет: файл — ext4, iOS его не читает; offline управляем только метаданными/OCI/томами-каталогами | хорошая (блочный драйвер в ядре) | **оставить для writable-слоёв, overlay2, containerd metadata и кэша движка** |
| **9p rw как весь data-root** | неполная/ненадёжная: нет надёжных locks/xattr/атомарности для overlay2 и bolt; медленно | нет | 9p в QEMU и ядре есть, но не смонтирован | формально да (каталог на iOS), но ломает движок | плохая: каждый syscall — round-trip через TCI | **отвергнуть** |
| **Гибрид: 9p ro только OCI-блобы + virtio-blk для остального** | для ro-чтения достаточно; запись/метаданные — на ext4 | да (data-root остаётся на блоке) | 9p есть; нужен `-virtfs` и загрузка модулей | образы/тома можно готовить на iOS; движок всё равно распаковывает в блок | чтение блобов через 9p под TCI медленное, но без HTTP/socat | **следующий этап для блобов (опционально, с замером)** |
| **9p rw для томов (`Store/volumes`)** | базовые create/read/write/rename/delete работают, но locks/xattr/особые права — под вопросом | нет (не data-root, только bind-тома) | 9p есть; не подключено | **да**: том = каталог на iPhone | ниже, чем у блока; зависит от числа мелких файлов | **делать отдельным этапом после томов-каталогов, с матрицей проверок; проблемные БД оставлять на блоке** |
| **virtiofs** | лучшая POSIX-семантика среди шар | да (в перспективе) | **нет**: устройства в dylib нет, `virtiofsd` нет | да | зависит от реализации; FUSE в госте/хосте | **заблокировано до новой сборки QEMU + virtiofsd под iOS** |
| **OCI layout на iOS + `docker load` (текущий путь)** | не про ФС: OCI-блобы неизменяемы | — (это источник истины для образов) | **да**, уже есть | **да**: скачивание/удаление/список без движка | цена `load` 95–450 с; устраняется только частично (см. lazy pull/9p) | **оставить как источник истины; навести порядок с удалением/сверкой и транзитом блобов** |
| **Lazy pull eStargz/stargz-snapshotter** | требует fuse-снапшоттера и FUSE в госте | нет: содержит containerd snapshotter-плагин и отдельный daemon | **нет** в образе: ни `containerd-stargz-grpc`, ни fuse3; в QEMU нет virtiofs | только при наличии подготовленных eStargz-слоёв | плохо: FUSE-демон сам под TCI, каждый page fault — лишние переключения | **отвергнуть на текущем этапе** |
| **Lazy pull Nydus / containerd erofs** | nydusd/FUSE или erofs через loop; требует инструментов | нет без отдельного daemon/снапшоттера; стандартные образы не Nydus/erofs | в containerd 2.4.3 есть erofs-плагины, но нет `nydus-snapshotter`, `mkfs.erofs`, `erofs-utils`; ядро `erofs.ko` есть | только после конвертации образов | потенциально лучше stargz (erofs в ядре), но не измерено | **отложить до замера: сначала понять, что именно тормозит — передача или распаковка** |

### Что даёт и чего стоит каждый компонент

- **OCI layout на iOS + дедуп по digest.** Плюсы: уже реализовано, атомарный индекс,
  дедуп слоёв, список и скачивание без движка, воспроизводимость. Риски: два места хранения
  (сжатые блобы и распакованные слои), нужна политика GC/транзита; `index.json` и блобы
  должны оставаться атомарными при убийстве приложения (tmp+rename уже есть, `tmp/`
  чистится в `ImageStore.prepare`); права/песочница iOS — писать можно только в sandbox,
  а `docker` в госте видит блобы только через импорт.
- **Lazy pulling.** Выигрыш возможен только если слои уже в формате eStargz/Nydus и
  хранятся/подаются так, что клиент читает их по требованию. У нас образы уже скачаны
  целиком на iPhone, а `docker load` тратит время на передачу через slirp/loopback и
  распаковку под TCI; FUSE-снапшоттер в госте добавит ещё один эмулируемый демон и
  page-fault-и. Для произвольных образов из Docker Hub (обычный gzip) lazy-режим не
  включается без переупаковки. Поэтому сейчас это не рычаг ускорения; сначала нужен
  замер этапов импорта и, возможно, путь «читать блобы с 9p без HTTP-архива».
- **Внешнее хранилище.** Для writable-слоёв и metadata нужна полноценная POSIX-ФС с
  xattr/locks/mmap; 9p этому не удовлетворяет, virtiofs в сборке отсутствует. Поэтому
  единственный надёжный вариант сейчас — virtio-blk (`docker-data.img`), а «внешнее»
  выносим туда, где оно безопасно: блобы (ro 9p), тома-каталоги (9p rw с оговорками),
  метаданные определений (JSON на iOS).
- **Офлайн-операции iOS.** Без движка можно: скачать/добавить/удалить образ в OCI-layout
  (с проверкой digest и дедупом), создать/удалить каталог тома, править/удалять
  определения сервисов/контейнеров (с меткой «удалить при старте»), хранить снимки и
  настройки. Нельзя: создать/запустить/остановить контейнер, удалить контейнер из
  движка, выполнить exec, прочитать логи/статистику, изменить сеть/порты, собрать образ —
  всё это требует `dockerd`/ядра гостя. При старте нужна сверка: образы из iOS-хранилища,
  отсутствующие в движке, импортируются; помеченные удалёнными контейнеры удаляются
  (`DELETE`, 404 — успех); определения без контейнера создаются; сироты-контейнеры не
  удаляются молча; тома-каталоги монтируются (после этапа 3).

## Рекомендация

**Целевая архитектура на сейчас (без ломки develop):**

```
iOS (Application Support/Store, Guest/*.json)                 Гость Alpine (immutable rootfs)
  OCI layout: index.json + blobs/sha256/<hex>  ── скачивание/удаление offline
  images.json, custom-services.json, bindings.json
  Store/volumes/<имя>/ (каталоги)              ── 9p rw (этап 3)
  снимки ВМ                                    ── savevm/restore
        │  при старте: сверка/импорт
        ▼
  QEMU (TCI) ── virtio-blk: guest.img (ro root, системный, неизменяемый)
             ── virtio-blk: docker-data.img (ext4: overlay2, RW-слои, containerd metadata)
             ── virtio-9p (этап 2/3): blobs ro / volumes rw
             ── virtio-net: slirp + hostfwd Docker API
```

1. **Системный образ ВМ — иммутабельный.** `guest.img` собирается скриптом, монтируется
   только для чтения (`stead-lockdown`), изменения = новая сборка приложения + новый штамп
   (`image.stamp`/`guest.img.stamp`); `/tmp` и `/var/log` — tmpfs, containerd metadata —
   на диске данных. Это уже почти так; этап 4 закрепляет проверкой.
2. **Docker data-root остаётся на virtio-blk.** `docker-data.img` — единственное место с
   настоящей POSIX-ФС для overlay2, RW-слоёв и bolt DB. Это «рабочий кэш/состояние
   исполнения», а не место хранения пользовательских данных: его можно стереть только
   явной командой с подтверждением (ADR 0010/0011, `GuestDisk.protectedNames`).
3. **Образы:** OCI layout на iOS — источник истины для каталога/блобов (дедуп по digest
   уже есть); iOS сама скачивает, удаляет, проверяет digest и ведёт метаданные; движок
   получает образ через `POST /images/load` (текущий путь). Нужно явно решить и
   реализовать политику блобов: либо оставлять как кэш (текущее поведение), либо удалять
   после успешного `load` (ADR 0011) — это должно быть согласовано с UI и тестами, а не
   случайно расходиться.
4. **Тома:** каталоги `Store/volumes/<имя>/` на iOS, в гостя — одним `-virtfs` (9p rw)
   после этапа проверки; это данные пользователя, их не стирать автоматически. Для томов
   с жёсткими требованиями к блокировкам/xattr/SQLite предусмотреть запасной путь —
   docker named volume на `docker-data.img`.
5. **Lazy pulling:** не делать сейчас. eStargz отклонить (FUSE+daemon под TCI и нет
   компонентов в образе). Nydus/erofs — отложить до замера: если этап 2 покажет, что
   распаковка/передача всё ещё доминирует, поставить отдельный эксперимент с
   `nydus-snapshotter`/erofs-инструментами и измерить выигрыш; без выигрыша ≥30% и без
   подтверждения на устройстве не внедрять.
6. **virtiofs:** не использовать до появления в сборке QEMU устройств
   `vhost-user-fs`/`virtio-fs` и `virtiofsd`, запускаемого на iOS. Это отдельная задача
   сборки движка, а не настройка приложения; до неё 9p — единственный доступный проброс ФС.
7. **UI-обещания:** при выключенном движке показывать «скачано на iPhone / ждёт загрузки в
   Docker»; удаление образа/контейнера offline не обещает немедленного освобождения места
   в `docker-data.img` (освободится при старте и сверке). Определения контейнеров можно
   создавать/удалять offline, но запуск — только после старта движка.

**Что делаем сейчас:** этап 1 (ниже) — без новых устройств QEMU и без изменения
`shim.c`; он закрывает расхождение «iOS-метаданные vs движок» и делает офлайн-управление
честным. **Что откладываем:** 9p-блобы (этап 2), 9p-тома (этап 3), Nydus/erofs-эксперимент.
**Что отвергаем:** data-root на 9p, lazy pull eStargz на текущем образе, virtiofs в
текущей сборке QEMU, «полностью stateless ВМ без блочного диска» (сегодня невозможно).

## Этапы с критериями

### Этап 1 (сейчас, без ломки текущей архитектуры). Офлайн-владелец и сверка

Что делать: закрепить в коде и тестах правила «iOS — метаданные/блобы/тома, движок —
исполнение»: офлайн-удаление образов и контейнеров с метками, сверка при старте
(импорт недостающих образов, удаление помеченных контейнеров, удаление из движка образов
без метаданных по явной политике), идемпотентность, не удалять сирот молча; ничего не
менять в аргументах QEMU и в `docker-data.img`.

Измеримые критерии успеха:
1. При **выключенном** движке удалить образ: после перезапуска приложения в
   `Store/oci/index.json` нет дескриптора, неиспользуемые блобы удалены, общие слои
   другого образа на месте (`ImageLayoutTests` + ручная проверка).
2. После запуска движка удалённого образа нет в `GET /images/json`; в журнале нет
   `POST /images/create`; если образ был в движке — он удалён из движка при сверке.
3. При **выключенном** движке удалить сервис/контейнер: запись и метка «удалить при
   старте» сохранены; после старта контейнер исчезает из `GET /containers/json?all=1`;
   контейнер без метаданных (сирота) не удаляется, а показывается человеку.
4. `Store/volumes/<имя>/` создаётся/удаляется при выключенном движке и переживает
   перезапуск приложения; `shim.c` не изменился (`git diff` по `App/Sources/QEMUShim` пуст).
5. `./scripts/test.sh` — `Executed N tests, with 0 failures`; `./scripts/guest-smoke.sh`
   (на машине с qemu-system-aarch64) доходит до `docker отвечает`; откат — revert коммитов
   этапа, схема хранения та же.

### Этап 2 (после этапа 1). Только чтение OCI-блобов через 9p

Что делать: добавить в `shim.c` (за флагом/настройкой) один
`-virtfs local,path=<Store/oci>,mount_tag=stead-oci,security_model=none,readonly=on`;
в госте `modprobe 9pnet_virtio` и монтаж `9p` (read-only) в `/mnt/stead-oci`; импорт
образа читает блобы из `/mnt/stead-oci` вместо HTTP-архива (или как альтернативный
путь), `docker-data.img` остаётся единственным writable-местом. При любой ошибке —
fallback на текущий `POST /images/load`.

Измеримые критерии успеха:
1. На Linux-смоуке/устройстве гость монтирует `stead-oci` как `9p` read-only; попытка
   записи в `/mnt/stead-oci` завершается ошибкой (`EROFS`/`EACCES`).
2. SHA-256 трёх тестовых блобов (манифест, конфиг, слой) в госте совпадает с digest из
   `index.json`; размеры совпадают.
3. Тестовый образ (фиксированного размера, например 100 МБ) загружается в Docker без
   `POST /images/load` по HTTP; суммарное время `архив+передача+load` не хуже текущего
   более чем на 10% (замер в журнале, три прогона), либо этап признаётся неудачным и
   откатывается флагом.
4. Время до `docker отвечает` не выросло более чем на 10%; память QEMU/гостя не выросла
   более чем на 64 МБ (замер на Linux-смоуке/в журнале запуска); тесты зелёные.

### Этап 3 (после этапа 2 или параллельно с ним). Тома-каталоги на iOS через 9p rw

Что делать: один `-virtfs` на `Store/volumes` (rw), монтаж в `/mnt/stead-volumes`;
контейнер получает том bind-монтированием; создание/удаление каталога тома — на iOS
(при выключенном движке или остановленном контейнере); том не копируется в
`docker-data.img`.

Измеримые критерии успеха:
1. Контейнер записывает файл в `/mnt/stead-volumes/<имя>/...`; файл с тем же sha256
   виден в `Store/volumes/<имя>/...` на iPhone; после остановки и повторного старта
   контейнера и движка файл на месте.
2. Матрица операций на 9p-томе: create/read/write/append/rename/delete — проходят;
   chmod/chown, symlink, hardlink, xattr, `flock`/`fcntl`, SQLite — результат каждого
   зафиксирован в документе/тесте; если блокировки или xattr не работают, это явно
   ограничение, а такие тома не рекомендуются (запасной путь — named volume на блоке).
3. 20 циклов «записать 10 МБ → прочитать → сверить sha256» без потерь и без роста
   ошибок в `console.log`/журнале; при выключенном движке удаление каталога тома
   освобождает место в `Store/volumes`.
4. При ошибке монтирования 9p среда всё равно стартует (тома недоступны, но движок
   готов); `./scripts/test.sh` и `guest-smoke.sh` зелёные; откат — снять `-virtfs`.

### Этап 4 (после этапа 3). Закрепление иммутабельности системного образа

Что делать: проверка в смоуке/на устройстве, что `/` после `stead-lockdown` — `ro`,
`/tmp` и `/var/log` — tmpfs; sha256 `guest.img` до и после прогона не меняется;
`guest.img` привязан к `guest.img.stamp`/штампу сборки; снимок с другим образом
отвергается (уже есть `image.stamp`/проверка состояния).

Измеримые критерии успеха:
1. `grep ' / ' /proc/mounts` внутри гостя показывает `ro`; `touch /foo` завершается
   ошибкой; `sha256sum` `guest.img` до/после одного запуска и одного `docker load`
   совпадает (допускается только изменение `docker-data.img`).
2. После пересборки гостя (`prepare-guest.sh`) штамп меняется, старый снимок не
   восстанавливается с ошибкой понятного текста; `guest.img` в бандле совпадает с
   распакованным (уже проверяется `verify-guest-image.py`).
3. Тесты и `guest-smoke.sh` зелёные; регрессий запуска нет.

### Этап 5 (отложено, заблокировано движком). virtiofs и lazy pull

**virtiofs** — критерий входа: в новой сборке `libqemu-aarch64-softmmu.dylib` есть
устройство `vhost-user-fs`/`virtio-fs` и в бандле есть запускаемый на iOS `virtiofsd`
(или иной in-process сервер). Критерий успеха после входа: смонтировать virtiofs-том,
прочитать/записать файл, проверить xattr/rename/flock, сравнить скорость с 9p; только
после этого рассматривать перенос data-root. Пока условие входа не выполнено — этап не
начинать.

**Lazy pull** — критерий входа: этап 2 измерил, что распаковка/доставка слоёв
доминирует, и в Alpine-образе появились выбранные компоненты (для Nydus/erofs —
`nydus-snapshotter`/`mkfs.erofs` или готовые erofs-слои; для stargz — FUSE3 и
снапшоттер). Критерий успеха: на одном тестовом образе (например 100 МБ, 5 слоёв)
время до `docker run`/готовности контейнера меньше текущего не менее чем на 30% при
росте RSS QEMU не более 64 МБ; иначе этап закрывается как отклонённый с числами замера.

## Риски

1. **Jetsam и память.** ВМ и QEMU живут в памяти приложения; гость по умолчанию 1024 МБ
   (после `t_98a02db6`), при jetsam память уменьшается, но не более 2 попыток
   (`t_85030b5f`). 9p-кэш страниц, FUSE/erofs-демоны и snapshotter-ы увеличат потребление;
   критерий этапов 2–3 ограничивает рост, но на устройстве возможны отказы при нехватке
   памяти. Не добавлять тяжёлые демоны без замера.
2. **Производительность TCI.** Один поток интерпретатора; сеть slirp 21–22 Мбит/с;
   `docker load` 95–450 с; каждый syscall 9p и каждый page fault FUSE — дорогие
   переключения в эмулируемой среде. Lazy pull на FUSE может оказаться медленнее
   текущего `load`; 9p-тома с большим числом мелких файлов будут заметно медленнее блока.
3. **Целостность metadata и single-writer.** Bolt DB containerd (`/var/lib/containerd`)
   и состояние Docker — только на блочном диске, один писатель (гость). Нельзя
   монтировать data-root по 9p/virtiofs и нельзя писать в него с iOS во время работы ВМ.
   Перед паузой/снимком нужен `sync` (уже есть `stead-control`); при обрыве — `e2fsck`
   до r/w-монтажа (`stead-data`). iOS-файлы (`index.json`, `images.json`) пишутся
   атомарно; блобы — только после проверки digest.
4. **Два источника правды и гонки.** iOS-метаданные и ответы движка могут расходиться
   (удаление offline, импорт в процессе, восстановление снимка); сверка должна быть
   идемпотентной, удаление — по меткам, сироты не удаляются молча, ошибка `404` — успех.
   Нельзя одновременно удалять образ на iOS и грузить его в движок.
5. **Семантика 9p.** Нет надёжных POSIX-блокировок/xattr/атомарного rename для
   произвольных приложений; возможны отличия chmod/chown/hardlink/symlink; путь проброса
   ограничивать конкретным каталогом (`Store/volumes`, `Store/oci` read-only), не отдавать
   весь sandbox; `security_model=none` не хранит метаданные прав — для томов проверить
   матрицу этапа 3; `flock`/`fcntl` и SQLite на 9p — отдельный риск потери данных.
6. **Нет компонентов lazy pull/virtiofs.** В Alpine-образе нет FUSE3, erofs-utils,
   stargz/nydus; в dylib нет virtiofs-устройства и нет virtiofsd. Добавление бинарников
   увеличит rootfs, поверхность атаки и время сборки; arm64-сборка и работа под TCI не
   проверены. До появления проверенных компонентов обещать ускорение нельзя.
7. **Место и дублирование.** OCI-блобы на iOS + распакованные слои в `docker-data.img`;
   при текущем коде блобы после `load` не удаляются (расхождение с ADR 0011). Нужна
   явная политика кэша/транзита, контроль свободного места (`ImageStore.availableBytes`)
   и GC без потери общих слоёв.
8. **Офлайн-ожидания пользователя.** Удаление образа/контейнера при выключенном движке не
   освобождает место в `docker-data.img` и не удаляет контейнер из движка до старта;
   создать/запустить контейнер без движка нельзя. Интерфейс должен говорить это прямо,
   иначе «удалил — а место занято/контейнер жив» выглядит как дефект.
9. **Платформа iOS.** Приложение приостанавливается в фоне вместе с ВМ; нет fork/exec
   для стороннего демона (virtiofsd) без отдельного решения; ext4 с iOS не читается;
   `cache=writeback` и убийство процесса/снапшот требуют `sync` и проверки ФС; права на
   файлы в App Sandbox и защита данных при заблокированном экране влияют на фоновые
   операции.
10. **Снимки и диск данных.** `docker-data.img` исключён из снимка (`snapshot=off`);
    восстановление старого состояния ВМ с изменившимся диском данных может дать
    несогласованность Docker. После `docker load`/изменений данных снимок до них должен
    инвалидироваться (в коде уже есть учёт изменения гостя, `markGuestChanged`), а перед
    `savevm` обязателен `sync` через `stead-control`.
