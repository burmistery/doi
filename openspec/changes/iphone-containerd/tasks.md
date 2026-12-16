# Tasks

## 1. Containerd на iPhone
- [x] 1.1 Читатель/пересборщик BoltDB (bbolt v1.3): дерево bucket'ов, inline-bucket'ы, leaf/branch/overflow-страницы, meta-страницы с FNV-чексуммой; тесты `BoltDBTests`
- [x] 1.2 `ContainerdMetaDB` / `ContainerdSnapshotterDB`: content store (метки gc.ref.content, uncompressed, gc.ref.snapshot.overlayfs), images, snapshots/overlayfs, metadata.db overlayfs, mark-and-sweep с сохранением контейнеров и общих слоёв
- [x] 1.3 `ContainerdStore.sync`: копирование каждого блоба по одной копии с проверкой sha256/размера, потоковая распаковка gzip/raw прямо в `fs` снапшота с проверкой diff_id, идемпотентность, удаление и GC; тесты `ContainerdStoreTests`
- [x] 1.4 CLI-команда `steadimagetool containerd-sync`; проверка на реальном containerd 2.4.3: образ и цепочка снапшотов видны без запуска гостя
- [x] 1.5 Удалены гостевые `stead-freeze`, `stead-snapshots`, `stead-images-import`, `stead-sync`, `/steady-oci` из `images.img` и `prepare-guest.sh`; образ гостя пересобран

## 2. Ранний неизменяемый golden и ВМ
- [x] 2.1 `GoldenMeta` версия 5: только `vmstate.bin` + `meta.json`; удалены диски golden, `stale`, `delete`, `markStale`, сброс и фоновая пересъёмка
- [x] 2.2 Ранний шлагбаум гостя `stead-control` + `stead-ctl` (`ping`/`go`/`quiesce`/`status`); QEMU-pause → снятие только vmstate → resume → `go`
- [x] 2.3 Первый запуск: холодная загрузка → golden → Docker готов → реальное выключение ВМ; далее ВМ сама не стартует; кнопка «Включить ВМ»/«Выключить ВМ» с `quiesce` + flush + `QEMU.stop`
- [x] 2.4 Подготовка образов перенесена до старта QEMU (`EngineRunner.run`); скачивание/удаление при выключенной ВМ синхронизирует `images.img` сразу; при работающей ВМ образ дождётся выключения/включения
- [x] 2.5 Консоль гостя читается всё время жизни ВМ (логи изнутри гостя продолжают идти после готовности Docker)
- [x] 2.6 Тесты: `GoldenSnapshotTests` обновлены; `./scripts/test.sh --fast` — 40 тестов без падений; `./scripts/ios.sh build` — сборка зелёная
- [ ] 2.7 Проверка на iPhone: первый запуск снимает golden и выключает ВМ, повторный запуск поднимает из снапшота, выключение реально гасит QEMU, образы в Docker без подготовки в госте (код и сборка готовы, на устройстве не проверено)
