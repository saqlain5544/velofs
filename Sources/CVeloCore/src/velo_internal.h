#ifndef VELO_INTERNAL_H
#define VELO_INTERNAL_H

#include "../include/velocore_abi.h"

#include <pthread.h>
#include <stdatomic.h>

/* =========================================================================
 * Internal Shared Arena & Helpers across CVeloCore C modules
 * ========================================================================= */

#define VELO_ARENA_MAGIC   0x4F4C4556u /* 'VELO' */
#define VELO_CACHE_MAGIC   0x434C4556u /* 'VELC' */
#define VELO_CACHE_VERSION 2u

typedef struct {
    char    *base;
    size_t   used;
    size_t   capacity;
} VeloSlab;

struct VeloArena {
    uint32_t magic;
    pthread_rwlock_t rwlock;

    uint32_t count;
    uint32_t capacity;

    /* 64-byte aligned SoA columns (mmap MAP_ANON | MAP_PRIVATE) */
    VeloNodeID *parent_id;
    uint32_t   *name_offset;
    uint16_t   *name_len;
    uint32_t   *folded_offset;
    uint16_t   *folded_len;
    uint16_t   *ext_id;
    uint64_t   *name_bloom64;
    uint64_t   *path_bloom64;
    uint32_t   *flags;
    uint64_t   *physical_bytes;
    uint64_t   *logical_bytes;
    int64_t    *mtime_sec;
    uint32_t   *birthtime_sec;
    float      *frecency;
    uint64_t   *ino;
    int32_t    *dev;
    uint8_t    *git_status;
    uint8_t    *tag_mask;

    /* Slabs */
    VeloSlab name_slab;
    VeloSlab folded_slab;

    /* Interned extensions table */
    char   **ext_names;
    uint16_t ext_count;
    uint16_t ext_cap;
};

/* Inline helpers */
static inline bool velo_is_ascii_only(const char *s, size_t len) {
    for (size_t i = 0; i < len; i++) {
        if ((unsigned char)s[i] >= 0x80) return false;
    }
    return true;
}

static inline char velo_ascii_lower(char c) {
    return (c >= 'A' && c <= 'Z') ? (char)(c + 32) : c;
}

#endif /* VELO_INTERNAL_H */
