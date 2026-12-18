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
`ping → ready`, ставит QEMU на паузу, снимает `state.qcow2` через QMP
`snapshot-save` (в служебный qcow2-диск `/dev/vdd`, который гость не монтирует)
и `vmstate.bin` через `migrate` (порядок важен: после завершения `migrate`
блок-слой QEMU уже не принимает `snapshot-save`), пишет `meta.json` (версия 5) и
шлёт `go`. Восстановление после перезапуска приложения: QEMU поднимается из
`vmstate.bin` (`-incoming`), рабочие диски остаются как есть, приложение тоже
шлёт `go`. Золотой снапшот после создания только читается; `state.qcow2`
рабочий процесс не меняет — для `snapshot-load` перед каждым запуском делается
рабочая копия (`StateDisk.prepare`, на APFS `clonefile`), а `snapshot-load`
меняет только её. При несовпадении образа/версии создаётся новый снапшот при
холодной загрузке.

## Выключение и включение в одном процессе

Второй `qemu_init` в уже загруженной на iOS библиотеке QEMU падает: `dlclose` не
выгружает образ (в нём есть ObjC-класс и TLS), а сброс только статических таблиц
опций не спасает — остаётся грязная статика AIO/glib, и приложение вылетает
после повторного запуска. Поэтому процесс QEMU живёт один на сеанс приложения:

- Кнопка «Выключить ВМ» шлёт `quiesce` (останов контейнеров + `sync`), ставит
  QEMU на паузу, сбрасывает кэши root/data/images и снимает динамические
  hostfwd-пробросы портов контейнеров. Гость не исполняется, диски сброшены —
  iPhone может безопасно править `images.img`.
- Кнопка «Включить ВМ» при живом движке готовит образы на iPhone, ставит паузу
  (если надо), вызывает QMP `snapshot-load` тега `golden` из рабочей копии
  `state.qcow2` — состояние ВМ возвращается к раннему шлагбауму без отката
  raw-дисков, — затем `go` и ожидание Docker API. Цикл можно повторять
  неограниченно; процесс QEMU и его PID не меняются.
- Если приложение перезапустили (процесс умер/выгружен системой), следующий
  запуск — новый процесс QEMU, который восстанавливается из `vmstate.bin` как
  раньше. Фон только ставит QEMU на паузу и снимает её при возврате, если ВМ
  включена (не на паузе «выключена»).

## Общие xattr-блоки в images.img

Ядро Linux делит одинаковые внешние xattr-блоки между inode через mbcache:
у блока `h_refcount > 1`. lwext4 (CLEXT4) не учитывал ссылки в двух местах:

- `ext4_fs_free_inode` и `ext4_xattr_try_free_block` освобождали блок при
  удалении любого inode. Второе удаление повторно снимало бит в битмапе (он уже
  был снят) и ещё раз увеличивало `free_blocks_count` группы — так появлялось
  расхождение `block bitmap and bg descriptor inconsistent` на `images.img`.
  Теперь `ext4_xattr_block_release` уменьшает `h_refcount` и освобождает блок
  только у последнего владельца.
- В `ext4_xattr_block_set` при copy-on-write (`h_refcount > 1`) присваивание
  было перепутано (`new_block = block` вместо `block = new_block`): правка шла
  в старый общий блок после его освобождения, а `i_blocks` не учитывал замену
  блока. Теперь новая копия продолжает работу, а `i_blocks` уменьшается на один
  блок (выделение нового уже добавило один).

Регрессионные тесты `testSharedXattrBlockDeletionKeepsCountersConsistent` и
`testSharedXattrBlockModificationKeepsOtherInodeConsistent` собирают образ с
общим xattr-блоком (`h_refcount = 2`) и проверяют `e2fsck -fn`.

### Ремонт уже повреждённого images.img при обновлении

`e2fsck -p` на файловой системе с флагом `clean` выходит с кодом 0, не читая
битмапы и не замечая расхождения `block bitmap and bg descriptor inconsistent`
(проверено на синтетическом образе: `-p` — код 0, `-f -p` — код 1 и счётчики
исправлены). Поэтому после исправления CLEXT4 обновлённая сборка обязана один
раз принудительно проверить оставшийся на устройстве `images.img`.

В `guest/init/init` перед монтированием `images.img` читается эпоха
`$STEAD_STATE_DIR/.fsck-epoch` из уже смонтированного `data.img` (параметр
`guest.fsckEpoch` в `config/stead.json`). Если эпоха отсутствует или не
совпадает, один раз выполняется `e2fsck -f -p` (при коде >= 4 — `e2fsck -fy`);
после успешной проверки и монтирования образов эпоха записывается в `data.img`.
В шаблон `data.img` (`scripts/prepare-guest.sh`) эпоха кладётся заранее, поэтому
чистая установка не платит за полную проверку, а обновление старого устройства
лечит существующее расхождение. Обычная параллельная `e2fsck -p` для обоих
дисков остаётся без изменений — быстрый путь не замедляется.
