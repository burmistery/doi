# Tasks

## 1. Containerd на iPhone
- [x] 1.1 Читатель/пересборщик BoltDB (bbolt v1.3): дерево bucket'ов, inline-bucket'ы, leaf/branch/overflow-страницы, meta-страницы с FNV-чексуммой; тесты `BoltDBTests`
- [x] 1.2 `ContainerdMetaDB` / `ContainerdSnapshotterDB`: content store (метки gc.ref.content, uncompressed, gc.ref.snapshot.overlayfs), images, snapshots/overlayfs, metadata.db overlayfs, mark-and-sweep с сохранением контейнеров и общих слоёв
- [x] 1.3 `ContainerdStore.sync`: копирование каждого блоба по одной копии с проверкой sha256/размера, потоковая распаковка gzip/raw прямо в `fs` снапшота с проверкой diff_id, идемпотентность, удаление и GC; тесты `ContainerdStoreTests`
- [x] 1.4 CLI-команда `steadimagetool containerd-sync`; проверка на реальном containerd 2.4.3: образ и цепочка снапшотов видны без запуска гостя
- [x] 1.5 Удалены гостевые `stead-freeze`, `stead-snapshots`, `stead-images-import`, `stead-sync`, `/steady-oci` из `images.img` и `prepare-guest.sh`; образ гостя пересобран
- [x] 1.6 Распаковка слоя `StreamingLayerExtractor` не копит слой в памяти: буфер чтения компактится по мере вычитывания (раньше `Data.removeFirst` оставлял весь поток в памяти — 2,3 ГБ RSS на слое `kasmweb/doom:1.16.0` 1/14, iOS убивал приложение по jetsam). Проверено на реальном слое 963 МБ (95 900 записей, diff_id сошёлся): пик RSS 40 МБ вместо 2,3 ГБ; регрессионный тест `testStreamingExtractorDoesNotBufferWholeLayerInMemory`, `./scripts/test.sh` — 42 теста без падений, `./scripts/ios.sh build` зелёная

## 2. Ранний неизменяемый golden и ВМ
- [x] 2.1 `GoldenMeta` версия 5: только `vmstate.bin` + `meta.json`; удалены диски golden, `stale`, `delete`, `markStale`, сброс и фоновая пересъёмка
- [x] 2.2 Ранний шлагбаум `stead-agent --control` (`ping`/`go`/`quiesce`/`status`); QEMU-pause → снятие только vmstate → resume → `go`
- [x] 2.3 Первый запуск: холодная загрузка → golden → Docker API готов → реальное выключение ВМ; далее ВМ сама не стартует; кнопка «Включить ВМ»/«Выключить ВМ» с `quiesce` + flush + `QEMU.stop`
- [x] 2.4 Подготовка образов перенесена до старта QEMU (`EngineRunner.run`); скачивание/удаление при выключенной ВМ синхронизирует `images.img` сразу; при работающей ВМ образ дождётся выключения/включения
- [x] 2.5 Консоль гостя читается всё время жизни ВМ (логи изнутри гостя продолжают идти после готовности Docker API)
- [x] 2.6 Тесты: `GoldenSnapshotTests` обновлены; `./scripts/test.sh --fast` — 40 тестов без падений; `./scripts/ios.sh build` — сборка зелёная
- [ ] 2.7 Проверка на iPhone: первый запуск снимает golden и выключает ВМ, повторное включение несколько раз подряд поднимает golden через `snapshot-load` в том же процессе без вылета, образы в Docker без подготовки в госте (код и сборка готовы, на устройстве не проверено)
- [x] 2.8 Проверка QEMU-стендом (`scripts/test-suspend-e2e.py`): три цикла выключение→включение одним процессом QEMU через `snapshot-load`, правка `images.img` при паузе видна Docker после включения, golden qcow2 не изменяется (проверено на QEMU 11.1.4; движок iPhone — 10.0.12)
- [x] 2.9 Уход в фон во время запуска ВМ: пауза QEMU и остановка отсчёта таймаутов (`ActiveTimeClock`) для холодной загрузки и восстановления, гость ждёт containerd без жёсткого дедлайна; тесты `ActiveTimeClockTests`, Go-тесты агента
- [ ] 2.10 Проверка на iPhone: блокировка экрана во время холодной загрузки и во время восстановления не срывает запуск — после разблокировки движок доходит до готовности Docker API, а после перезапуска приложения поднимается из golden (код и сборка готовы, на устройстве не проверено)

## 3. Минимальный гость без Alpine и dockerd
- [x] 3.1 `guest/build.sh` собирает свой initramfs (без Alpine Init) и rootfs без Alpine/OpenRC/dockerd: static busybox, `/sbin/init`, containerd, shim, runc, iproute2, iptables-nft с xtables, e2fsprogs, нужные модули ядра, `stead-agent`; Go подтягивается из PATH или скачивается в кэш
- [x] 3.2 `stead-agent`: Docker API на 2375 поверх containerd (образы, контейнеры, start/stop/delete/logs), OCI-спека из образа, bridge-сеть 172.18.0.0/16 с NAT и veth-netns, прокси портов, автостарт контейнеров `unless-stopped`, контроль раннего шлагбаума на 2376
- [x] 3.3 `/sbin/init`: псевдо-ФС/cgroup2/tmpfs, модули, сеть 10.0.2.15, ранний шлагбаум, e2fsck/монтирование data.img и images.img, resize2fs только при росте диска, запуск containerd и агента; корень всегда read-only (без `remount,rw`), `/etc/hostname`, `/etc/hosts` и `/etc/resolv.conf` зашиты в образ
- [x] 3.4 `ContainerdSnapshotterDB` сохраняет sequence bucket'а `v1/snapshots` не ниже максимального id; тест `ContainerdStoreTests` проверяет sequence
- [x] 3.5 lwext4 принимает ro_compat `orphan_present` (0x10000); тест `Ext4VolumeTests.testWritableAfterLinuxOrphanPresentFeature`; удаление образа после работы гостя проверено на QEMU-стенде
- [x] 3.6 QEMU-шим пересчитывает файловые смещения `LC_SYMTAB` через `__LINKEDIT`; проверено сопоставлением адресов символов `libqemu-aarch64-softmmu.dylib`
- [x] 3.7 Удалены OpenRC-службы `guest/init/*`, старые проверки Alpine в `prepare-guest.sh`; штамп `guest: minimal-linux`, сборка падает при остатках Alpine/OpenRC/dockerd
- [x] 3.8 Обновлены `scripts/test-docker-e2e.py` (образ готовится в `images.img` до старта ВМ), `EngineController` (тексты загрузки), `gen-build-info.sh`
- [x] 3.9 Проверка QEMU-стендом: холодная загрузка, два контейнера nginx на одном приватном порту, доступ по проброшенным портам, выход в интернет из контейнера, автостарт после выключения/включения, удаление контейнера и образа, удаление образа при выключенной ВМ, resize2fs при росте images.img; Go-тесты агента и `./scripts/test.sh --fast`
- [x] 3.10 Полный `./scripts/test.sh`, `./scripts/ios.sh build` — без предупреждений
- [ ] 3.11 Проверка на iPhone: запуск контейнера без Alpine/dockerd, проброс порта, повторный запуск после выключения и включения ВМ в том же сеансе (код и сборка готовы, на устройстве не проверено)
- [x] 3.12 Корень гостя не перемонтируется на запись: `/sbin/init` не делает `remount,rw` и не пишет `/etc/hostname`, `/etc/hosts`, `/etc/resolv.conf`; EXT4-fs error на vda после восстановления golden устранён (QEMU-стенд: vda смонтирован ro, ошибок EXT4 нет)
- [x] 3.13 Экран не гаснет сам во время скачивания, распаковки и запуска ВМ (`UIApplication.shared.isIdleTimerDisabled` по `keepsScreenAwake`); уход в фон во время операции пишется предупреждением в лог сессии
- [x] 3.14 Кнопка лога у контейнера в списке: показывает stdout/stderr из Docker (`GET /containers/{id}/logs`); подсказка в форме создания объясняет, что kasmweb/doom 1.18+ слушает HTTPS, а не HTTP
- [x] 3.15 `scripts/test-web-e2e.py` проверяет `kasmweb/doom:1.18.0`; QEMU-стенд подтвердил, что KasmVNC 1.18 отвечает по HTTPS, а образ и контейнер работают
- [x] 3.16 Поле «Размер /dev/shm, МБ» в форме создания контейнера: размер хранится в `LocalContainer.shmSizeBytes`, передаётся в `HostConfig.ShmSize` (512 МБ = 536870912 байт), гость применяет `oci.WithDevShmSize` (tmpfs `/dev/shm` `size=524288k`); Go-тест `TestShmSizeKB`, Swift-тесты `testContainerShmSizePersistsAndLegacyRecordsDecode`, `testDockerCreateRequestEncodesShmSize`
- [x] 3.17 `/sbin/init` монтирует `devtmpfs` на `/dev` до команд с `2>/dev/null` и не делает `mkdir` по путям, закрываемым tmpfs/sysfs на read-only корне: загрузка после golden без сообщений `/dev/null: Read-only file system` (проверено QEMU-стендом с логом `loglevel=7`); golden и рабочие диски не меняются
- [x] 3.18 Ресурсы ВМ: 1536 МБ RAM, 4 vCPU, `-accel tcg,thread=multi`, строка ресурсов в журнале; `GoldenMeta` хранит `memoryMB` и `cpus`, `isUsable` требует их совпадения, чтобы старый golden не грузился с другой конфигурацией QEMU; тесты `GoldenSnapshotTests`; `./scripts/test.sh --fast` — 52 теста без падений
- [x] 3.19 `ContainerdMetaDB.markReachable` читает настоящий ключ containerd `snapshotKey` (с большой K), а не `snapshotkey`; тест `ContainerdStoreTests.testMarkReachableKeepsContainerSnapshots` проверяет сохранение снапшота контейнера и его родителя при сборке мусора
- [x] 3.20 Фон не трогает QMP: в `enterBackground`/`enterForeground` нет `QEMU.pause`/`QEMU.resume` и перезапуска движка, замирают только `ActiveTimeClock` и опрос Docker; после возврата списки Docker перечитываются без перезапуска QEMU; `./scripts/ios.sh build` зелёная
- [x] 3.21 Лог контейнера в реальном времени: `showContainerLogs` опрашивает Docker раз в секунду, пока лист открыт (`stopContainerLogs` на закрытии), гость отдаёт хвост по `tail` из файла с конца (`readLogTail`), экран лога прокручивается к новым строкам; Go-тесты `logtail_test.go`, `./scripts/test.sh --fast` — 52 теста без падений
- [x] 3.22 Полный `./scripts/test.sh`, чистая сборка `./scripts/ios.sh build` без предупреждений, Go-тесты `guest/agent` — зелёные
- [x] 3.23 Память 1536 МБ вместо 2048: JetsamEvent на iPhone 16 Pro (`per-process-limit`, rpages 216066 ≈ 3,3 ГБ) при 2048 МБ и `/dev/shm` 1 ГБ убил приложение; RAM не ускоряет TCI-интерпретатор
- [x] 3.24 Kasm-образы: `ContainerEnvironment.withKasmDefaults` дописывает `KASM_SVC_*=0` и `START_PULSEAUDIO=0` к `env` контейнеров `kasmweb/*`, сохраняя пользовательские значения; тест `testKasmDefaultsFillMissingServicesAndKeepUserOverrides`; подсказка в форме создания про `?enable_webp=false&resize=scale&framerate=10` и `VNC_RESOLUTION=640x400`
- [ ] 3.25 Проверка на iPhone: фон/блокировка не ломают QMP, контейнеры стартуют после перезапуска Docker, лог контейнера обновляется в реальном времени, KasmVNC без WebP и ALSA-спама играбелен под TCI (код и сборка готовы, на устройстве не проверено)
