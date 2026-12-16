# Design

## Готовность образов без гостя

`ContainerdStore.sync(imagesDisk:layout:log:)` открывает `images.img` через
lwext4 и работает только при выключенной ВМ. Для каждого образа из OCI-расклада
iPhone:

1. Блобы манифеста, конфига и слоёв копируются по одному разу в
   `/io.containerd.content.v1.content/blobs/sha256/<hex>` с проверкой sha256 и
   размера, метаданные пишутся в `meta.db` (namespace `moby`): метки
   `containerd.io/gc.ref.content.*` на манифесте, `containerd.io/uncompressed`
   на слоях, `containerd.io/gc.ref.snapshot.overlayfs` на конфиге.
2. Снапшоты слоёв создаются в обеих BoltDB: `meta.db` (`snapshots/overlayfs/
   <chainID>` с `name`, `parent`, `children`) и `metadata.db` снаппшоттера
   (`v1/snapshots/moby/<seq>/<chainID>`, `id`, `kind=3`, `parent`, `parents`).
   Sequence bucket'а `v1/snapshots` выставляется не ниже максимального id,
   чтобы containerd `NextSequence()` не выдал уже занятый id при создании
   контейнера. Слой распаковывается потоково (gzip/raw) прямо в `snapshots/<id>/fs`
   с проверкой diff_id.
3. Образ удаляется из `images`, после чего mark-and-sweep по графу
   образы/контейнеры/lease'ы/метки `gc.*` удаляет недостижимые блобы,
   метаданные снапшотов, бэкенды и каталоги `fs`; общие слои и снапшоты
   контейнеров сохраняются.
4. BoltDB читается в дерево bucket'ов, изменяется и пересобирается валидным
   файлом (meta/leaf/branch-страницы, FNV-чексумма); неизвестные ключи
   сохраняются.
5. lwext4 принимает ro_compat `orphan_present` (0x10000), который Linux ставит
   на ext4 после rw-монтирования вместе с compat `orphan_file`; без этого
   удаление образа при выключенной ВМ падало с EROFS («образ только для чтения»).

## Минимальный гость и stead-agent

`guest/build.sh` собирает из Alpine-контейнера только ядро Linux (linux-virt),
свой минимальный initramfs (static busybox, модули virtio_blk/ext4 и короткий
`/init` без Alpine Init) и переносит в чистую rootfs нужные бинарники и
библиотеки: static busybox,
containerd, containerd-shim-runc-v2, runc, iproute2, iptables-nft с
`/usr/lib/xtables`, e2fsprogs (включая `dumpe2fs`), модули ядра в порядке
зависимостей и `stead-agent` (статическая Go-сборка). Alpine, OpenRC, apk,
dockerd и службы в образ не попадают; `prepare-guest.sh` проверяет их отсутствие.

`/sbin/init` — PID 1 на shell: remount root rw, псевдо-ФС, cgroup2, tmpfs,
модули, статическая сеть QEMU slirp (10.0.2.15, gw 10.0.2.2, DNS 10.0.2.3),
ранний шлагбаум `stead-agent --control` на 2376, ожидание `/run/stead-go`,
e2fsck/монтирование `data.img` в `/var/lib/stead` и `images.img` в
`/var/lib/containerd` (resize2fs только если ФС меньше устройства), запуск
containerd и основного `stead-agent` на 2375.

`stead-agent` — Go-демон поверх containerd: держит namespace `moby`, образы
читает из `images.img`, контейнеры создаёт через `WithNewSnapshot` с overlayfs
и OCI-спекой из конфига образа; сеть контейнеров — bridge `stead0`
172.18.0.0/16 с veth в отдельных netns, NAT `MASQUERADE` через `iptables-nft`;
опубликованные порты проксируются из netns хоста в netns контейнера. Состояние
(имя, образ, порты, политика перезапуска, desired) хранится в метках containerd;
при старте гостя агент пересоздаёт netns и поднимает контейнеры с
`unless-stopped`. `quiesce` останавливает задачи, сохраняя контейнеры и их
снапшоты; `/images/create` и `/images/load` возвращают 501, потому что образы
готовит iPhone в OCI.

## Ранний golden и шлагбаум

`/sbin/init` до монтирования data/images поднимает `stead-agent --control` на
TCP 2376 и ждёт файл `/run/stead-go`. Холодный запуск: приложение ждёт
`ping → ready`, ставит QEMU на паузу, сохраняет только `vmstate.bin` в
`Snapshots/golden`, пишет `meta.json` (версия 5) и шлёт `go`. Восстановление:
QEMU поднимается из `vmstate.bin`, рабочие диски остаются как есть, приложение
тоже шлёт `go`. Золотой снапшот после создания только читается; при
несовпадении образа/версии создаётся новый при холодной загрузке.

## Повторный запуск QEMU в том же процессе

После `QEMU.stop` библиотека QEMU может остаться загруженной, но `qemu_init`
заново заполняет статические таблицы (`vm_config_groups`, `drive_config_groups`).
Шим ищет локальные символы Mach-O по `LC_SYMTAB`. Раньше таблица символов
читалась как `header + symoff`, но `symoff` — файловое смещение, а у
`__LINKEDIT` vmaddr и fileoff расходятся на выравнивание (147456 байт в
libqemu-aarch64-softmmu.dylib) — символы не находились и старт падал с
`engine-stale`. Теперь смещение пересчитывается через сегмент `__LINKEDIT`:
`slide_base + linkedit.vmaddr + (offset - linkedit.fileoff)`.

## Выключение

Кнопка «Выключить ВМ» шлёт `quiesce` (останов контейнеров + `sync`), ставит
QEMU на паузу, сбрасывает кэши root/data/images и вызывает `QEMU.stop` —
процесс движка завершается, а не остаётся на паузе. Фон только ставит QEMU на
паузу и снимает её при возврате.
