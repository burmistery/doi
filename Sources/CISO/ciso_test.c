/* SPDX-License-Identifier: GPL-2.0-only OR MIT
 * Copyright (C) 2026 Stead contributors
 *
 * Тест писателя ISO: собирает test.iso из трёх файлов OCI-расклада и
 * складывает исходники рядом, чтобы потом сравнить содержимое.
 * Использование: ciso_test <каталог-вывода>
 */
#include "ciso.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static const char *kIndex = "{\"schemaVersion\":2,\"manifests\":[]}\n";
static const char *kLayout = "{\"imageLayoutVersion\":\"1.0.0\"}\n";
static const char *kDigest = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

typedef struct {
    uint8_t *data;
    uint64_t size;
} MemCtx;

static int mem_read(void *ctx, uint64_t offset, uint8_t *buf, size_t len) {
    MemCtx *m = (MemCtx *)ctx;
    if (offset + len > m->size) return 1;
    memcpy(buf, m->data + offset, len);
    return 0;
}

typedef struct {
    FILE *fp;
    size_t written;
} OutCtx;

static int file_write(void *ctx, const uint8_t *data, size_t len) {
    OutCtx *o = (OutCtx *)ctx;
    if (fwrite(data, 1, len, o->fp) != len) return 1;
    o->written += len;
    return 0;
}

static int put_file(const char *dir, const char *rel, const uint8_t *data, size_t size) {
    char path[1024];
    snprintf(path, sizeof(path), "%s/%s", dir, rel);
    FILE *fp = fopen(path, "wb");
    if (!fp) return 1;
    int ok = size == 0 || fwrite(data, 1, size, fp) == size;
    fclose(fp);
    return ok ? 0 : 1;
}

int main(int argc, char **argv) {
    const char *dir = argc > 1 ? argv[1] : "ciso-test-out";
    char cmd[1200];
    snprintf(cmd, sizeof(cmd), "mkdir -p '%s/blobs/sha256'", dir);
    if (system(cmd) != 0) { fprintf(stderr, "mkdir failed\n"); return 1; }

    size_t index_size = strlen(kIndex);
    size_t layout_size = strlen(kLayout);
    size_t blob_size = 4096;
    uint8_t *blob = (uint8_t *)malloc(blob_size);
    if (!blob) return 1;
    for (size_t i = 0; i < blob_size; i++) blob[i] = (uint8_t)((i * 37u + 11u) & 0xFFu);

    char blob_rel[128];
    snprintf(blob_rel, sizeof(blob_rel), "blobs/sha256/%s", kDigest);

    if (put_file(dir, "index.json", (const uint8_t *)kIndex, index_size) ||
        put_file(dir, "oci-layout", (const uint8_t *)kLayout, layout_size) ||
        put_file(dir, blob_rel, blob, blob_size)) {
        fprintf(stderr, "не удалось записать исходники\n");
        free(blob);
        return 1;
    }

    MemCtx mem = {blob, blob_size};
    ciso_file files[3];
    memset(files, 0, sizeof(files));
    files[0].path = "index.json";
    files[0].data = (const uint8_t *)kIndex;
    files[0].size = index_size;
    files[1].path = "oci-layout";
    files[1].data = (const uint8_t *)kLayout;
    files[1].size = layout_size;
    files[2].path = blob_rel;
    files[2].size = blob_size;
    files[2].read = mem_read;
    files[2].read_ctx = &mem;

    char iso_path[1024];
    snprintf(iso_path, sizeof(iso_path), "%s/test.iso", dir);
    FILE *fp = fopen(iso_path, "wb");
    if (!fp) { fprintf(stderr, "не удалось открыть %s\n", iso_path); free(blob); return 1; }
    OutCtx out = {fp, 0};
    int rc = ciso_write(files, 3, file_write, &out);
    if (fclose(fp) != 0 && rc == CISO_OK) rc = CISO_ERR_IO;
    if (rc != CISO_OK) {
        fprintf(stderr, "ciso_write: ошибка %d\n", rc);
        free(blob);
        return 1;
    }
    printf("test.iso: %zu байт (%zu секторов)\n", out.written, out.written / 2048);
    free(blob);
    return 0;
}
