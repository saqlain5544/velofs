#include "velo_internal.h"

#include <CommonCrypto/CommonDigest.h>
#include <errno.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#if defined(__aarch64__)
#include <arm_acle.h>
#include <arm_neon.h>
#endif

/* =========================================================================
 * 1. Hardware-Accelerated Castagnoli CRC32C
 * ========================================================================= */

#if !defined(__ARM_FEATURE_CRC32)
static uint32_t velo_crc32c_sw(uint32_t c, const uint8_t *data, size_t len) {
    for (size_t i = 0; i < len; i++) {
        c ^= data[i];
        for (int b = 0; b < 8; b++) {
            c = (c & 1u) ? ((c >> 1) ^ 0x82F63B78u) : (c >> 1);
        }
    }
    return c;
}
#endif

uint32_t velo_crc32c(uint32_t crc, const uint8_t *data, size_t len) {
    if (!data || len == 0) {
        return crc;
    }

    uint32_t c = crc ^ 0xFFFFFFFFu;
    const uint8_t *p = data;

#if defined(__ARM_FEATURE_CRC32)
    while (len > 0 && (((uintptr_t)p) & 7u) != 0u) {
        c = __crc32cb(c, *p++);
        len--;
    }

    while (len >= 32u) {
        uint64_t v0, v1, v2, v3;
        memcpy(&v0, p, 8u);
        memcpy(&v1, p + 8u, 8u);
        memcpy(&v2, p + 16u, 8u);
        memcpy(&v3, p + 24u, 8u);
        c = __crc32cd(c, v0);
        c = __crc32cd(c, v1);
        c = __crc32cd(c, v2);
        c = __crc32cd(c, v3);
        p += 32u;
        len -= 32u;
    }

    while (len >= 8u) {
        uint64_t v;
        memcpy(&v, p, 8u);
        c = __crc32cd(c, v);
        p += 8u;
        len -= 8u;
    }

    while (len > 0) {
        c = __crc32cb(c, *p++);
        len--;
    }
#else
    c = velo_crc32c_sw(c, p, len);
#endif

    return c ^ 0xFFFFFFFFu;
}

/* =========================================================================
 * 2. Spec-Compliant BLAKE3 with ARM64 NEON 4-Chunk Vectorization
 * ========================================================================= */

#define VELO_B3_OUT_LEN     32u
#define VELO_B3_BLOCK_LEN   64u
#define VELO_B3_CHUNK_LEN   1024u
#define VELO_B3_MAX_DEPTH   54u

#define VELO_B3_CHUNK_START (1u << 0)
#define VELO_B3_CHUNK_END   (1u << 1)
#define VELO_B3_PARENT      (1u << 2)
#define VELO_B3_ROOT        (1u << 3)

static const uint32_t VELO_B3_IV[8] = {
    0x6A09E667u, 0xBB67AE85u, 0x3C6EF372u, 0xA54FF53Au,
    0x510E527Fu, 0x9B05688Cu, 0x1F83D9ABu, 0x5BE0CD19u
};

static const uint8_t VELO_B3_MSG_SCHEDULE[7][16] = {
    { 0,  1,  2,  3,  4,  5,  6,  7,  8,  9, 10, 11, 12, 13, 14, 15},
    { 2,  6,  3, 10,  7,  0,  4, 13,  1, 11, 12,  5,  9, 14, 15,  8},
    { 3,  4, 10, 12, 13,  2,  7, 14,  6,  5,  9,  0, 11, 15,  8,  1},
    {10,  7, 12,  9, 14,  3, 13, 15,  4,  0, 11,  2,  5,  8,  1,  6},
    {12, 13,  9, 11, 15, 10, 14,  8,  7,  2,  5,  3,  0,  1,  6,  4},
    { 9, 14, 11,  5,  8, 12, 15,  1, 13,  3,  0, 10,  2,  6,  4,  7},
    {11, 15,  5,  0,  1,  9,  8,  6, 14, 10,  2, 12,  3,  4,  7, 13}
};

static inline uint32_t b3_rotr32(uint32_t x, uint32_t n) {
    return (x >> n) | (x << (32u - n));
}

static inline uint32_t b3_load_le32(const uint8_t *p) {
    uint32_t v;
    memcpy(&v, p, sizeof(v));
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
    return __builtin_bswap32(v);
#else
    return v;
#endif
}

static inline void b3_store_le32(uint8_t *p, uint32_t v) {
#if defined(__BYTE_ORDER__) && __BYTE_ORDER__ == __ORDER_BIG_ENDIAN__
    v = __builtin_bswap32(v);
#endif
    memcpy(p, &v, sizeof(v));
}

static inline void b3_g(
    uint32_t state[16],
    size_t a, size_t b, size_t c, size_t d,
    uint32_t mx, uint32_t my
) {
    state[a] = state[a] + state[b] + mx;
    state[d] = b3_rotr32(state[d] ^ state[a], 16u);
    state[c] = state[c] + state[d];
    state[b] = b3_rotr32(state[b] ^ state[c], 12u);
    state[a] = state[a] + state[b] + my;
    state[d] = b3_rotr32(state[d] ^ state[a], 8u);
    state[c] = state[c] + state[d];
    state[b] = b3_rotr32(state[b] ^ state[c], 7u);
}

static void b3_round_scalar(uint32_t state[16], const uint32_t m[16], size_t round) {
    const uint8_t *s = VELO_B3_MSG_SCHEDULE[round];
    b3_g(state, 0, 4,  8, 12, m[s[ 0]], m[s[ 1]]);
    b3_g(state, 1, 5,  9, 13, m[s[ 2]], m[s[ 3]]);
    b3_g(state, 2, 6, 10, 14, m[s[ 4]], m[s[ 5]]);
    b3_g(state, 3, 7, 11, 15, m[s[ 6]], m[s[ 7]]);
    b3_g(state, 0, 5, 10, 15, m[s[ 8]], m[s[ 9]]);
    b3_g(state, 1, 6, 11, 12, m[s[10]], m[s[11]]);
    b3_g(state, 2, 7,  8, 13, m[s[12]], m[s[13]]);
    b3_g(state, 3, 4,  9, 14, m[s[14]], m[s[15]]);
}

static void b3_compress_cv(
    const uint32_t cv[8],
    const uint8_t block[VELO_B3_BLOCK_LEN],
    uint64_t counter,
    uint32_t block_len,
    uint32_t flags,
    uint32_t out_cv[8]
) {
    uint32_t m[16];
    for (size_t i = 0; i < 16u; i++) {
        m[i] = b3_load_le32(block + i * 4u);
    }

    uint32_t state[16] = {
        cv[0], cv[1], cv[2], cv[3],
        cv[4], cv[5], cv[6], cv[7],
        VELO_B3_IV[0], VELO_B3_IV[1], VELO_B3_IV[2], VELO_B3_IV[3],
        (uint32_t)counter, (uint32_t)(counter >> 32), block_len, flags
    };

    for (size_t r = 0; r < 7u; r++) {
        b3_round_scalar(state, m, r);
    }

    for (size_t i = 0; i < 8u; i++) {
        out_cv[i] = state[i] ^ state[i + 8u];
    }
}

#if defined(__ARM_NEON)
static inline uint32x4_t b3_neon_rotr16(uint32x4_t v) {
    return vreinterpretq_u32_u16(vrev32q_u16(vreinterpretq_u16_u32(v)));
}

static inline uint32x4_t b3_neon_rotr12(uint32x4_t v) {
    return vorrq_u32(vshrq_n_u32(v, 12), vshlq_n_u32(v, 20));
}

static inline uint32x4_t b3_neon_rotr8(uint32x4_t v) {
    return vorrq_u32(vshrq_n_u32(v, 8), vshlq_n_u32(v, 24));
}

static inline uint32x4_t b3_neon_rotr7(uint32x4_t v) {
    return vorrq_u32(vshrq_n_u32(v, 7), vshlq_n_u32(v, 25));
}

static inline void b3_neon_g(
    uint32x4_t state[16],
    size_t a, size_t b, size_t c, size_t d,
    uint32x4_t mx, uint32x4_t my
) {
    state[a] = vaddq_u32(vaddq_u32(state[a], state[b]), mx);
    state[d] = b3_neon_rotr16(veorq_u32(state[d], state[a]));
    state[c] = vaddq_u32(state[c], state[d]);
    state[b] = b3_neon_rotr12(veorq_u32(state[b], state[c]));
    state[a] = vaddq_u32(vaddq_u32(state[a], state[b]), my);
    state[d] = b3_neon_rotr8(veorq_u32(state[d], state[a]));
    state[c] = vaddq_u32(state[c], state[d]);
    state[b] = b3_neon_rotr7(veorq_u32(state[b], state[c]));
}

static inline void b3_transpose4x4_u32(
    uint32x4_t r0, uint32x4_t r1, uint32x4_t r2, uint32x4_t r3,
    uint32x4_t *c0, uint32x4_t *c1, uint32x4_t *c2, uint32x4_t *c3
) {
    uint32x4_t t0 = vtrn1q_u32(r0, r1);
    uint32x4_t t1 = vtrn2q_u32(r0, r1);
    uint32x4_t t2 = vtrn1q_u32(r2, r3);
    uint32x4_t t3 = vtrn2q_u32(r2, r3);

    *c0 = vreinterpretq_u32_u64(vtrn1q_u64(vreinterpretq_u64_u32(t0), vreinterpretq_u64_u32(t2)));
    *c1 = vreinterpretq_u32_u64(vtrn1q_u64(vreinterpretq_u64_u32(t1), vreinterpretq_u64_u32(t3)));
    *c2 = vreinterpretq_u32_u64(vtrn2q_u64(vreinterpretq_u64_u32(t0), vreinterpretq_u64_u32(t2)));
    *c3 = vreinterpretq_u32_u64(vtrn2q_u64(vreinterpretq_u64_u32(t1), vreinterpretq_u64_u32(t3)));
}

static void b3_hash_4chunks_neon(
    const uint8_t *in,
    uint64_t counter0,
    uint32_t out_cvs[4][8]
) {
    uint32x4_t cv[8];
    for (size_t i = 0; i < 8u; i++) {
        cv[i] = vdupq_n_u32(VELO_B3_IV[i]);
    }

    const uint32_t c_lo_arr[4] = {
        (uint32_t)(counter0 + 0u),
        (uint32_t)(counter0 + 1u),
        (uint32_t)(counter0 + 2u),
        (uint32_t)(counter0 + 3u)
    };
    const uint32_t c_hi_arr[4] = {
        (uint32_t)((counter0 + 0u) >> 32),
        (uint32_t)((counter0 + 1u) >> 32),
        (uint32_t)((counter0 + 2u) >> 32),
        (uint32_t)((counter0 + 3u) >> 32)
    };
    uint32x4_t c_lo = vld1q_u32(c_lo_arr);
    uint32x4_t c_hi = vld1q_u32(c_hi_arr);
    uint32x4_t v_blen = vdupq_n_u32(VELO_B3_BLOCK_LEN);

    const uint8_t *p0 = in;
    const uint8_t *p1 = in + VELO_B3_CHUNK_LEN;
    const uint8_t *p2 = in + 2u * VELO_B3_CHUNK_LEN;
    const uint8_t *p3 = in + 3u * VELO_B3_CHUNK_LEN;

    for (size_t block = 0; block < 16u; block++) {
        uint32_t flags = 0u;
        if (block == 0u) flags |= VELO_B3_CHUNK_START;
        if (block == 15u) flags |= VELO_B3_CHUNK_END;

        size_t off = block * VELO_B3_BLOCK_LEN;
        uint32x4_t m[16];

        for (size_t g = 0; g < 4u; g++) {
            uint32_t buf0[4], buf1[4], buf2[4], buf3[4];
            memcpy(buf0, p0 + off + g * 16u, 16u);
            memcpy(buf1, p1 + off + g * 16u, 16u);
            memcpy(buf2, p2 + off + g * 16u, 16u);
            memcpy(buf3, p3 + off + g * 16u, 16u);
            b3_transpose4x4_u32(
                vld1q_u32(buf0), vld1q_u32(buf1), vld1q_u32(buf2), vld1q_u32(buf3),
                &m[g * 4u + 0u], &m[g * 4u + 1u], &m[g * 4u + 2u], &m[g * 4u + 3u]
            );
        }

        uint32x4_t s[16];
        for (size_t i = 0; i < 8u; i++) {
            s[i] = cv[i];
        }
        s[ 8] = vdupq_n_u32(VELO_B3_IV[0]);
        s[ 9] = vdupq_n_u32(VELO_B3_IV[1]);
        s[10] = vdupq_n_u32(VELO_B3_IV[2]);
        s[11] = vdupq_n_u32(VELO_B3_IV[3]);
        s[12] = c_lo;
        s[13] = c_hi;
        s[14] = v_blen;
        s[15] = vdupq_n_u32(flags);

        for (size_t r = 0; r < 7u; r++) {
            const uint8_t *ms = VELO_B3_MSG_SCHEDULE[r];
            b3_neon_g(s, 0, 4,  8, 12, m[ms[ 0]], m[ms[ 1]]);
            b3_neon_g(s, 1, 5,  9, 13, m[ms[ 2]], m[ms[ 3]]);
            b3_neon_g(s, 2, 6, 10, 14, m[ms[ 4]], m[ms[ 5]]);
            b3_neon_g(s, 3, 7, 11, 15, m[ms[ 6]], m[ms[ 7]]);
            b3_neon_g(s, 0, 5, 10, 15, m[ms[ 8]], m[ms[ 9]]);
            b3_neon_g(s, 1, 6, 11, 12, m[ms[10]], m[ms[11]]);
            b3_neon_g(s, 2, 7,  8, 13, m[ms[12]], m[ms[13]]);
            b3_neon_g(s, 3, 4,  9, 14, m[ms[14]], m[ms[15]]);
        }

        for (size_t i = 0; i < 8u; i++) {
            cv[i] = veorq_u32(s[i], s[i + 8u]);
        }
    }

    uint32x4_t c0, c1, c2, c3;
    b3_transpose4x4_u32(cv[0], cv[1], cv[2], cv[3], &c0, &c1, &c2, &c3);
    vst1q_u32(&out_cvs[0][0], c0);
    vst1q_u32(&out_cvs[1][0], c1);
    vst1q_u32(&out_cvs[2][0], c2);
    vst1q_u32(&out_cvs[3][0], c3);

    b3_transpose4x4_u32(cv[4], cv[5], cv[6], cv[7], &c0, &c1, &c2, &c3);
    vst1q_u32(&out_cvs[0][4], c0);
    vst1q_u32(&out_cvs[1][4], c1);
    vst1q_u32(&out_cvs[2][4], c2);
    vst1q_u32(&out_cvs[3][4], c3);
}
#endif /* __ARM_NEON */

typedef struct {
    uint32_t cv[8];
    uint64_t chunk_counter;
    uint8_t  buf[VELO_B3_BLOCK_LEN];
    uint8_t  buf_len;
    uint8_t  blocks_compressed;
} VeloB3ChunkState;

typedef struct {
    VeloB3ChunkState chunk;
    uint32_t         cv_stack[VELO_B3_MAX_DEPTH][8];
    uint8_t          cv_stack_len;
} VeloB3Hasher;

static void b3_chunk_state_init(VeloB3ChunkState *cs, uint64_t chunk_counter) {
    memcpy(cs->cv, VELO_B3_IV, sizeof(cs->cv));
    cs->chunk_counter = chunk_counter;
    memset(cs->buf, 0, sizeof(cs->buf));
    cs->buf_len = 0u;
    cs->blocks_compressed = 0u;
}

static size_t b3_chunk_state_len(const VeloB3ChunkState *cs) {
    return (size_t)cs->blocks_compressed * VELO_B3_BLOCK_LEN + (size_t)cs->buf_len;
}

static uint32_t b3_chunk_start_flag(const VeloB3ChunkState *cs) {
    return (cs->blocks_compressed == 0u) ? VELO_B3_CHUNK_START : 0u;
}

static void b3_chunk_state_update(VeloB3ChunkState *cs, const uint8_t *input, size_t len) {
    while (len > 0u) {
        if (cs->buf_len == VELO_B3_BLOCK_LEN) {
            uint32_t out_cv[8];
            b3_compress_cv(
                cs->cv,
                cs->buf,
                cs->chunk_counter,
                VELO_B3_BLOCK_LEN,
                b3_chunk_start_flag(cs),
                out_cv
            );
            memcpy(cs->cv, out_cv, sizeof(out_cv));
            cs->blocks_compressed++;
            memset(cs->buf, 0, sizeof(cs->buf));
            cs->buf_len = 0u;
        }

        size_t want = VELO_B3_BLOCK_LEN - cs->buf_len;
        size_t take = (len < want) ? len : want;
        memcpy(cs->buf + cs->buf_len, input, take);
        cs->buf_len = (uint8_t)(cs->buf_len + take);
        input += take;
        len -= take;
    }
}

static void b3_chunk_state_output_cv(const VeloB3ChunkState *cs, uint32_t flags_extra, uint32_t out_cv[8]) {
    uint8_t padded[VELO_B3_BLOCK_LEN];
    memset(padded, 0, sizeof(padded));
    if (cs->buf_len > 0u) {
        memcpy(padded, cs->buf, cs->buf_len);
    }
    uint32_t flags = b3_chunk_start_flag(cs) | VELO_B3_CHUNK_END | flags_extra;
    b3_compress_cv(cs->cv, padded, cs->chunk_counter, cs->buf_len, flags, out_cv);
}

static void b3_parent_cv(
    const uint32_t left_cv[8],
    const uint32_t right_cv[8],
    uint32_t flags_extra,
    uint32_t out_cv[8]
) {
    uint8_t block[VELO_B3_BLOCK_LEN];
    for (size_t i = 0; i < 8u; i++) {
        b3_store_le32(block + i * 4u, left_cv[i]);
        b3_store_le32(block + 32u + i * 4u, right_cv[i]);
    }
    b3_compress_cv(VELO_B3_IV, block, 0ULL, VELO_B3_BLOCK_LEN, VELO_B3_PARENT | flags_extra, out_cv);
}

static void b3_hasher_init(VeloB3Hasher *h) {
    b3_chunk_state_init(&h->chunk, 0ULL);
    h->cv_stack_len = 0u;
}

static void b3_hasher_add_chunk_cv(VeloB3Hasher *h, const uint32_t chunk_cv[8], uint64_t total_chunks) {
    uint32_t new_cv[8];
    memcpy(new_cv, chunk_cv, sizeof(new_cv));

    while ((total_chunks & 1ULL) == 0ULL && h->cv_stack_len > 0u) {
        h->cv_stack_len--;
        uint32_t merged[8];
        b3_parent_cv(h->cv_stack[h->cv_stack_len], new_cv, 0u, merged);
        memcpy(new_cv, merged, sizeof(new_cv));
        total_chunks >>= 1;
    }

    if (h->cv_stack_len < VELO_B3_MAX_DEPTH) {
        memcpy(h->cv_stack[h->cv_stack_len], new_cv, sizeof(new_cv));
        h->cv_stack_len++;
    }
}

static void b3_hasher_update(VeloB3Hasher *h, const uint8_t *input, size_t len) {
    if (!input || len == 0u) {
        return;
    }

    while (len > 0u) {
        if (b3_chunk_state_len(&h->chunk) == VELO_B3_CHUNK_LEN) {
            uint32_t chunk_cv[8];
            b3_chunk_state_output_cv(&h->chunk, 0u, chunk_cv);
            uint64_t total_chunks = h->chunk.chunk_counter + 1ULL;
            b3_hasher_add_chunk_cv(h, chunk_cv, total_chunks);
            b3_chunk_state_init(&h->chunk, total_chunks);
        }

#if defined(__ARM_NEON)
        /* Fast 4-chunk NEON SIMD batch when aligned to chunk start and > 4096 bytes remain */
        while (b3_chunk_state_len(&h->chunk) == 0u && len > (4u * VELO_B3_CHUNK_LEN)) {
            uint32_t cvs[4][8];
            b3_hash_4chunks_neon(input, h->chunk.chunk_counter, cvs);
            for (size_t i = 0; i < 4u; i++) {
                uint64_t total_chunks = h->chunk.chunk_counter + 1ULL;
                b3_hasher_add_chunk_cv(h, cvs[i], total_chunks);
                h->chunk.chunk_counter = total_chunks;
            }
            input += 4u * VELO_B3_CHUNK_LEN;
            len -= 4u * VELO_B3_CHUNK_LEN;
        }
        if (len == 0u) {
            break;
        }
#endif

        size_t want = VELO_B3_CHUNK_LEN - b3_chunk_state_len(&h->chunk);
        size_t take = (len < want) ? len : want;
        b3_chunk_state_update(&h->chunk, input, take);
        input += take;
        len -= take;
    }
}

static void b3_hasher_finalize(const VeloB3Hasher *h, uint8_t out_hash[VELO_B3_OUT_LEN]) {
    uint32_t cv[8];
    if (h->cv_stack_len == 0u) {
        b3_chunk_state_output_cv(&h->chunk, VELO_B3_ROOT, cv);
    } else {
        b3_chunk_state_output_cv(&h->chunk, 0u, cv);
        size_t idx = h->cv_stack_len;
        while (idx > 0u) {
            idx--;
            uint32_t flags = (idx == 0u) ? VELO_B3_ROOT : 0u;
            uint32_t parent[8];
            b3_parent_cv(h->cv_stack[idx], cv, flags, parent);
            memcpy(cv, parent, sizeof(cv));
        }
    }

    for (size_t i = 0; i < 8u; i++) {
        b3_store_le32(out_hash + i * 4u, cv[i]);
    }
}

/* =========================================================================
 * 3. In-Memory Hashing & Hex Formatting
 * ========================================================================= */

static void velo_format_hex(const uint8_t *bytes, size_t len, char *out_hex) {
    static const char HEX[] = "0123456789abcdef";
    for (size_t i = 0; i < len; i++) {
        out_hex[i * 2u] = HEX[(bytes[i] >> 4) & 0x0Fu];
        out_hex[i * 2u + 1u] = HEX[bytes[i] & 0x0Fu];
    }
    out_hex[len * 2u] = '\0';
}

void velo_hash_bytes(
    const uint8_t *data,
    size_t len,
    uint8_t out_blake3[32],
    uint8_t out_sha256[32],
    uint32_t *out_crc32c
) {
    static const uint8_t empty_byte = 0;
    const uint8_t *buf = data ? data : &empty_byte;
    if (!data) {
        len = 0u;
    }

    if (out_blake3) {
        VeloB3Hasher h;
        b3_hasher_init(&h);
        b3_hasher_update(&h, buf, len);
        b3_hasher_finalize(&h, out_blake3);
    }

    if (out_sha256) {
        CC_SHA256_CTX ctx;
        CC_SHA256_Init(&ctx);
        size_t off = 0u;
        while (off < len) {
            size_t rem = len - off;
            CC_LONG chunk = (rem > (size_t)UINT32_MAX) ? (CC_LONG)UINT32_MAX : (CC_LONG)rem;
            CC_SHA256_Update(&ctx, buf + off, chunk);
            off += (size_t)chunk;
        }
        CC_SHA256_Final(out_sha256, &ctx);
    }

    if (out_crc32c) {
        *out_crc32c = velo_crc32c(0u, buf, len);
    }
}

/* =========================================================================
 * 4. Thread-Safe 4096-Entry LRU Cache for File Hashes
 * ========================================================================= */

#define VELO_HASH_CACHE_CAP     4096u
#define VELO_HASH_CACHE_BUCKETS 8192u

#define VELO_HASH_MASK_B3       (1u << 0)
#define VELO_HASH_MASK_SHA256   (1u << 1)
#define VELO_HASH_MASK_CRC32C   (1u << 2)

typedef struct {
    int32_t  dev;
    uint64_t ino;
    int64_t  mtime_sec;
    int64_t  mtime_nsec;
    uint64_t logical_bytes;
    uint8_t  blake3[32];
    uint8_t  sha256[32];
    uint32_t crc32c;
    uint8_t  mask;
    bool     occupied;
    uint32_t prev;
    uint32_t next;
    uint32_t hash_next;
} VeloHashCacheEntry;

typedef struct {
    pthread_mutex_t    mu;
    bool               initialized;
    VeloHashCacheEntry entries[VELO_HASH_CACHE_CAP];
    uint32_t           buckets[VELO_HASH_CACHE_BUCKETS];
    uint32_t           head;
    uint32_t           tail;
    uint32_t           count;
} VeloHashLRU;

static VeloHashLRU g_hash_lru = {
    .mu = PTHREAD_MUTEX_INITIALIZER,
    .initialized = false
};

static void lru_ensure_init_locked(void) {
    if (g_hash_lru.initialized) {
        return;
    }
    for (uint32_t i = 0; i < VELO_HASH_CACHE_BUCKETS; i++) {
        g_hash_lru.buckets[i] = UINT32_MAX;
    }
    for (uint32_t i = 0; i < VELO_HASH_CACHE_CAP; i++) {
        g_hash_lru.entries[i].occupied = false;
        g_hash_lru.entries[i].prev = UINT32_MAX;
        g_hash_lru.entries[i].next = UINT32_MAX;
        g_hash_lru.entries[i].hash_next = UINT32_MAX;
    }
    g_hash_lru.head = UINT32_MAX;
    g_hash_lru.tail = UINT32_MAX;
    g_hash_lru.count = 0u;
    g_hash_lru.initialized = true;
}

static uint32_t lru_bucket_for(int32_t dev, uint64_t ino, uint64_t size) {
    uint64_t h = ((uint64_t)(uint32_t)dev * 0x9E3779B97F4A7C15ULL) ^
                 (ino * 0xBF58476D1CE4E5B9ULL) ^
                 (size * 0x94D049BB133111EBULL);
    h ^= h >> 33;
    h *= 0xFF51AFD7ED558CCDULL;
    h ^= h >> 33;
    return (uint32_t)(h & (VELO_HASH_CACHE_BUCKETS - 1u));
}

static void lru_move_to_front_locked(uint32_t idx) {
    if (idx == g_hash_lru.head) {
        return;
    }
    VeloHashCacheEntry *e = &g_hash_lru.entries[idx];
    uint32_t p = e->prev;
    uint32_t n = e->next;
    if (p != UINT32_MAX) g_hash_lru.entries[p].next = n;
    if (n != UINT32_MAX) g_hash_lru.entries[n].prev = p;
    if (idx == g_hash_lru.tail) g_hash_lru.tail = p;

    e->prev = UINT32_MAX;
    e->next = g_hash_lru.head;
    if (g_hash_lru.head != UINT32_MAX) {
        g_hash_lru.entries[g_hash_lru.head].prev = idx;
    }
    g_hash_lru.head = idx;
    if (g_hash_lru.tail == UINT32_MAX) {
        g_hash_lru.tail = idx;
    }
}

static uint32_t lru_find_locked(
    int32_t dev, uint64_t ino, int64_t mtime_sec, int64_t mtime_nsec, uint64_t logical_bytes
) {
    uint32_t b = lru_bucket_for(dev, ino, logical_bytes);
    uint32_t cur = g_hash_lru.buckets[b];
    while (cur != UINT32_MAX) {
        const VeloHashCacheEntry *e = &g_hash_lru.entries[cur];
        if (e->occupied &&
            e->dev == dev &&
            e->ino == ino &&
            e->mtime_sec == mtime_sec &&
            e->mtime_nsec == mtime_nsec &&
            e->logical_bytes == logical_bytes) {
            return cur;
        }
        cur = e->hash_next;
    }
    return UINT32_MAX;
}

static void lru_unlink_bucket_locked(uint32_t idx) {
    const VeloHashCacheEntry *e = &g_hash_lru.entries[idx];
    uint32_t b = lru_bucket_for(e->dev, e->ino, e->logical_bytes);
    uint32_t cur = g_hash_lru.buckets[b];
    uint32_t prev = UINT32_MAX;
    while (cur != UINT32_MAX) {
        if (cur == idx) {
            if (prev == UINT32_MAX) {
                g_hash_lru.buckets[b] = g_hash_lru.entries[cur].hash_next;
            } else {
                g_hash_lru.entries[prev].hash_next = g_hash_lru.entries[cur].hash_next;
            }
            g_hash_lru.entries[cur].hash_next = UINT32_MAX;
            return;
        }
        prev = cur;
        cur = g_hash_lru.entries[cur].hash_next;
    }
}

static void lru_insert_or_update(
    int32_t dev, uint64_t ino, int64_t mtime_sec, int64_t mtime_nsec, uint64_t logical_bytes,
    uint8_t mask, const uint8_t blake3[32], const uint8_t sha256[32], uint32_t crc32c
) {
    pthread_mutex_lock(&g_hash_lru.mu);
    lru_ensure_init_locked();

    uint32_t idx = lru_find_locked(dev, ino, mtime_sec, mtime_nsec, logical_bytes);
    if (idx != UINT32_MAX) {
        VeloHashCacheEntry *e = &g_hash_lru.entries[idx];
        if (mask & VELO_HASH_MASK_B3) memcpy(e->blake3, blake3, 32u);
        if (mask & VELO_HASH_MASK_SHA256) memcpy(e->sha256, sha256, 32u);
        if (mask & VELO_HASH_MASK_CRC32C) e->crc32c = crc32c;
        e->mask |= mask;
        lru_move_to_front_locked(idx);
        pthread_mutex_unlock(&g_hash_lru.mu);
        return;
    }

    if (g_hash_lru.count < VELO_HASH_CACHE_CAP) {
        idx = g_hash_lru.count++;
    } else {
        idx = g_hash_lru.tail;
        lru_unlink_bucket_locked(idx);
    }

    VeloHashCacheEntry *e = &g_hash_lru.entries[idx];
    e->dev = dev;
    e->ino = ino;
    e->mtime_sec = mtime_sec;
    e->mtime_nsec = mtime_nsec;
    e->logical_bytes = logical_bytes;
    e->mask = mask;
    if (mask & VELO_HASH_MASK_B3) memcpy(e->blake3, blake3, 32u);
    if (mask & VELO_HASH_MASK_SHA256) memcpy(e->sha256, sha256, 32u);
    if (mask & VELO_HASH_MASK_CRC32C) e->crc32c = crc32c;
    e->occupied = true;

    uint32_t b = lru_bucket_for(dev, ino, logical_bytes);
    e->hash_next = g_hash_lru.buckets[b];
    g_hash_lru.buckets[b] = idx;

    if (g_hash_lru.count == 1u) {
        e->prev = UINT32_MAX;
        e->next = UINT32_MAX;
        g_hash_lru.head = idx;
        g_hash_lru.tail = idx;
    } else if (idx == g_hash_lru.tail && g_hash_lru.count == VELO_HASH_CACHE_CAP) {
        lru_move_to_front_locked(idx);
    } else {
        e->prev = UINT32_MAX;
        e->next = g_hash_lru.head;
        if (g_hash_lru.head != UINT32_MAX) {
            g_hash_lru.entries[g_hash_lru.head].prev = idx;
        }
        g_hash_lru.head = idx;
    }

    pthread_mutex_unlock(&g_hash_lru.mu);
}

/* =========================================================================
 * 5. Bounded Window Streaming File Hasher (Dataless-Safe)
 * ========================================================================= */

#define VELO_HASH_WINDOW_BYTES (4u * 1024u * 1024u)
#define VELO_HASH_SMALL_FILE   (64u * 1024u)

static double velo_monotonic_sec(void) {
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec + (double)ts.tv_nsec * 1e-9;
}

int velo_hash_file(
    const char *path,
    bool compute_blake3,
    bool compute_sha256,
    bool compute_crc32c,
    VeloHashResult *out_res
) {
    if (!out_res) {
        errno = EINVAL;
        return -1;
    }
    memset(out_res, 0, sizeof(*out_res));

    if (!path || !*path) {
        errno = EINVAL;
        return -1;
    }

    /* Classify BEFORE opening or mapping so cloud placeholders are never materialized */
    struct stat st;
    if (lstat(path, &st) != 0) {
        return -1;
    }

    if (st.st_flags & SF_DATALESS) {
        out_res->skipped_dataless = true;
        return 0;
    }

    if (!S_ISREG(st.st_mode)) {
        errno = S_ISDIR(st.st_mode) ? EISDIR : EINVAL;
        return -1;
    }

    uint8_t req_mask = 0u;
    if (compute_blake3) req_mask |= VELO_HASH_MASK_B3;
    if (compute_sha256) req_mask |= VELO_HASH_MASK_SHA256;
    if (compute_crc32c) req_mask |= VELO_HASH_MASK_CRC32C;
    if (req_mask == 0u) {
        return 0;
    }

    uint64_t logical_bytes = (st.st_size > 0) ? (uint64_t)st.st_size : 0ULL;
    int32_t dev = (int32_t)st.st_dev;
    uint64_t ino = (uint64_t)st.st_ino;
    int64_t mtime_sec = (int64_t)st.st_mtimespec.tv_sec;
    int64_t mtime_nsec = (int64_t)st.st_mtimespec.tv_nsec;

    /* Check LRU cache */
    pthread_mutex_lock(&g_hash_lru.mu);
    lru_ensure_init_locked();
    uint32_t cached_idx = lru_find_locked(dev, ino, mtime_sec, mtime_nsec, logical_bytes);
    if (cached_idx != UINT32_MAX) {
        VeloHashCacheEntry *e = &g_hash_lru.entries[cached_idx];
        if ((e->mask & req_mask) == req_mask) {
            if (compute_blake3) {
                memcpy(out_res->blake3, e->blake3, 32u);
                velo_format_hex(out_res->blake3, 32u, out_res->blake3_hex);
            }
            if (compute_sha256) {
                memcpy(out_res->sha256, e->sha256, 32u);
                velo_format_hex(out_res->sha256, 32u, out_res->sha256_hex);
            }
            if (compute_crc32c) {
                out_res->crc32c = e->crc32c;
                snprintf(out_res->crc32c_hex, sizeof(out_res->crc32c_hex), "%08x", out_res->crc32c);
            }
            out_res->from_cache = true;
            lru_move_to_front_locked(cached_idx);
            pthread_mutex_unlock(&g_hash_lru.mu);
            return 0;
        }
    }
    pthread_mutex_unlock(&g_hash_lru.mu);

    int fd = open(path, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) {
        return -1;
    }

    struct stat fst;
    if (fstat(fd, &fst) != 0) {
        int err = errno;
        close(fd);
        errno = err;
        return -1;
    }

    if (fst.st_flags & SF_DATALESS) {
        close(fd);
        out_res->skipped_dataless = true;
        return 0;
    }

    if (!S_ISREG(fst.st_mode)) {
        close(fd);
        errno = EINVAL;
        return -1;
    }

    logical_bytes = (fst.st_size > 0) ? (uint64_t)fst.st_size : 0ULL;

    double t0 = velo_monotonic_sec();

    VeloB3Hasher b3;
    if (compute_blake3) b3_hasher_init(&b3);

    CC_SHA256_CTX sha_ctx;
    if (compute_sha256) CC_SHA256_Init(&sha_ctx);

    uint32_t crc = 0u;

    if (logical_bytes == 0ULL) {
        /* Nothing to read; empty hash */
    } else if (logical_bytes <= VELO_HASH_SMALL_FILE) {
        uint8_t stack_buf[VELO_HASH_SMALL_FILE];
        size_t total = 0u;
        while (total < logical_bytes) {
            ssize_t nr = read(fd, stack_buf + total, (size_t)logical_bytes - total);
            if (nr < 0) {
                if (errno == EINTR) continue;
                int err = errno;
                close(fd);
                errno = err;
                return -1;
            }
            if (nr == 0) break;
            total += (size_t)nr;
        }
        if (compute_blake3) b3_hasher_update(&b3, stack_buf, total);
        if (compute_sha256) CC_SHA256_Update(&sha_ctx, stack_buf, (CC_LONG)total);
        if (compute_crc32c) crc = velo_crc32c(crc, stack_buf, total);
    } else {
        uint64_t offset = 0ULL;
        while (offset < logical_bytes) {
            uint64_t rem = logical_bytes - offset;
            size_t win = (rem > VELO_HASH_WINDOW_BYTES) ? VELO_HASH_WINDOW_BYTES : (size_t)rem;

            void *mapped = mmap(NULL, win, PROT_READ, MAP_PRIVATE, fd, (off_t)offset);
            if (mapped != MAP_FAILED) {
                madvise(mapped, win, MADV_SEQUENTIAL);
                const uint8_t *ptr = (const uint8_t *)mapped;
                if (compute_blake3) b3_hasher_update(&b3, ptr, win);
                if (compute_sha256) CC_SHA256_Update(&sha_ctx, ptr, (CC_LONG)win);
                if (compute_crc32c) crc = velo_crc32c(crc, ptr, win);
                munmap(mapped, win);
                offset += win;
            } else {
                /* Fallback to bounded read loop if mmap fails */
                uint8_t *rbuf = malloc(65536u);
                if (!rbuf) {
                    close(fd);
                    errno = ENOMEM;
                    return -1;
                }
                if (lseek(fd, (off_t)offset, SEEK_SET) < 0) {
                    int err = errno;
                    free(rbuf);
                    close(fd);
                    errno = err;
                    return -1;
                }
                while (offset < logical_bytes) {
                    ssize_t nr = read(fd, rbuf, 65536u);
                    if (nr < 0) {
                        if (errno == EINTR) continue;
                        int err = errno;
                        free(rbuf);
                        close(fd);
                        errno = err;
                        return -1;
                    }
                    if (nr == 0) break;
                    if (compute_blake3) b3_hasher_update(&b3, rbuf, (size_t)nr);
                    if (compute_sha256) CC_SHA256_Update(&sha_ctx, rbuf, (CC_LONG)nr);
                    if (compute_crc32c) crc = velo_crc32c(crc, rbuf, (size_t)nr);
                    offset += (uint64_t)nr;
                }
                free(rbuf);
                break;
            }
        }
    }

    close(fd);

    double elapsed = velo_monotonic_sec() - t0;
    if (elapsed < 1e-9) elapsed = 1e-9;
    out_res->throughput_mbps = ((double)logical_bytes / (1024.0 * 1024.0)) / elapsed;

    if (compute_blake3) {
        b3_hasher_finalize(&b3, out_res->blake3);
        velo_format_hex(out_res->blake3, 32u, out_res->blake3_hex);
    }
    if (compute_sha256) {
        CC_SHA256_Final(out_res->sha256, &sha_ctx);
        velo_format_hex(out_res->sha256, 32u, out_res->sha256_hex);
    }
    if (compute_crc32c) {
        out_res->crc32c = crc;
        snprintf(out_res->crc32c_hex, sizeof(out_res->crc32c_hex), "%08x", crc);
    }

    lru_insert_or_update(
        (int32_t)fst.st_dev,
        (uint64_t)fst.st_ino,
        (int64_t)fst.st_mtimespec.tv_sec,
        (int64_t)fst.st_mtimespec.tv_nsec,
        logical_bytes,
        req_mask,
        out_res->blake3,
        out_res->sha256,
        out_res->crc32c
    );

    return 0;
}
