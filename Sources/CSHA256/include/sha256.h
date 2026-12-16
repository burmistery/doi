#ifndef STEAD_SHA256_H
#define STEAD_SHA256_H

#include <stddef.h>
#include <stdint.h>

typedef struct {
    uint32_t state[8];
    uint64_t bitlen;
    uint8_t data[64];
    size_t datalen;
} stead_sha256_ctx;

void stead_sha256_init(stead_sha256_ctx *ctx);
void stead_sha256_update(stead_sha256_ctx *ctx, const uint8_t *data, size_t len);
void stead_sha256_final(stead_sha256_ctx *ctx, uint8_t hash[32]);

#endif
