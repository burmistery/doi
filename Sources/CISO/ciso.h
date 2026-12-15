/* SPDX-License-Identifier: GPL-2.0-only OR MIT
 * Copyright (C) 2026 Stead contributors
 *
 * Минимальный писатель ISO 9660 Level 3 (без Joliet и Rock Ridge) для
 * OCI-расклада: index.json, oci-layout, blobs/sha256/<hex>.
 *
 * Сборка standalone: cc -O2 Sources/CISO/ciso.c scripts/ciso-test/ciso_test.c -o ciso_test
 * В iOS-таргет линкуется как обычный C-файл: ни FILE*, ни Foundation.
 */
#ifndef CISO_H
#define CISO_H

#include <stddef.h>
#include <stdint.h>

/* Коды возврата ciso_write: 0 — успех, отрицательные — ошибка. */
enum {
    CISO_OK = 0,
    CISO_ERR_ARG = -1,        /* пустой список, нулевой колбэк и т. п. */
    CISO_ERR_NOMEM = -2,      /* не хватило памяти под раскладку */
    CISO_ERR_PATH = -3,       /* недопустимый путь внутри образа */
    CISO_ERR_DUPLICATE = -4,  /* путь повторяется */
    CISO_ERR_NAME = -5,       /* имя не влезает в ISO 9660 */
    CISO_ERR_TOO_LARGE = -6,  /* файл больше 4 ГиБ / образ больше 2^32 секторов */
    CISO_ERR_IO = -7          /* ошибка write_fn или read_fn */
};

/* Последовательный приёмник байтов образа. Вызывается порциями до 1 МиБ.
 * Возвращает 0 при успехе, любое иное значение — ошибка записи. */
typedef int (*ciso_write_fn)(void *ctx, const uint8_t *data, size_t len);

/* Потоковое чтение содержимого файла: заполнить buf[0..len) начиная со
 * смещения offset. Возвращает 0 при успехе. */
typedef int (*ciso_read_fn)(void *ctx, uint64_t offset, uint8_t *buf, size_t len);

/* Описание файла в образе. path — путь внутри ISO через '/', без ведущего
 * и завершающего '/'. Данные либо лежат в data (size байт), либо читаются
 * колбэком read(read_ctx, ...); если заданы оба, предпочтителен read. */
typedef struct {
    const char *path;
    const uint8_t *data;
    uint64_t size;
    ciso_read_fn read;
    void *read_ctx;
} ciso_file;

/* Пишет полный ISO-образ: системная область (LBA 0..15), PVD (16),
 * терминатор (17), path table L/M, каталоги и файлы подряд по секторам
 * 2048 Б. Имена в верхнем регистре, у файлов суффикс ";1". Содержимое
 * файлов не собирается в памяти: к write_fn уходят порции по 1 МиБ. */
int ciso_write(const ciso_file *files, size_t n, ciso_write_fn write_fn, void *ctx);

#endif /* CISO_H */
