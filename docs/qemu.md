# Движок: как устроен шов и что осталось

## Что уже есть

```
SteadApp ── EngineHosting ── QEMUEngineHost ──┤ QEMUShim (C) ├── QEMU (пока нет)
                                    │
                                    └── DockerClient (loopback:23750)
```

- `App/Sources/QEMUShim/include/QEMUShim.h` — интерфейс: старт, ожидание
  готовности `dockerd`, проброс порта, `savevm`, остановка.
- `App/Sources/QEMUShim/shim.c` — две реализации под `#ifdef STEAD_WITH_QEMU`.
  Без макроса это заглушка: приложение собирается, запускается и честно говорит,
  что движка нет. С макросом — формируется командная строка QEMU, машина
  поднимается в отдельном потоке, управление идёт через QMP-монитор.
- `App/Sources/SteadApp/QEMUEngineHost.swift` — Swift-обёртка: образы берёт из
  бандла, блокирующие вызовы уводит с главного потока, отдаёт `DockerClient`.

## Гостевые артефакты

В бандл кладутся пять файлов:

| Файл | Что это | Размер |
|---|---|---|
| `Resources/vmlinuz` | ядро Alpine `linux-virt` | 11 МБ |
| `Resources/initramfs-virt` | initramfs `mkinitfs`: `virtio_blk`, `ext4` | 11 МБ |
| `Resources/guest.img.zlib` | системный образ ext4 (Alpine + dockerd), zlib | ~163 МБ |
| `Resources/data.img.zlib` | занятые участки пустой ext4 на 64 ГБ, zlib | ~0,1 МБ |
| `Resources/data.img.map.json` | карта смещений для диска данных | ~1 КБ |

`initramfs` обязателен: `linux-virt` держит `virtio_blk` и `ext4` модулями, и без
него ядро не видит ни одного диска и падает в `Kernel panic - not syncing: VFS:
Unable to mount root fs on "/dev/vda"` ещё до `init`. Оба файла собирает
`guest/build.sh` в контейнере `--arch arm64`: гость — aarch64, и rootfs,
собранный на x86-хосте, даёт `Exec format error` на `/sbin/init` (на Linux
хосте нужен binfmt, иначе `podman run --arch arm64` не запустится).

Образы и контейнеры в бандле не лежат: они живут на **втором диске**, который
приложение создаёт на телефоне разреженным (64 ГБ «на бумаге», занято столько,
сколько реально скачано). Гость монтирует его в `/var/lib/docker` до старта
`dockerd` (init-скрипт `stead-data`).

Системный образ монтируется **только для чтения**: `/tmp` и `/var/log` — tmpfs,
`/var/lib/containerd` — симлинк на диск данных, `/etc/resolv.conf` — симлинк в
`/run`. Поэтому работа не может испортить систему, а обновление сводится к
подмене одного файла.

Распакованный образ занимает 2 ГБ, поэтому в бандле он лежит сжатым, а
`GuestImage` разворачивает его в Application Support при первом запуске и
исключает из резервных копий. Рядом кладётся штамп `image.stamp` (размеры
`guest.img.zlib`, `initramfs` и ядра): после переустановки приложения данные
остаются на месте, и без штампа новый код запускал старый распакованный rootfs
— гость падал в панику. Штамп не совпал — образ распаковывается заново.

## Порядок загрузки гостя

1. `initramfs` грузит `virtio_blk`/`ext4`, монтирует `/dev/vda` и делает
   `switch_root`.
2. OpenRC: `cgroups`, `networking` (DHCP от slirp: `guest/init/interfaces`),
   `stead-data` — монтирует `/dev/vdb` в `/var/lib/docker`.
3. `stead-docker` — поднимает `containerd` один раз и запускает `dockerd` с
   `--containerd`, повторяя попытки, пока не появится `/run/docker.sock`.
   Штатный сервис `docker` из runlevel убран: он сам стартует `containerd` и
   ждёт его 15 секунд, а под эмуляцией этого не хватает — падение гарантировано.
4. `stead-agent` — `socat` слушает 2375 и проксирует в сокет демона; QEMU
   пробрасывает его на loopback приложения (`hostfwd`).
5. `stead-lockdown` — корень в read-only.
6. `stead-status` — печатает состояние (адреса, `docker version`, хвост
   `/var/log/docker.log`) в консоль гостя; приложение сохраняет её в
   `console.log` рядом с образами и показывает на экране ожидания.

Распаковку и штамп делает `scripts/prepare-guest.sh` (разреженный образ через
`mke2fs -d` + zlib); в git эти файлы не попадают.

## Аргументы QEMU

`shim.c` формирует: `-M virt -cpu max -accel tcg,thread=single -smp 2 -m
<бюджет> -kernel vmlinuz -initrd initramfs-virt -append "console=ttyAMA0
root=/dev/vda rw quiet"` плюс два virtio-диска, slirp-сеть с `hostfwd` на 2375 и
QMP на соседнем порту. `-serial` пишется в `console.log` рядом с образами —
оттуда приложение читает последнюю строку для экрана ожидания.

## Что осталось

1. **Ускорить загрузку.** Каждый старт — это подъём ядра, initramfs и openrc под
   интерпретатором TCI: десятки минут. Снапшот машины (`stead_qemu_savevm`)
   снимает `savevm`, но `SnapshotPolicy` из ядра к хосту ещё не подключена, а
   для `savevm` нужны образы, поддерживающие снапшоты (raw — нет).
2. **Публикация портов.** `stead_qemu_add_hostfwd` работает через QMP, но UI
   пока пробрасывает только порт Docker API.
3. **Диагностика на телефоне.** `console.log` виден только через
   `pymobiledevice3 apps pull ... Guest/console.log`; отдельного экрана с ним нет.

## Как проверить, что движок подключился

1. `stead_qemu_is_available()` возвращает 1 (заглушка возвращает 0).
2. В приложении статус среды переходит из «подготовка» в «готова» — это значит,
   что `dockerd` ответил на порту 23750.
3. `docker ps` внутри гостя показывает контейнер, запущенный из приложения.