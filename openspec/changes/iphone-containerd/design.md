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
   Слой распаковывается потоково (gzip/raw) прямо в `snapshots/<id>/fs` с
   проверкой diff_id. Это ровно те ключи, по которым `containerd` считает образ
   распакованным (`IsUnpacked` → `Stat(chainID)`).
3. Образ удаляется из `images`, после чего mark-and-sweep по графу
   образы/контейнеры/lease'ы/метки `gc.*` удаляет недостижимые блобы,
   метаданные снапшотов, бэкенды и каталоги `fs`; общие слои и снапшоты
   контейнеров сохраняются.
4. BoltDB читается в дерево bucket'ов, изменяется и пересобирается валидным
   файлом (meta/leaf/branch-страницы, FNV-чексумма); неизвестные ключи
   сохраняются.

## Ранний golden и шлагбаум

Гость в OpenRC-сервисе `stead-control` до `stead-data`/`stead-images`/
`stead-docker` поднимает на TCP 2376 обработчик `stead-ctl` и ждёт файл
`/run/stead-go`. Холодный запуск: приложение ждёт `ping → ready`, ставит QEMU
на паузу, сохраняет только `vmstate.bin` в `Snapshots/golden`, пишет `meta.json`
(версия 5) и шлёт `go`. Восстановление: QEMU поднимается из `vmstate.bin`,
рабочие диски остаются как есть, приложение тоже шлёт `go`. Золотой снапшот
после создания только читается; при несовпадении образа/версии создаётся новый
при холодной загрузке.

## Выключение

Кнопка «Выключить ВМ» шлёт `quiesce` (останов контейнеров + `sync`), ставит
QEMU на паузу, сбрасывает кэши root/data/images и вызывает `QEMU.stop` —
процесс движка завершается, а не остаётся на паузе. Фон только ставит QEMU на
паузу и снимает её при возврате.
