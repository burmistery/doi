/* SPDX-License-Identifier: GPL-2.0-only OR MIT
 * Copyright (C) 2026 Stead contributors */

#include "ciso.h"

#include <stdlib.h>
#include <string.h>

#define CISO_SECTOR 2048u
#define CISO_CHUNK (1u << 20)
#define CISO_MAX_IDENT 207u

typedef struct CisoDir CisoDir;

typedef struct {
    unsigned char ident[256];
    size_t ident_len;
    const uint8_t *data;
    uint64_t size;
    ciso_read_fn read;
    void *read_ctx;
    uint32_t extent;
} CisoImageFile;

struct CisoDir {
    unsigned char ident[256];
    size_t ident_len;
    CisoDir *parent;
    int number;
    CisoDir **subdirs;
    size_t nsubs;
    size_t capsubs;
    CisoImageFile *files;
    size_t nfiles;
    size_t capfiles;
    uint32_t extent;
    uint32_t length;
};

typedef struct {
    unsigned char ident[256];
    size_t ident_len;
    int is_dir;
    CisoDir *dir;
    CisoImageFile *file;
    size_t rec_len;
} Rec;

/* ---------- числа в обеих копиях ---------- */

static void put_le16(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)(v & 0xFF);
    p[1] = (uint8_t)(v >> 8);
}

static void put_be16(uint8_t *p, uint16_t v) {
    p[0] = (uint8_t)(v >> 8);
    p[1] = (uint8_t)(v & 0xFF);
}

static void put_le32(uint8_t *p, uint32_t v) {
    for (int i = 0; i < 4; i++) p[i] = (uint8_t)(v >> (8 * i));
}

static void put_be32(uint8_t *p, uint32_t v) {
    for (int i = 0; i < 4; i++) p[i] = (uint8_t)(v >> (8 * (3 - i)));
}

static void put_both16(uint8_t *p, uint16_t v) {
    put_le16(p, v);
    put_be16(p + 2, v);
}

static void put_both32(uint8_t *p, uint32_t v) {
    put_le32(p, v);
    put_be32(p + 4, v);
}

/* ---------- дерево путей ---------- */

static void dir_free(CisoDir *dir) {
    if (!dir) return;
    for (size_t i = 0; i < dir->nsubs; i++) dir_free(dir->subdirs[i]);
    free(dir->subdirs);
    free(dir->files);
    free(dir);
}

static CisoDir *dir_new(const unsigned char *ident, size_t ident_len, CisoDir *parent) {
    CisoDir *dir = (CisoDir *)calloc(1, sizeof(*dir));
    if (!dir) return NULL;
    memcpy(dir->ident, ident, ident_len);
    dir->ident_len = ident_len;
    dir->parent = parent;
    return dir;
}

static int make_ident(const char *name, int is_dir, unsigned char *out, size_t *out_len) {
    size_t len = 0;
    if (!name || !*name) return CISO_ERR_PATH;
    for (const unsigned char *p = (const unsigned char *)name; *p; p++) {
        unsigned char c = *p;
        if (c >= 'a' && c <= 'z') c = (unsigned char)(c - 0x20);
        else if (!((c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') ||
                   c == '_' || c == '-' || c == '.'))
            c = '_';
        if (len >= 255) return CISO_ERR_NAME;
        out[len++] = c;
    }
    if (!is_dir) {
        if (len + 2 > 255) return CISO_ERR_NAME;
        out[len++] = ';';
        out[len++] = '1';
    }
    if (len == 0 || len > CISO_MAX_IDENT) return CISO_ERR_NAME;
    *out_len = len;
    return CISO_OK;
}

static CisoDir *find_subdir(CisoDir *dir, const unsigned char *ident, size_t ident_len) {
    for (size_t i = 0; i < dir->nsubs; i++) {
        CisoDir *sub = dir->subdirs[i];
        if (sub->ident_len == ident_len && memcmp(sub->ident, ident, ident_len) == 0)
            return sub;
    }
    return NULL;
}

static int dir_has_file(CisoDir *dir, const unsigned char *ident, size_t ident_len) {
    for (size_t i = 0; i < dir->nfiles; i++) {
        CisoImageFile *f = &dir->files[i];
        if (f->ident_len == ident_len && memcmp(f->ident, ident, ident_len) == 0) return 1;
    }
    return 0;
}

static int add_file(CisoDir *dir, const ciso_file *src, const unsigned char *ident, size_t ident_len) {
    if (ident_len == 0) return CISO_ERR_NAME;
    if (dir_has_file(dir, ident, ident_len) || find_subdir(dir, ident, ident_len))
        return CISO_ERR_DUPLICATE;
    if (src->size > 0xFFFFFFFFull) return CISO_ERR_TOO_LARGE;
    if (dir->nfiles == dir->capfiles) {
        size_t cap = dir->capfiles ? dir->capfiles * 2 : 8;
        CisoImageFile *grown = (CisoImageFile *)realloc(dir->files, cap * sizeof(*grown));
        if (!grown) return CISO_ERR_NOMEM;
        dir->files = grown;
        dir->capfiles = cap;
    }
    CisoImageFile *file = &dir->files[dir->nfiles++];
    memset(file, 0, sizeof(*file));
    memcpy(file->ident, ident, ident_len);
    file->ident_len = ident_len;
    file->data = src->data;
    file->size = src->size;
    file->read = src->read;
    file->read_ctx = src->read_ctx;
    return CISO_OK;
}

static int add_subdir(CisoDir *parent, const unsigned char *ident, size_t ident_len, CisoDir **out) {
    CisoDir *existing = find_subdir(parent, ident, ident_len);
    if (existing) {
        *out = existing;
        return CISO_OK;
    }
    if (dir_has_file(parent, ident, ident_len)) return CISO_ERR_DUPLICATE;
    if (parent->nsubs == parent->capsubs) {
        size_t cap = parent->capsubs ? parent->capsubs * 2 : 4;
        CisoDir **grown = (CisoDir **)realloc(parent->subdirs, cap * sizeof(*grown));
        if (!grown) return CISO_ERR_NOMEM;
        parent->subdirs = grown;
        parent->capsubs = cap;
    }
    CisoDir *child = dir_new(ident, ident_len, parent);
    if (!child) return CISO_ERR_NOMEM;
    parent->subdirs[parent->nsubs++] = child;
    *out = child;
    return CISO_OK;
}

static int add_path(CisoDir *root, const ciso_file *src) {
    const char *path = src->path;
    if (!path || !*path || path[0] == '/' || path[strlen(path) - 1] == '/')
        return CISO_ERR_PATH;

    CisoDir *dir = root;
    const char *p = path;
    for (;;) {
        const char *slash = strchr(p, '/');
        size_t comp_len = slash ? (size_t)(slash - p) : strlen(p);
        if (comp_len == 0 || comp_len > 200) return CISO_ERR_PATH;
        char comp[256];
        if (comp_len >= sizeof(comp)) return CISO_ERR_PATH;
        memcpy(comp, p, comp_len);
        comp[comp_len] = '\0';
        if (strcmp(comp, ".") == 0 || strcmp(comp, "..") == 0 || strchr(comp, '\\'))
            return CISO_ERR_PATH;

        unsigned char ident[256];
        size_t ident_len = 0;
        int is_dir = slash != NULL;
        int rc = make_ident(comp, is_dir, ident, &ident_len);
        if (rc != CISO_OK) return rc;

        if (is_dir) {
            CisoDir *next = NULL;
            rc = add_subdir(dir, ident, ident_len, &next);
            if (rc != CISO_OK) return rc;
            dir = next;
            p = slash + 1;
            if (!*p) return CISO_ERR_PATH;
        } else {
            rc = add_file(dir, src, ident, ident_len);
            if (rc != CISO_OK) return rc;
            return CISO_OK;
        }
    }
}

/* ---------- записи каталогов ---------- */

static int ident_cmp(const unsigned char *a, size_t alen, const unsigned char *b, size_t blen) {
    size_t n = alen < blen ? alen : blen;
    int c = memcmp(a, b, n);
    if (c != 0) return c;
    if (alen < blen) return -1;
    if (alen > blen) return 1;
    return 0;
}

static int rec_cmp(const void *pa, const void *pb) {
    const Rec *a = (const Rec *)pa;
    const Rec *b = (const Rec *)pb;
    return ident_cmp(a->ident, a->ident_len, b->ident, b->ident_len);
}

static size_t rec_length(size_t ident_len) {
    return 33 + ident_len + ((ident_len % 2 == 0) ? 1 : 0);
}

/* Собирает отсортированные записи каталога (подкаталоги и файлы вместе).
 * Возвращает 0 при успехе; caller освобождает массив. */
static int dir_records(CisoDir *dir, Rec **out, size_t *out_n) {
    size_t n = dir->nsubs + dir->nfiles;
    Rec *recs = (Rec *)calloc(n ? n : 1, sizeof(*recs));
    if (!recs) return CISO_ERR_NOMEM;
    size_t k = 0;
    for (size_t i = 0; i < dir->nsubs; i++, k++) {
        CisoDir *sub = dir->subdirs[i];
        memcpy(recs[k].ident, sub->ident, sub->ident_len);
        recs[k].ident_len = sub->ident_len;
        recs[k].is_dir = 1;
        recs[k].dir = sub;
        recs[k].rec_len = rec_length(sub->ident_len);
    }
    for (size_t i = 0; i < dir->nfiles; i++, k++) {
        CisoImageFile *f = &dir->files[i];
        memcpy(recs[k].ident, f->ident, f->ident_len);
        recs[k].ident_len = f->ident_len;
        recs[k].is_dir = 0;
        recs[k].file = f;
        recs[k].rec_len = rec_length(f->ident_len);
    }
    if (n > 1) qsort(recs, n, sizeof(*recs), rec_cmp);
    *out = recs;
    *out_n = n;
    return CISO_OK;
}

static int file_cmp_qsort(const void *pa, const void *pb) {
    const CisoImageFile *a = (const CisoImageFile *)pa;
    const CisoImageFile *b = (const CisoImageFile *)pb;
    return ident_cmp(a->ident, a->ident_len, b->ident, b->ident_len);
}

static uint32_t dir_length(CisoDir *dir) {
    size_t offset = 34 + 34; /* "." и ".." */
    Rec *recs = NULL;
    size_t n = 0;
    if (dir_records(dir, &recs, &n) != CISO_OK) return 0;
    for (size_t i = 0; i < n; i++) {
        size_t pos = offset % CISO_SECTOR;
        if (pos + recs[i].rec_len > CISO_SECTOR) offset += CISO_SECTOR - pos;
        offset += recs[i].rec_len;
    }
    free(recs);
    size_t sectors = (offset + CISO_SECTOR - 1) / CISO_SECTOR;
    if (sectors == 0) sectors = 1;
    uint64_t length = (uint64_t)sectors * CISO_SECTOR;
    if (length > 0xFFFFFFFFull) return 0;
    return (uint32_t)length;
}

/* ---------- сборка заголовка ---------- */

static void write_dir_record(uint8_t *rec, const unsigned char *ident, size_t ident_len,
                             uint32_t extent, uint32_t size, int is_dir) {
    size_t len = rec_length(ident_len);
    memset(rec, 0, len);
    rec[0] = (uint8_t)len;
    put_both32(rec + 2, extent);
    put_both32(rec + 10, size);
    /* Фиксированная дата: 2026-01-01 00:00:00. */
    rec[18] = 126;
    rec[19] = 1;
    rec[20] = 1;
    rec[25] = is_dir ? 0x02 : 0x00;
    put_both16(rec + 28, 1);
    rec[32] = (uint8_t)ident_len;
    memcpy(rec + 33, ident, ident_len);
}

typedef struct {
    uint8_t *data;
    size_t cap;
    size_t len;
    int overflow;
} DirBuf;

static void dirbuf_append(DirBuf *b, const uint8_t *rec, size_t len) {
    size_t pos = b->len % CISO_SECTOR;
    if (pos + len > CISO_SECTOR) {
        size_t pad = CISO_SECTOR - pos;
        if (b->len + pad + len > b->cap) { b->overflow = 1; return; }
        memset(b->data + b->len, 0, pad);
        b->len += pad;
    }
    if (b->len + len > b->cap) { b->overflow = 1; return; }
    memcpy(b->data + b->len, rec, len);
    b->len += len;
}

static int fill_directory(CisoDir *dir, uint8_t *buf) {
    DirBuf b = {buf, dir->length, 0, 0};
    unsigned char zero[1] = {0};
    unsigned char one[1] = {1};
    uint8_t rec[256];

    size_t len = rec_length(1);
    write_dir_record(rec, zero, 1, dir->extent, dir->length, 1);
    dirbuf_append(&b, rec, len);

    CisoDir *parent = dir->parent ? dir->parent : dir;
    write_dir_record(rec, one, 1, parent->extent, parent->length, 1);
    dirbuf_append(&b, rec, len);

    Rec *recs = NULL;
    size_t n = 0;
    int rc = dir_records(dir, &recs, &n);
    if (rc != CISO_OK) return rc;
    for (size_t i = 0; i < n; i++) {
        Rec *r = &recs[i];
        if (r->is_dir)
            write_dir_record(rec, r->ident, r->ident_len, r->dir->extent, r->dir->length, 1);
        else
            write_dir_record(rec, r->ident, r->ident_len, r->file->extent,
                             (uint32_t)r->file->size, 0);
        dirbuf_append(&b, rec, r->rec_len);
    }
    free(recs);
    return b.overflow ? CISO_ERR_NOMEM : CISO_OK;
}

static void fill_pvd(uint8_t *pvd, uint32_t total_sectors, uint32_t path_table_size,
                     uint32_t path_l, uint32_t path_m, CisoDir *root) {
    memset(pvd, 0, CISO_SECTOR);
    pvd[0] = 1;
    memcpy(pvd + 1, "CD001", 5);
    pvd[6] = 1;
    memset(pvd + 8, 0x20, 32); /* system identifier — пробелы */
    const char *volume = "STEAD_OCI";
    memset(pvd + 40, 0x20, 32);
    memcpy(pvd + 40, volume, strlen(volume));
    put_both32(pvd + 80, total_sectors);
    put_both16(pvd + 120, 1); /* volume set size */
    put_both16(pvd + 124, 1); /* sequence number */
    put_both16(pvd + 128, (uint16_t)CISO_SECTOR);
    put_both32(pvd + 132, path_table_size);
    put_le32(pvd + 140, path_l);
    put_be32(pvd + 148, path_m);
    unsigned char zero[1] = {0};
    write_dir_record(pvd + 156, zero, 1, root->extent, root->length, 1);
    memset(pvd + 190, 0x20, 813 - 190);
    const char *date = "2026010100000000";
    const size_t dates[4] = {813, 830, 847, 864};
    for (int i = 0; i < 4; i++) {
        memcpy(pvd + dates[i], date, 16);
        pvd[dates[i] + 16] = 0;
    }
    pvd[881] = 1;
}

static void fill_terminator(uint8_t *term) {
    memset(term, 0, CISO_SECTOR);
    term[0] = 255;
    memcpy(term + 1, "CD001", 5);
    term[6] = 1;
}

static size_t put_path_entry(uint8_t *out, int big_endian, const unsigned char *ident,
                             size_t ident_len, uint32_t extent, uint16_t parent) {
    out[0] = (uint8_t)ident_len;
    out[1] = 0;
    if (big_endian) {
        put_be32(out + 2, extent);
        put_be16(out + 6, parent);
    } else {
        put_le32(out + 2, extent);
        put_le16(out + 6, parent);
    }
    memcpy(out + 8, ident, ident_len);
    size_t len = 8 + ident_len;
    if (ident_len % 2 == 1) out[len++] = 0;
    return len;
}

/* ---------- вывод ---------- */

static int emit(ciso_write_fn write_fn, void *ctx, const uint8_t *data, size_t len) {
    while (len > 0) {
        size_t part = len > CISO_CHUNK ? CISO_CHUNK : len;
        if (write_fn(ctx, data, part) != 0) return CISO_ERR_IO;
        data += part;
        len -= part;
    }
    return CISO_OK;
}

static int write_file_part(const CisoImageFile *file, uint64_t offset, ciso_write_fn write_fn,
                           void *ctx, uint8_t *scratch) {
    uint64_t remaining = file->size;
    uint64_t pos = offset;
    while (remaining > 0) {
        size_t want = remaining > CISO_CHUNK ? CISO_CHUNK : (size_t)remaining;
        if (file->read) {
            if (file->read(file->read_ctx, pos, scratch, want) != 0) return CISO_ERR_IO;
            int rc = emit(write_fn, ctx, scratch, want);
            if (rc != CISO_OK) return rc;
        } else {
            if (!file->data) return CISO_ERR_IO;
            int rc = emit(write_fn, ctx, file->data + pos, want);
            if (rc != CISO_OK) return rc;
        }
        pos += want;
        remaining -= want;
    }
    return CISO_OK;
}

int ciso_write(const ciso_file *files, size_t n, ciso_write_fn write_fn, void *ctx) {
    // Пустой ISO (без файлов) — допустимый образ: нужен как постоянный
    // ro-диск `vdc`, чтобы набор устройств не зависел от наличия образов.
    if (!write_fn || (n > 0 && !files)) return CISO_ERR_ARG;

    int rc = CISO_OK;
    CisoDir *root = NULL;
    CisoDir **dirs = NULL;
    size_t ndirs = 0, capdirs = 0;

    unsigned char root_id_init[1] = {0};
    root = dir_new(root_id_init, 1, NULL);
    if (!root) return CISO_ERR_NOMEM;

    for (size_t i = 0; i < n; i++) {
        rc = add_path(root, &files[i]);
        if (rc != CISO_OK) goto done;
    }

    /* Обход в ширину: root, потом дети по алфавиту. */
    capdirs = 16;
    dirs = (CisoDir **)malloc(capdirs * sizeof(*dirs));
    if (!dirs) { rc = CISO_ERR_NOMEM; goto done; }
    dirs[ndirs++] = root;
    for (size_t i = 0; i < ndirs; i++) {
        CisoDir *dir = dirs[i];
        if (dir->nfiles > 1) qsort(dir->files, dir->nfiles, sizeof(*dir->files), file_cmp_qsort);
        Rec *recs = NULL;
        size_t nrec = 0;
        rc = dir_records(dir, &recs, &nrec);
        if (rc != CISO_OK) goto done;
        for (size_t j = 0; j < nrec; j++) {
            if (!recs[j].is_dir) continue;
            if (ndirs == capdirs) {
                size_t cap = capdirs * 2;
                CisoDir **grown = (CisoDir **)realloc(dirs, cap * sizeof(*grown));
                if (!grown) { free(recs); rc = CISO_ERR_NOMEM; goto done; }
                dirs = grown;
                capdirs = cap;
            }
            dirs[ndirs++] = recs[j].dir;
        }
        free(recs);
    }

    for (size_t i = 0; i < ndirs; i++) dirs[i]->number = (int)(i + 1);

    /* Path table L и M. */
    size_t path_table_size = 0;
    for (size_t i = 0; i < ndirs; i++) {
        size_t idlen = (i == 0) ? 1 : dirs[i]->ident_len;
        path_table_size += 8 + idlen + ((idlen % 2 == 1) ? 1 : 0);
    }
    if (path_table_size > 0xFFFFFFFFul) { rc = CISO_ERR_TOO_LARGE; goto done; }
    uint64_t pt_sectors = (path_table_size + CISO_SECTOR - 1) / CISO_SECTOR;
    if (pt_sectors == 0) pt_sectors = 1;
    uint32_t path_l = 18;
    uint64_t path_m64 = path_l + pt_sectors;
    if (path_m64 + pt_sectors > 0xFFFFFFFFull) { rc = CISO_ERR_TOO_LARGE; goto done; }
    uint32_t path_m = (uint32_t)path_m64;

    uint64_t next = path_m64 + pt_sectors;
    for (size_t i = 0; i < ndirs; i++) {
        CisoDir *dir = dirs[i];
        uint32_t length = dir_length(dir);
        if (length == 0) { rc = CISO_ERR_TOO_LARGE; goto done; }
        if (next + length / CISO_SECTOR > 0xFFFFFFFFull) { rc = CISO_ERR_TOO_LARGE; goto done; }
        dir->extent = (uint32_t)next;
        dir->length = length;
        next += length / CISO_SECTOR;
    }
    uint64_t first_file_sector = next;
    uint64_t total_sectors = next;
    for (size_t i = 0; i < ndirs; i++) {
        CisoDir *dir = dirs[i];
        for (size_t j = 0; j < dir->nfiles; j++) {
            CisoImageFile *file = &dir->files[j];
            file->extent = (uint32_t)next;
            uint64_t sectors = (file->size + CISO_SECTOR - 1) / CISO_SECTOR;
            next += sectors;
            if (next > 0xFFFFFFFFull) { rc = CISO_ERR_TOO_LARGE; goto done; }
        }
    }
    total_sectors = next;

    /* Заголовок: системная область, PVD, терминатор, path table, каталоги. */
    size_t header_size = (size_t)first_file_sector * CISO_SECTOR;
    uint8_t *header = (uint8_t *)calloc(header_size, 1);
    if (!header) { rc = CISO_ERR_NOMEM; goto done; }

    fill_pvd(header + 16 * CISO_SECTOR, (uint32_t)total_sectors, (uint32_t)path_table_size,
             path_l, path_m, root);
    fill_terminator(header + 17 * CISO_SECTOR);

    uint8_t *ptl = header + (size_t)path_l * CISO_SECTOR;
    uint8_t *ptm = header + (size_t)path_m * CISO_SECTOR;
    size_t ptoff = 0;
    for (size_t i = 0; i < ndirs; i++) {
        CisoDir *dir = dirs[i];
        unsigned char root_id[1] = {0};
        const unsigned char *id = dir->ident;
        size_t idlen = dir->ident_len;
        if (dir->parent == NULL) {
            id = root_id;
            idlen = 1;
        }
        uint16_t parent = dir->parent ? (uint16_t)dir->parent->number : 1;
        size_t entry_len = put_path_entry(ptl + ptoff, 0, id, idlen, dir->extent, parent);
        (void)put_path_entry(ptm + ptoff, 1, id, idlen, dir->extent, parent);
        ptoff += entry_len;
    }

    for (size_t i = 0; i < ndirs; i++) {
        uint8_t *dst = header + (size_t)dirs[i]->extent * CISO_SECTOR;
        rc = fill_directory(dirs[i], dst);
        if (rc != CISO_OK) { free(header); goto done; }
    }

    rc = emit(write_fn, ctx, header, header_size);
    free(header);
    if (rc != CISO_OK) goto done;

    uint8_t *scratch = (uint8_t *)malloc(CISO_CHUNK);
    uint8_t zeros[CISO_SECTOR];
    memset(zeros, 0, sizeof(zeros));
    if (!scratch) { rc = CISO_ERR_NOMEM; goto done; }

    for (size_t i = 0; i < ndirs && rc == CISO_OK; i++) {
        CisoDir *dir = dirs[i];
        for (size_t j = 0; j < dir->nfiles && rc == CISO_OK; j++) {
            CisoImageFile *file = &dir->files[j];
            rc = write_file_part(file, 0, write_fn, ctx, scratch);
            if (rc != CISO_OK) break;
            size_t rem = (size_t)(file->size % CISO_SECTOR);
            if (rem != 0) rc = emit(write_fn, ctx, zeros, CISO_SECTOR - rem);
        }
    }
    free(scratch);

done:
    dir_free(root);
    free(dirs);
    return rc;
}
