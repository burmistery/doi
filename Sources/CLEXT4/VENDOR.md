# lwext4 — вендоринг

Источник: https://github.com/gkostov/lwext4
Фиксированный коммит: `b2d8fe025940cf4091fc40334aedd64d56034cdc` (2026-11-21).
Лицензия: GPL-2.0 (`LICENSE` рядом, запись в корневом `NOTICE`).

Собирается SwiftPM как C-таргет `CLEXT4` напрямую из `.c`:
`src/` (ядро ext4), `blockdev/file_dev.c` (блочное устройство поверх файла
образа), `include/` (публичные заголовки). `cmake/`, `Makefile`, `fs_test/`,
`blockdev` для других платформ и флеш-транслейшены не вендорятся.

## Отличия от upstream

- `include/generated/ext4_config.h` — наш конфиг: ext4 (уровень фич 4),
  journaling, xattr, extents; кэш блоков 16; без флеш-транслейшена.
- `blockdev/linux/file_dev.c` → `blockdev/file_dev.c`, `blockdev/linux/file_dev.h`
  → `include/file_dev.h`.
- `file_dev.c`:
  - добавлены `file_dev_name_set`, `file_dev_part_offset_set`,
    `file_dev_part_size_set` — образ открывается по пути и с учётом смещения
    и размера раздела; `file_dev_name_set` копирует путь в собственный буфер
    (lwext4 открывает файл позже, а Swift-строка живёт только на время вызова);
  - на macOS (`TARGET_OS_OSX`) размер блочного устройства (`/dev/diskN`)
    берётся через `DKIOCGETBLOCKSIZE`/`DKIOCGETBLOCKCOUNT`, т.к.
    `ftello(SEEK_END)` даёт 0; на iOS (где нет `sys/disk.h`) используется
    обычный `fseeko(SEEK_END)` + `ftello()` по файлу;
  - `file_dev_close` делает `fflush` и `fsync` перед `fclose` и возвращает `EIO`
    при ошибке сброса/закрытия.
