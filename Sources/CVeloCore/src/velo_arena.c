#include "velo_internal.h"

#include <CoreFoundation/CoreFoundation.h>
#include <compression.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#if defined(__aarch64__) && defined(__ARM_FEATURE_CRC32)
#include <arm_acle.h>
#endif

/* =========================================================================
 * Internal Helpers: Page-Aligned mmap, Castagnoli CRC32C, Hash Utilities
 * ========================================================================= */

static size_t velo_page_size(void) {
    static size_t ps = 0;
    if (ps == 0) {
        long r = sysconf(_SC_PAGESIZE);
        ps = (r > 0) ? (size_t)r : 4096u;
    }
    return ps;
}

static size_t velo_round_up_page(size_t bytes) {
    size_t ps = velo_page_size();
    if (bytes == 0) return ps;
    return (bytes + ps - 1u) & ~(ps - 1u);
}

static void *velo_mmap_aligned(size_t bytes, size_t *out_mapped_bytes) {
    size_t alloc_bytes = velo_round_up_page(bytes);
    void *ptr = mmap(NULL, alloc_bytes, PROT_READ | PROT_WRITE,
                     MAP_ANON | MAP_PRIVATE, -1, 0);
    if (ptr == MAP_FAILED) {
        if (out_mapped_bytes) *out_mapped_bytes = 0;
        return NULL;
    }
    if (out_mapped_bytes) *out_mapped_bytes = alloc_bytes;
    return ptr;
}

static void velo_munmap_aligned(void *ptr, size_t bytes) {
    if (ptr && bytes > 0) {
        munmap(ptr, velo_round_up_page(bytes));
    }
}

static int velo_grow_column(void **col_ptr, uint32_t old_cap, uint32_t new_cap, size_t elem_size) {
    size_t old_bytes = (size_t)old_cap * elem_size;
    size_t new_bytes = (size_t)new_cap * elem_size;
    size_t old_mapped = velo_round_up_page(old_bytes);
    size_t new_mapped = 0;
    void *new_mem = velo_mmap_aligned(new_bytes, &new_mapped);
    if (!new_mem) return -1;
    if (*col_ptr && old_bytes > 0) {
        memcpy(new_mem, *col_ptr, old_bytes);
        munmap(*col_ptr, old_mapped);
    }
    *col_ptr = new_mem;
    return 0;
}

static int velo_slab_init(VeloSlab *slab, size_t min_bytes) {
    size_t mapped = 0;
    void *mem = velo_mmap_aligned(min_bytes, &mapped);
    if (!mem) return -1;
    slab->base = (char *)mem;
    slab->used = 0;
    slab->capacity = mapped;
    return 0;
}

static int velo_slab_ensure(VeloSlab *slab, size_t extra_bytes) {
    if (slab->used + extra_bytes <= slab->capacity) return 0;
    size_t new_cap = slab->capacity ? slab->capacity : 65536u;
    while (new_cap < slab->used + extra_bytes) {
        if (new_cap > SIZE_MAX / 2u) return -1;
        new_cap *= 2u;
    }
    size_t new_mapped = 0;
    void *new_mem = velo_mmap_aligned(new_cap, &new_mapped);
    if (!new_mem) return -1;
    if (slab->base && slab->used > 0) {
        memcpy(new_mem, slab->base, slab->used);
    }
    if (slab->base) {
        velo_munmap_aligned(slab->base, slab->capacity);
    }
    slab->base = (char *)new_mem;
    slab->capacity = new_mapped;
    return 0;
}

static uint32_t velo_arena_crc32c(uint32_t crc, const uint8_t *data, size_t len) {
    uint32_t c = ~crc;
    size_t i = 0;
#if defined(__aarch64__) && defined(__ARM_FEATURE_CRC32)
    while (i + 8u <= len) {
        uint64_t v = 0;
        memcpy(&v, data + i, 8u);
        c = __crc32cd(c, v);
        i += 8u;
    }
    while (i < len) {
        c = __crc32cb(c, data[i]);
        i++;
    }
#else
    for (; i < len; i++) {
        c ^= data[i];
        for (int b = 0; b < 8; b++) {
            c = (c >> 1) ^ (0x82F63B78u & (uint32_t)(-(int32_t)(c & 1u)));
        }
    }
#endif
    return ~c;
}

static uint64_t velo_hash_dev_ino(int32_t dev, uint64_t ino) {
    uint64_t h = ((uint64_t)(uint32_t)dev * 0x9E3779B97F4A7C15ULL) ^
                 (ino * 0xBF58476D1CE4E5B9ULL);
    h ^= h >> 30;
    h *= 0xBF58476D1CE4E5B9ULL;
    h ^= h >> 27;
    h *= 0x94D049BB133111EBULL;
    h ^= h >> 31;
    return h;
}

/* =========================================================================
 * Hash Table Helpers for (dev, ino) & Extension Interning
 * ========================================================================= */

size_t velo_fold_nfc_utf8(const char *in_utf8, size_t in_len, char *out_utf8, size_t out_cap) {
    if (!out_utf8 || out_cap == 0) return 0;
    if (!in_utf8 || in_len == 0) {
        out_utf8[0] = '\0';
        return 0;
    }

    if (velo_is_ascii_only(in_utf8, in_len)) {
        size_t copy_len = (in_len < out_cap) ? in_len : (out_cap - 1u);
        for (size_t i = 0; i < copy_len; i++) {
            out_utf8[i] = velo_ascii_lower(in_utf8[i]);
        }
        out_utf8[copy_len] = '\0';
        return copy_len;
    }

    CFStringRef s = CFStringCreateWithBytesNoCopy(
        kCFAllocatorDefault,
        (const UInt8 *)in_utf8,
        (CFIndex)in_len,
        kCFStringEncodingUTF8,
        false,
        kCFAllocatorNull
    );
    if (!s) {
        /* Invalid UTF-8 fallback: preserve bytes with ASCII lowercase */
        size_t copy_len = (in_len < out_cap) ? in_len : (out_cap - 1u);
        for (size_t i = 0; i < copy_len; i++) {
            unsigned char c = (unsigned char)in_utf8[i];
            out_utf8[i] = (c < 0x80u) ? velo_ascii_lower((char)c) : (char)c;
        }
        out_utf8[copy_len] = '\0';
        return copy_len;
    }

    CFMutableStringRef ms = CFStringCreateMutableCopy(kCFAllocatorDefault, 0, s);
    CFRelease(s);
    if (!ms) {
        out_utf8[0] = '\0';
        return 0;
    }

    CFStringNormalize(ms, kCFStringNormalizationFormC);
    CFStringLowercase(ms, NULL);

    size_t out_len = 0;
    if (CFStringGetCString(ms, out_utf8, (CFIndex)out_cap, kCFStringEncodingUTF8)) {
        out_len = strlen(out_utf8);
    } else {
        CFIndex used = 0;
        CFStringGetBytes(
            ms,
            CFRangeMake(0, CFStringGetLength(ms)),
            kCFStringEncodingUTF8,
            0,
            false,
            (UInt8 *)out_utf8,
            (CFIndex)(out_cap - 1u),
            &used
        );
        out_utf8[used] = '\0';
        out_len = (size_t)used;
    }

    CFRelease(ms);
    return out_len;
}

uint64_t velo_bloom64(const char *folded_utf8, size_t len) {
    if (!folded_utf8 || len == 0) return 0ULL;
    uint64_t mask = 0ULL;
    size_t i = 0;

    while (i < len) {
        unsigned char c = (unsigned char)folded_utf8[i];
        if (c < 0x80u) {
            if (c >= 'a' && c <= 'z') {
                mask |= (1ULL << (c - 'a'));
            } else if (c >= 'A' && c <= 'Z') {
                mask |= (1ULL << (c - 'A'));
            } else if (c >= '0' && c <= '9') {
                mask |= (1ULL << (26u + (c - '0')));
            } else {
                switch (c) {
                    case '/': mask |= (1ULL << 36u); break;
                    case '.': mask |= (1ULL << 37u); break;
                    case '_': mask |= (1ULL << 38u); break;
                    case '-': mask |= (1ULL << 39u); break;
                    case ' ': mask |= (1ULL << 40u); break;
                    case '+': mask |= (1ULL << 41u); break;
                    case '$': mask |= (1ULL << 42u); break;
                    case '@': mask |= (1ULL << 43u); break;
                    default: break;
                }
            }
            i++;
        } else {
            uint32_t cp = c;
            size_t seq_len = 1;
            if ((c & 0xE0u) == 0xC0u && i + 1u < len &&
                ((unsigned char)folded_utf8[i + 1u] & 0xC0u) == 0x80u) {
                cp = ((uint32_t)(c & 0x1Fu) << 6) |
                     (uint32_t)((unsigned char)folded_utf8[i + 1u] & 0x3Fu);
                seq_len = 2;
            } else if ((c & 0xF0u) == 0xE0u && i + 2u < len &&
                       ((unsigned char)folded_utf8[i + 1u] & 0xC0u) == 0x80u &&
                       ((unsigned char)folded_utf8[i + 2u] & 0xC0u) == 0x80u) {
                cp = ((uint32_t)(c & 0x0Fu) << 12) |
                     ((uint32_t)((unsigned char)folded_utf8[i + 1u] & 0x3Fu) << 6) |
                     (uint32_t)((unsigned char)folded_utf8[i + 2u] & 0x3Fu);
                seq_len = 3;
            } else if ((c & 0xF8u) == 0xF0u && i + 3u < len &&
                       ((unsigned char)folded_utf8[i + 1u] & 0xC0u) == 0x80u &&
                       ((unsigned char)folded_utf8[i + 2u] & 0xC0u) == 0x80u &&
                       ((unsigned char)folded_utf8[i + 3u] & 0xC0u) == 0x80u) {
                cp = ((uint32_t)(c & 0x07u) << 18) |
                     ((uint32_t)((unsigned char)folded_utf8[i + 1u] & 0x3Fu) << 12) |
                     ((uint32_t)((unsigned char)folded_utf8[i + 2u] & 0x3Fu) << 6) |
                     (uint32_t)((unsigned char)folded_utf8[i + 3u] & 0x3Fu);
                seq_len = 4;
            }
            uint64_t fib = (uint64_t)cp * 0x9E3779B97F4A7C15ULL;
            uint32_t bit = 44u + (uint32_t)((fib >> 44) % 20u);
            mask |= (1ULL << bit);
            i += seq_len;
        }
    }

    return mask;
}

/* =========================================================================
 * Hash Table Helpers for (dev, ino) & Extension Interning
 * ========================================================================= */

static int velo_ino_table_init(VeloArena *arena, uint32_t initial_cap) {
    uint32_t buckets = 1024u;
    while (buckets < initial_cap * 2u && buckets < (1u << 26)) {
        buckets <<= 1;
    }
    size_t b_mapped = 0;
    arena->ino_buckets = (uint32_t *)velo_mmap_aligned((size_t)buckets * sizeof(uint32_t), &b_mapped);
    if (!arena->ino_buckets) return -1;
    arena->ino_bucket_count = buckets;
    memset(arena->ino_buckets, 0xFF, (size_t)buckets * sizeof(uint32_t)); /* UINT32_MAX */

    uint32_t slot_cap = initial_cap > 256u ? initial_cap : 256u;
    size_t s_mapped = 0;
    arena->ino_slots = (VeloInoSlot *)velo_mmap_aligned((size_t)slot_cap * sizeof(VeloInoSlot), &s_mapped);
    if (!arena->ino_slots) {
        velo_munmap_aligned(arena->ino_buckets, b_mapped);
        arena->ino_buckets = NULL;
        return -1;
    }
    arena->ino_slot_count = 0;
    arena->ino_slot_cap = (uint32_t)(s_mapped / sizeof(VeloInoSlot));
    return 0;
}

static int velo_ino_rehash(VeloArena *arena, uint32_t new_buckets) {
    size_t new_mapped = 0;
    uint32_t *nb = (uint32_t *)velo_mmap_aligned((size_t)new_buckets * sizeof(uint32_t), &new_mapped);
    if (!nb) return -1;
    memset(nb, 0xFF, (size_t)new_buckets * sizeof(uint32_t));

    uint32_t mask = new_buckets - 1u;
    for (uint32_t i = 0; i < arena->ino_slot_count; i++) {
        uint32_t b = (uint32_t)(arena->ino_slots[i].key & mask);
        arena->ino_slots[i].next_idx = nb[b];
        nb[b] = i;
    }
    velo_munmap_aligned(arena->ino_buckets, (size_t)arena->ino_bucket_count * sizeof(uint32_t));
    arena->ino_buckets = nb;
    arena->ino_bucket_count = new_buckets;
    return 0;
}

static int velo_ino_insert(VeloArena *arena, int32_t dev, uint64_t ino, VeloNodeID node_id) {
    if (ino == 0) return 0;

    if (arena->ino_slot_count >= arena->ino_slot_cap) {
        uint32_t new_cap = arena->ino_slot_cap ? arena->ino_slot_cap * 2u : 1024u;
        size_t s_mapped = 0;
        VeloInoSlot *ns = (VeloInoSlot *)velo_mmap_aligned((size_t)new_cap * sizeof(VeloInoSlot), &s_mapped);
        if (!ns) return -1;
        if (arena->ino_slots && arena->ino_slot_count > 0) {
            memcpy(ns, arena->ino_slots, (size_t)arena->ino_slot_count * sizeof(VeloInoSlot));
            velo_munmap_aligned(arena->ino_slots, (size_t)arena->ino_slot_cap * sizeof(VeloInoSlot));
        }
        arena->ino_slots = ns;
        arena->ino_slot_cap = (uint32_t)(s_mapped / sizeof(VeloInoSlot));
    }

    if ((uint64_t)arena->ino_slot_count * 4ULL >= (uint64_t)arena->ino_bucket_count * 3ULL) {
        if (arena->ino_bucket_count < (1u << 28)) {
            if (velo_ino_rehash(arena, arena->ino_bucket_count * 2u) != 0) return -1;
        }
    }

    uint64_t h = velo_hash_dev_ino(dev, ino);
    uint32_t b = (uint32_t)(h & (arena->ino_bucket_count - 1u));
    uint32_t slot_idx = arena->ino_slot_count++;
    arena->ino_slots[slot_idx].key = h;
    arena->ino_slots[slot_idx].dev = dev;
    arena->ino_slots[slot_idx].ino = ino;
    arena->ino_slots[slot_idx].node_id = node_id;
    arena->ino_slots[slot_idx].next_idx = arena->ino_buckets[b];
    arena->ino_buckets[b] = slot_idx;
    return 0;
}

static uint16_t velo_intern_ext(VeloArena *arena, const char *name, uint16_t name_len, uint32_t flags) {
    if (!name || name_len == 0) return 0;
    if ((flags & VELO_FLAG_DIR) && !(flags & VELO_FLAG_APP_BUNDLE)) return 0;

    /* Find last '.' after index 0 (dotfile like .gitignore has no extension) */
    int32_t dot_pos = -1;
    for (int32_t i = (int32_t)name_len - 1; i > 0; i--) {
        if (name[i] == '.') {
            dot_pos = i;
            break;
        }
    }
    if (dot_pos < 0 || (uint16_t)(dot_pos + 1) >= name_len) return 0;

    const char *ext = name + dot_pos + 1;
    size_t ext_len = (size_t)name_len - (size_t)(dot_pos + 1);
    if (ext_len > 31u) return 0;

    char lower_ext[32];
    for (size_t i = 0; i < ext_len; i++) {
        lower_ext[i] = velo_ascii_lower(ext[i]);
    }
    lower_ext[ext_len] = '\0';

    /* Fast search: check up to 64 recent/all entries (ext tables typically < 300 entries) */
    for (uint16_t i = 1; i < arena->ext_count; i++) {
        if (strcmp(arena->ext_names[i], lower_ext) == 0) {
            return i;
        }
    }

    if (arena->ext_count >= UINT16_MAX) return 0;

    if (arena->ext_count >= arena->ext_cap) {
        uint32_t new_cap = arena->ext_cap ? (uint32_t)arena->ext_cap * 2u : 64u;
        if (new_cap > UINT16_MAX) new_cap = UINT16_MAX;
        char **narr = (char **)realloc(arena->ext_names, (size_t)new_cap * sizeof(char *));
        if (!narr) return 0;
        arena->ext_names = narr;
        arena->ext_cap = (uint16_t)new_cap;
    }

    char *dup = (char *)malloc(ext_len + 1u);
    if (!dup) return 0;
    memcpy(dup, lower_ext, ext_len + 1u);
    uint16_t id = arena->ext_count++;
    arena->ext_names[id] = dup;
    return id;
}

/* =========================================================================
 * Arena Lifecycle & Growth
 * ========================================================================= */

static int velo_arena_alloc_columns(VeloArena *arena, uint32_t cap) {
    size_t c = (size_t)cap;
    if (!(arena->parent_id      = velo_mmap_aligned(c * sizeof(VeloNodeID), NULL))) return -1;
    if (!(arena->name_offset    = velo_mmap_aligned(c * sizeof(uint64_t), NULL))) return -1;
    if (!(arena->name_len       = velo_mmap_aligned(c * sizeof(uint16_t), NULL))) return -1;
    if (!(arena->folded_offset  = velo_mmap_aligned(c * sizeof(uint64_t), NULL))) return -1;
    if (!(arena->folded_len     = velo_mmap_aligned(c * sizeof(uint16_t), NULL))) return -1;
    if (!(arena->ext_id         = velo_mmap_aligned(c * sizeof(uint16_t), NULL))) return -1;
    if (!(arena->name_bloom64   = velo_mmap_aligned(c * sizeof(uint64_t), NULL))) return -1;
    if (!(arena->path_bloom64   = velo_mmap_aligned(c * sizeof(uint64_t), NULL))) return -1;
    if (!(arena->flags          = velo_mmap_aligned(c * sizeof(uint32_t), NULL))) return -1;
    if (!(arena->physical_bytes = velo_mmap_aligned(c * sizeof(uint64_t), NULL))) return -1;
    if (!(arena->logical_bytes  = velo_mmap_aligned(c * sizeof(uint64_t), NULL))) return -1;
    if (!(arena->mtime_sec      = velo_mmap_aligned(c * sizeof(int64_t), NULL))) return -1;
    if (!(arena->birthtime_sec  = velo_mmap_aligned(c * sizeof(int64_t), NULL))) return -1;
    if (!(arena->frecency       = velo_mmap_aligned(c * sizeof(float), NULL))) return -1;
    if (!(arena->ino            = velo_mmap_aligned(c * sizeof(uint64_t), NULL))) return -1;
    if (!(arena->dev            = velo_mmap_aligned(c * sizeof(int32_t), NULL))) return -1;
    if (!(arena->git_status     = velo_mmap_aligned(c * sizeof(uint8_t), NULL))) return -1;
    if (!(arena->tag_mask       = velo_mmap_aligned(c * sizeof(uint8_t), NULL))) return -1;
    return 0;
}

static int velo_arena_grow_columns(VeloArena *arena, uint32_t new_cap) {
    uint32_t old_cap = arena->capacity;
    if (velo_grow_column((void **)&arena->parent_id, old_cap, new_cap, sizeof(VeloNodeID)) != 0) return -1;
    if (velo_grow_column((void **)&arena->name_offset, old_cap, new_cap, sizeof(uint64_t)) != 0) return -1;
    if (velo_grow_column((void **)&arena->name_len, old_cap, new_cap, sizeof(uint16_t)) != 0) return -1;
    if (velo_grow_column((void **)&arena->folded_offset, old_cap, new_cap, sizeof(uint64_t)) != 0) return -1;
    if (velo_grow_column((void **)&arena->folded_len, old_cap, new_cap, sizeof(uint16_t)) != 0) return -1;
    if (velo_grow_column((void **)&arena->ext_id, old_cap, new_cap, sizeof(uint16_t)) != 0) return -1;
    if (velo_grow_column((void **)&arena->name_bloom64, old_cap, new_cap, sizeof(uint64_t)) != 0) return -1;
    if (velo_grow_column((void **)&arena->path_bloom64, old_cap, new_cap, sizeof(uint64_t)) != 0) return -1;
    if (velo_grow_column((void **)&arena->flags, old_cap, new_cap, sizeof(uint32_t)) != 0) return -1;
    if (velo_grow_column((void **)&arena->physical_bytes, old_cap, new_cap, sizeof(uint64_t)) != 0) return -1;
    if (velo_grow_column((void **)&arena->logical_bytes, old_cap, new_cap, sizeof(uint64_t)) != 0) return -1;
    if (velo_grow_column((void **)&arena->mtime_sec, old_cap, new_cap, sizeof(int64_t)) != 0) return -1;
    if (velo_grow_column((void **)&arena->birthtime_sec, old_cap, new_cap, sizeof(int64_t)) != 0) return -1;
    if (velo_grow_column((void **)&arena->frecency, old_cap, new_cap, sizeof(float)) != 0) return -1;
    if (velo_grow_column((void **)&arena->ino, old_cap, new_cap, sizeof(uint64_t)) != 0) return -1;
    if (velo_grow_column((void **)&arena->dev, old_cap, new_cap, sizeof(int32_t)) != 0) return -1;
    if (velo_grow_column((void **)&arena->git_status, old_cap, new_cap, sizeof(uint8_t)) != 0) return -1;
    if (velo_grow_column((void **)&arena->tag_mask, old_cap, new_cap, sizeof(uint8_t)) != 0) return -1;
    arena->capacity = new_cap;
    return 0;
}

VeloArena *velo_arena_create(uint32_t initial_capacity) {
    uint32_t cap = initial_capacity < 64u ? 1024u : initial_capacity;
    VeloArena *arena = (VeloArena *)calloc(1, sizeof(VeloArena));
    if (!arena) return NULL;

    arena->magic = VELO_ARENA_MAGIC;
    if (pthread_rwlock_init(&arena->rwlock, NULL) != 0) {
        free(arena);
        return NULL;
    }

    arena->capacity = cap;
    arena->count = 0;

    if (velo_arena_alloc_columns(arena, cap) != 0) {
        velo_arena_destroy(arena);
        return NULL;
    }

    size_t slab_init_bytes = (size_t)cap * 24u;
    if (slab_init_bytes < 65536u) slab_init_bytes = 65536u;
    if (velo_slab_init(&arena->name_slab, slab_init_bytes) != 0) {
        velo_arena_destroy(arena);
        return NULL;
    }
    /* Share unified slab so folded_offset aliases name_offset cleanly without extra RAM */
    arena->folded_slab = arena->name_slab;

    arena->ext_cap = 64u;
    arena->ext_names = (char **)calloc(arena->ext_cap, sizeof(char *));
    if (!arena->ext_names) {
        velo_arena_destroy(arena);
        return NULL;
    }
    arena->ext_names[0] = strdup("");
    arena->ext_count = 1u;

    if (velo_ino_table_init(arena, cap) != 0) {
        velo_arena_destroy(arena);
        return NULL;
    }

    return arena;
}

void velo_arena_destroy(VeloArena *arena) {
    if (!arena) return;
    size_t c = (size_t)arena->capacity;

    velo_munmap_aligned(arena->parent_id, c * sizeof(VeloNodeID));
    velo_munmap_aligned(arena->name_offset, c * sizeof(uint64_t));
    velo_munmap_aligned(arena->name_len, c * sizeof(uint16_t));
    velo_munmap_aligned(arena->folded_offset, c * sizeof(uint64_t));
    velo_munmap_aligned(arena->folded_len, c * sizeof(uint16_t));
    velo_munmap_aligned(arena->ext_id, c * sizeof(uint16_t));
    velo_munmap_aligned(arena->name_bloom64, c * sizeof(uint64_t));
    velo_munmap_aligned(arena->path_bloom64, c * sizeof(uint64_t));
    velo_munmap_aligned(arena->flags, c * sizeof(uint32_t));
    velo_munmap_aligned(arena->physical_bytes, c * sizeof(uint64_t));
    velo_munmap_aligned(arena->logical_bytes, c * sizeof(uint64_t));
    velo_munmap_aligned(arena->mtime_sec, c * sizeof(int64_t));
    velo_munmap_aligned(arena->birthtime_sec, c * sizeof(int64_t));
    velo_munmap_aligned(arena->frecency, c * sizeof(float));
    velo_munmap_aligned(arena->ino, c * sizeof(uint64_t));
    velo_munmap_aligned(arena->dev, c * sizeof(int32_t));
    velo_munmap_aligned(arena->git_status, c * sizeof(uint8_t));
    velo_munmap_aligned(arena->tag_mask, c * sizeof(uint8_t));

    if (arena->folded_slab.base && arena->folded_slab.base != arena->name_slab.base) {
        velo_munmap_aligned(arena->folded_slab.base, arena->folded_slab.capacity);
    }
    if (arena->name_slab.base) {
        velo_munmap_aligned(arena->name_slab.base, arena->name_slab.capacity);
    }

    if (arena->ext_names) {
        for (uint16_t i = 0; i < arena->ext_count; i++) {
            free(arena->ext_names[i]);
        }
        free(arena->ext_names);
    }

    if (arena->ino_buckets) {
        velo_munmap_aligned(arena->ino_buckets, (size_t)arena->ino_bucket_count * sizeof(uint32_t));
    }
    if (arena->ino_slots) {
        velo_munmap_aligned(arena->ino_slots, (size_t)arena->ino_slot_cap * sizeof(VeloInoSlot));
    }

    pthread_rwlock_destroy(&arena->rwlock);
    arena->magic = 0;
    free(arena);
}

/* =========================================================================
 * Node Insertion, Modification, Lookup & Path Reconstruction
 * ========================================================================= */

static bool velo_is_ascii_lower_only(const char *s, size_t len) {
    for (size_t i = 0; i < len; i++) {
        unsigned char c = (unsigned char)s[i];
        if (c >= 0x80u || (c >= 'A' && c <= 'Z')) return false;
    }
    return true;
}

VeloNodeID velo_arena_add_node(
    VeloArena *arena,
    VeloNodeID parent_id,
    const char *raw_name,
    uint16_t name_len,
    uint32_t flags,
    uint64_t logical_bytes,
    uint64_t physical_bytes,
    int64_t mtime_sec,
    int64_t birthtime_sec,
    uint64_t ino,
    int32_t dev,
    uint8_t git_status,
    uint8_t tag_mask
) {
    if (!arena || arena->magic != VELO_ARENA_MAGIC) return VELO_NODE_INVALID;
    if (!raw_name) name_len = 0;

    pthread_rwlock_wrlock(&arena->rwlock);

    if (arena->count >= arena->capacity) {
        uint32_t new_cap = arena->capacity ? arena->capacity * 2u : 1024u;
        if (new_cap < arena->capacity || velo_arena_grow_columns(arena, new_cap) != 0) {
            pthread_rwlock_unlock(&arena->rwlock);
            return VELO_NODE_INVALID;
        }
    }

    bool unified_slab = (arena->folded_slab.base == arena->name_slab.base);

    if (velo_slab_ensure(&arena->name_slab, (size_t)name_len + 1u) != 0) {
        pthread_rwlock_unlock(&arena->rwlock);
        return VELO_NODE_INVALID;
    }
    if (unified_slab) {
        arena->folded_slab = arena->name_slab;
    }

    VeloNodeID id = arena->count;
    uint64_t raw_off = arena->name_slab.used;
    if (name_len > 0) {
        memcpy(arena->name_slab.base + raw_off, raw_name, name_len);
    }
    arena->name_slab.base[raw_off + name_len] = '\0';
    arena->name_slab.used += (size_t)name_len + 1u;
    if (unified_slab) {
        arena->folded_slab = arena->name_slab;
    }

    uint64_t fold_off = raw_off;
    uint16_t fold_len = name_len;

    if (name_len > 0 && !velo_is_ascii_lower_only(raw_name, name_len)) {
        char stack_buf[1024];
        size_t tmp_cap = (size_t)name_len * 3u + 16u;
        char *heap_buf = NULL;
        char *tmp = stack_buf;
        if (tmp_cap > sizeof(stack_buf)) {
            heap_buf = (char *)malloc(tmp_cap);
            if (!heap_buf) {
                pthread_rwlock_unlock(&arena->rwlock);
                return VELO_NODE_INVALID;
            }
            tmp = heap_buf;
        } else {
            tmp_cap = sizeof(stack_buf);
        }

        size_t fl = velo_fold_nfc_utf8(raw_name, name_len, tmp, tmp_cap);
        if (fl > UINT16_MAX) fl = UINT16_MAX;

        if (unified_slab) {
            if (velo_slab_ensure(&arena->name_slab, fl + 1u) != 0) {
                free(heap_buf);
                pthread_rwlock_unlock(&arena->rwlock);
                return VELO_NODE_INVALID;
            }
            fold_off = arena->name_slab.used;
            if (fl > 0) memcpy(arena->name_slab.base + fold_off, tmp, fl);
            arena->name_slab.base[fold_off + fl] = '\0';
            arena->name_slab.used += fl + 1u;
            arena->folded_slab = arena->name_slab;
        } else {
            if (velo_slab_ensure(&arena->folded_slab, fl + 1u) != 0) {
                free(heap_buf);
                pthread_rwlock_unlock(&arena->rwlock);
                return VELO_NODE_INVALID;
            }
            fold_off = arena->folded_slab.used;
            if (fl > 0) memcpy(arena->folded_slab.base + fold_off, tmp, fl);
            arena->folded_slab.base[fold_off + fl] = '\0';
            arena->folded_slab.used += fl + 1u;
        }
        fold_len = (uint16_t)fl;
        free(heap_buf);
    }

    const char *folded_ptr = arena->folded_slab.base + fold_off;
    uint64_t nb = velo_bloom64(folded_ptr, fold_len);
    uint64_t pb = nb;
    if (parent_id < arena->count) {
        pb |= arena->path_bloom64[parent_id];
    }

    uint16_t ext = velo_intern_ext(arena, raw_name ? raw_name : "", name_len, flags);

    arena->parent_id[id]      = parent_id;
    arena->name_offset[id]    = raw_off;
    arena->name_len[id]       = name_len;
    arena->folded_offset[id]  = fold_off;
    arena->folded_len[id]     = fold_len;
    arena->ext_id[id]         = ext;
    arena->name_bloom64[id]   = nb;
    arena->path_bloom64[id]   = pb;
    arena->flags[id]          = flags;
    arena->physical_bytes[id] = physical_bytes;
    arena->logical_bytes[id]  = logical_bytes;
    arena->mtime_sec[id]      = mtime_sec;
    arena->birthtime_sec[id]  = birthtime_sec;
    arena->frecency[id]       = 0.0f;
    arena->ino[id]            = ino;
    arena->dev[id]            = dev;
    arena->git_status[id]     = git_status;
    arena->tag_mask[id]       = tag_mask;

    arena->count = id + 1u;

    if (ino != 0) {
        (void)velo_ino_insert(arena, dev, ino, id);
    }

    pthread_rwlock_unlock(&arena->rwlock);
    return id;
}

void velo_arena_mark_tombstone(VeloArena *arena, VeloNodeID node_id) {
    if (!arena || arena->magic != VELO_ARENA_MAGIC) return;
    pthread_rwlock_wrlock(&arena->rwlock);
    if (node_id < arena->count) {
        arena->flags[node_id] |= VELO_FLAG_TOMBSTONE;
    }
    pthread_rwlock_unlock(&arena->rwlock);
}

bool velo_arena_get_node(const VeloArena *arena, VeloNodeID node_id, VeloNodeView *out_view) {
    if (!arena || arena->magic != VELO_ARENA_MAGIC || !out_view) return false;

    pthread_rwlock_rdlock((pthread_rwlock_t *)&arena->rwlock);
    if (node_id >= arena->count) {
        pthread_rwlock_unlock((pthread_rwlock_t *)&arena->rwlock);
        return false;
    }

    out_view->node_id        = node_id;
    out_view->parent_id      = arena->parent_id[node_id];
    out_view->flags          = arena->flags[node_id];
    out_view->logical_bytes  = arena->logical_bytes[node_id];
    out_view->physical_bytes = arena->physical_bytes[node_id];
    out_view->mtime_sec      = arena->mtime_sec[node_id];
    out_view->birthtime_sec  = arena->birthtime_sec[node_id];
    out_view->ino            = arena->ino[node_id];
    out_view->dev            = arena->dev[node_id];
    out_view->ext_id         = arena->ext_id[node_id];
    out_view->git_status     = arena->git_status[node_id];
    out_view->tag_mask       = arena->tag_mask[node_id];
    out_view->frecency       = arena->frecency[node_id];
    out_view->name           = arena->name_slab.base + arena->name_offset[node_id];
    out_view->name_len       = arena->name_len[node_id];

    pthread_rwlock_unlock((pthread_rwlock_t *)&arena->rwlock);
    return true;
}

static size_t velo_build_path_locked(const VeloArena *arena, VeloNodeID node_id, char *out_buf, size_t buf_cap) {
    if (node_id >= arena->count || buf_cap == 0) return 0;

    VeloNodeID chain[512];
    size_t depth = 0;
    VeloNodeID cur = node_id;

    while (cur < arena->count && depth < 512u) {
        chain[depth++] = cur;
        VeloNodeID p = arena->parent_id[cur];
        if (p == VELO_NODE_INVALID || p == cur) break;
        cur = p;
    }

    size_t pos = 0;
    for (size_t idx = depth; idx > 0; idx--) {
        VeloNodeID nid = chain[idx - 1u];
        const char *seg = arena->name_slab.base + arena->name_offset[nid];
        uint16_t slen = arena->name_len[nid];
        if (slen == 0) continue;

        if (pos > 0 && out_buf[pos - 1u] != '/' && seg[0] != '/') {
            if (pos + 1u < buf_cap) {
                out_buf[pos++] = '/';
            } else {
                break;
            }
        }
        size_t avail = buf_cap - 1u - pos;
        size_t copy_n = (slen < avail) ? slen : avail;
        if (copy_n > 0) {
            memcpy(out_buf + pos, seg, copy_n);
            pos += copy_n;
        }
        if (copy_n < slen) break;
    }

    out_buf[pos] = '\0';
    return pos;
}

size_t velo_arena_get_path(const VeloArena *arena, VeloNodeID node_id, char *out_buf, size_t buf_cap) {
    if (!arena || arena->magic != VELO_ARENA_MAGIC || !out_buf || buf_cap == 0) {
        if (out_buf && buf_cap > 0) out_buf[0] = '\0';
        return 0;
    }

    pthread_rwlock_rdlock((pthread_rwlock_t *)&arena->rwlock);
    size_t len = velo_build_path_locked(arena, node_id, out_buf, buf_cap);
    if (len == 0 && node_id >= arena->count) {
        out_buf[0] = '\0';
    }
    pthread_rwlock_unlock((pthread_rwlock_t *)&arena->rwlock);
    return len;
}

VeloNodeID velo_arena_find_by_path(const VeloArena *arena, const char *path) {
    if (!arena || arena->magic != VELO_ARENA_MAGIC || !path || !*path) return VELO_NODE_INVALID;

    size_t plen = strlen(path);
    while (plen > 1u && path[plen - 1u] == '/') plen--;

    /* Extract basename for fast filter */
    const char *base = path;
    size_t blen = plen;
    if (!(plen == 1u && path[0] == '/')) {
        for (size_t i = plen; i > 0; i--) {
            if (path[i - 1u] == '/') {
                base = path + i;
                blen = plen - i;
                break;
            }
        }
    }

    char tmp_path[PATH_MAX];
    VeloNodeID found = VELO_NODE_INVALID;

    pthread_rwlock_rdlock((pthread_rwlock_t *)&arena->rwlock);
    uint32_t n = arena->count;
    for (uint32_t i = 0; i < n; i++) {
        if (arena->flags[i] & VELO_FLAG_TOMBSTONE) continue;

        /* Check either full root match or basename match */
        uint16_t nlen = arena->name_len[i];
        const char *nptr = arena->name_slab.base + arena->name_offset[i];

        bool candidate = false;
        if (nlen == blen && memcmp(nptr, base, blen) == 0) {
            candidate = true;
        } else if (arena->parent_id[i] == VELO_NODE_INVALID &&
                   nlen == plen && memcmp(nptr, path, plen) == 0) {
            candidate = true;
        }

        if (candidate) {
            size_t got = velo_build_path_locked(arena, i, tmp_path, sizeof(tmp_path));
            if (got == plen && memcmp(tmp_path, path, plen) == 0) {
                found = i;
                break;
            }
        }
    }
    pthread_rwlock_unlock((pthread_rwlock_t *)&arena->rwlock);

    return found;
}

uint32_t velo_arena_node_count(const VeloArena *arena) {
    if (!arena || arena->magic != VELO_ARENA_MAGIC) return 0;
    pthread_rwlock_rdlock((pthread_rwlock_t *)&arena->rwlock);
    uint32_t c = arena->count;
    pthread_rwlock_unlock((pthread_rwlock_t *)&arena->rwlock);
    return c;
}

size_t velo_arena_ram_bytes(const VeloArena *arena) {
    if (!arena || arena->magic != VELO_ARENA_MAGIC) return 0;
    pthread_rwlock_rdlock((pthread_rwlock_t *)&arena->rwlock);

    size_t total = sizeof(VeloArena);
    total += velo_round_up_page((size_t)arena->capacity * sizeof(VeloNodeID));
    total += velo_round_up_page((size_t)arena->capacity * sizeof(uint64_t)) * 7u;
    total += velo_round_up_page((size_t)arena->capacity * sizeof(uint16_t)) * 3u;
    total += velo_round_up_page((size_t)arena->capacity * sizeof(uint32_t));
    total += velo_round_up_page((size_t)arena->capacity * sizeof(int64_t)) * 2u;
    total += velo_round_up_page((size_t)arena->capacity * sizeof(float));
    total += velo_round_up_page((size_t)arena->capacity * sizeof(int32_t));
    total += velo_round_up_page((size_t)arena->capacity * sizeof(uint8_t)) * 2u;

    total += arena->name_slab.capacity;
    if (arena->folded_slab.base && arena->folded_slab.base != arena->name_slab.base) {
        total += arena->folded_slab.capacity;
    }
    total += (size_t)arena->ino_bucket_count * sizeof(uint32_t);
    total += (size_t)arena->ino_slot_cap * sizeof(VeloInoSlot);
    total += (size_t)arena->ext_cap * sizeof(char *);

    pthread_rwlock_unlock((pthread_rwlock_t *)&arena->rwlock);
    return total;
}

void velo_arena_touch_frecency(VeloArena *arena, VeloNodeID node_id, float delta) {
    if (!arena || arena->magic != VELO_ARENA_MAGIC) return;
    pthread_rwlock_wrlock(&arena->rwlock);
    if (node_id < arena->count) {
        arena->frecency[node_id] += delta;
    }
    pthread_rwlock_unlock(&arena->rwlock);
}

void velo_arena_set_git_status(VeloArena *arena, VeloNodeID node_id, uint8_t git_status) {
    if (!arena || arena->magic != VELO_ARENA_MAGIC) return;
    pthread_rwlock_wrlock(&arena->rwlock);
    if (node_id < arena->count) {
        arena->git_status[node_id] = git_status;
    }
    pthread_rwlock_unlock(&arena->rwlock);
}

size_t velo_arena_find_hardlinks(
    const VeloArena *arena,
    int32_t dev,
    uint64_t ino,
    VeloNodeID *out_nodes,
    size_t max_nodes
) {
    if (!arena || arena->magic != VELO_ARENA_MAGIC || !out_nodes || max_nodes == 0 || ino == 0) {
        return 0;
    }

    size_t found = 0;
    pthread_rwlock_rdlock((pthread_rwlock_t *)&arena->rwlock);

    if (arena->ino_buckets && arena->ino_bucket_count > 0) {
        uint64_t h = velo_hash_dev_ino(dev, ino);
        uint32_t b = (uint32_t)(h & (arena->ino_bucket_count - 1u));
        uint32_t idx = arena->ino_buckets[b];
        while (idx != UINT32_MAX && found < max_nodes) {
            const VeloInoSlot *slot = &arena->ino_slots[idx];
            if (slot->ino == ino && slot->dev == dev) {
                VeloNodeID nid = slot->node_id;
                if (nid < arena->count && !(arena->flags[nid] & VELO_FLAG_TOMBSTONE)) {
                    out_nodes[found++] = nid;
                }
            }
            idx = slot->next_idx;
        }
    }

    pthread_rwlock_unlock((pthread_rwlock_t *)&arena->rwlock);
    return found;
}

/* =========================================================================
 * Warm-Start Compressed Cache (.velocache)
 * ========================================================================= */

typedef struct {
    uint32_t magic;
    uint32_t version;
    uint64_t fsevents_id;
    uint32_t count;
    uint32_t capacity;
    uint64_t name_slab_used;
    uint64_t folded_slab_used; /* 0 means aliased to name_slab */
    uint32_t ext_count;
    uint32_t ext_bytes;
    uint64_t raw_payload_size;
    uint32_t payload_crc32c;
    uint32_t reserved;
    uint64_t compressed_size;
} VeloCacheHeader;

static int velo_mkdir_parents(const char *path) {
    char tmp[PATH_MAX];
    size_t len = strlen(path);
    if (len == 0 || len >= sizeof(tmp)) return -1;
    memcpy(tmp, path, len + 1u);

    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            if (mkdir(tmp, 0755) != 0 && errno != EEXIST) return -1;
            *p = '/';
        }
    }
    return 0;
}

static int velo_write_all(int fd, const uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t w = write(fd, buf + off, len - off);
        if (w < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        off += (size_t)w;
    }
    return 0;
}

static int velo_read_all(int fd, uint8_t *buf, size_t len) {
    size_t off = 0;
    while (off < len) {
        ssize_t r = read(fd, buf + off, len - off);
        if (r < 0) {
            if (errno == EINTR) continue;
            return -1;
        }
        if (r == 0) return -1;
        off += (size_t)r;
    }
    return 0;
}

int velo_arena_save_cache(const VeloArena *arena, const char *cache_path, uint64_t fsevents_id) {
    if (!arena || arena->magic != VELO_ARENA_MAGIC || !cache_path || !*cache_path) return -1;
    if (velo_mkdir_parents(cache_path) != 0) return -1;

    pthread_rwlock_rdlock((pthread_rwlock_t *)&arena->rwlock);

    uint32_t count = arena->count;
    bool separate_folded = (arena->folded_slab.base && arena->folded_slab.base != arena->name_slab.base);
    uint64_t name_used = arena->name_slab.used;
    uint64_t folded_used = separate_folded ? arena->folded_slab.used : 0ULL;

    size_t ext_bytes = 0;
    for (uint16_t i = 0; i < arena->ext_count; i++) {
        ext_bytes += sizeof(uint16_t) + strlen(arena->ext_names[i]);
    }

    size_t c = (size_t)count;
    size_t col_bytes =
        c * sizeof(VeloNodeID) +
        c * sizeof(uint64_t) * 7u +
        c * sizeof(uint16_t) * 3u +
        c * sizeof(uint32_t) +
        c * sizeof(int64_t) * 2u +
        c * sizeof(float) +
        c * sizeof(int32_t) +
        c * sizeof(uint8_t) * 2u;

    size_t raw_size = col_bytes + (size_t)name_used + (size_t)folded_used + ext_bytes;
    uint8_t *raw_buf = (uint8_t *)malloc(raw_size > 0 ? raw_size : 1u);
    if (!raw_buf) {
        pthread_rwlock_unlock((pthread_rwlock_t *)&arena->rwlock);
        return -1;
    }

    uint8_t *p = raw_buf;
    #define PACK_COL(arr, elem_sz) do { \
        if (c > 0) { memcpy(p, (arr), c * (elem_sz)); p += c * (elem_sz); } \
    } while (0)

    PACK_COL(arena->parent_id, sizeof(VeloNodeID));
    PACK_COL(arena->name_offset, sizeof(uint64_t));
    PACK_COL(arena->name_len, sizeof(uint16_t));
    PACK_COL(arena->folded_offset, sizeof(uint64_t));
    PACK_COL(arena->folded_len, sizeof(uint16_t));
    PACK_COL(arena->ext_id, sizeof(uint16_t));
    PACK_COL(arena->name_bloom64, sizeof(uint64_t));
    PACK_COL(arena->path_bloom64, sizeof(uint64_t));
    PACK_COL(arena->flags, sizeof(uint32_t));
    PACK_COL(arena->physical_bytes, sizeof(uint64_t));
    PACK_COL(arena->logical_bytes, sizeof(uint64_t));
    PACK_COL(arena->mtime_sec, sizeof(int64_t));
    PACK_COL(arena->birthtime_sec, sizeof(int64_t));
    PACK_COL(arena->frecency, sizeof(float));
    PACK_COL(arena->ino, sizeof(uint64_t));
    PACK_COL(arena->dev, sizeof(int32_t));
    PACK_COL(arena->git_status, sizeof(uint8_t));
    PACK_COL(arena->tag_mask, sizeof(uint8_t));
    #undef PACK_COL

    if (name_used > 0) {
        memcpy(p, arena->name_slab.base, (size_t)name_used);
        p += name_used;
    }
    if (folded_used > 0) {
        memcpy(p, arena->folded_slab.base, (size_t)folded_used);
        p += folded_used;
    }
    for (uint16_t i = 0; i < arena->ext_count; i++) {
        uint16_t elen = (uint16_t)strlen(arena->ext_names[i]);
        memcpy(p, &elen, sizeof(elen));
        p += sizeof(elen);
        if (elen > 0) {
            memcpy(p, arena->ext_names[i], elen);
            p += elen;
        }
    }

    VeloCacheHeader hdr = {
        .magic = VELO_CACHE_MAGIC,
        .version = VELO_CACHE_VERSION,
        .fsevents_id = fsevents_id,
        .count = count,
        .capacity = arena->capacity,
        .name_slab_used = name_used,
        .folded_slab_used = folded_used,
        .ext_count = arena->ext_count,
        .ext_bytes = (uint32_t)ext_bytes,
        .raw_payload_size = (uint64_t)raw_size,
        .payload_crc32c = velo_arena_crc32c(0u, raw_buf, raw_size),
        .reserved = 0u,
        .compressed_size = 0ULL
    };

    pthread_rwlock_unlock((pthread_rwlock_t *)&arena->rwlock);

    size_t comp_cap = raw_size + (raw_size >> 4) + 65536u;
    uint8_t *comp_buf = (uint8_t *)malloc(comp_cap);
    if (!comp_buf) {
        free(raw_buf);
        return -1;
    }

    size_t comp_len = 0;
    if (raw_size > 0) {
        comp_len = compression_encode_buffer(
            comp_buf, comp_cap, raw_buf, raw_size, NULL, COMPRESSION_LZ4
        );
        if (comp_len == 0) {
            free(comp_buf);
            free(raw_buf);
            return -1;
        }
    }
    free(raw_buf);
    hdr.compressed_size = (uint64_t)comp_len;

    char tmp_path[PATH_MAX];
    int n = snprintf(tmp_path, sizeof(tmp_path), "%s.tmp.%d", cache_path, (int)getpid());
    if (n < 0 || (size_t)n >= sizeof(tmp_path)) {
        free(comp_buf);
        return -1;
    }

    int fd = open(tmp_path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0) {
        free(comp_buf);
        return -1;
    }

    int rc = 0;
    if (velo_write_all(fd, (const uint8_t *)&hdr, sizeof(hdr)) != 0 ||
        (comp_len > 0 && velo_write_all(fd, comp_buf, comp_len) != 0) ||
        fsync(fd) != 0) {
        rc = -1;
    }
    close(fd);
    free(comp_buf);

    if (rc == 0) {
        if (rename(tmp_path, cache_path) != 0) {
            unlink(tmp_path);
            return -1;
        }
    } else {
        unlink(tmp_path);
    }

    return rc;
}

VeloArena *velo_arena_load_cache(const char *cache_path, uint64_t *out_fsevents_id) {
    if (!cache_path || !*cache_path) return NULL;

    int fd = open(cache_path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return NULL;

    struct stat st;
    if (fstat(fd, &st) != 0 || (size_t)st.st_size < sizeof(VeloCacheHeader)) {
        close(fd);
        return NULL;
    }

    VeloCacheHeader hdr;
    if (velo_read_all(fd, (uint8_t *)&hdr, sizeof(hdr)) != 0) {
        close(fd);
        return NULL;
    }

    if (hdr.magic != VELO_CACHE_MAGIC || hdr.version != VELO_CACHE_VERSION) {
        close(fd);
        return NULL;
    }

    if ((uint64_t)st.st_size != sizeof(VeloCacheHeader) + (uint64_t)hdr.compressed_size) {
        close(fd);
        return NULL;
    }

    size_t raw_size = (size_t)hdr.raw_payload_size;
    uint8_t *raw_buf = (uint8_t *)malloc(raw_size > 0 ? raw_size : 1u);
    if (!raw_buf) {
        close(fd);
        return NULL;
    }

    if (hdr.compressed_size > 0) {
        uint8_t *comp_buf = (uint8_t *)malloc(hdr.compressed_size);
        if (!comp_buf) {
            free(raw_buf);
            close(fd);
            return NULL;
        }
        if (velo_read_all(fd, comp_buf, hdr.compressed_size) != 0) {
            free(comp_buf);
            free(raw_buf);
            close(fd);
            return NULL;
        }
        size_t decoded = compression_decode_buffer(
            raw_buf, raw_size, comp_buf, hdr.compressed_size, NULL, COMPRESSION_LZ4
        );
        free(comp_buf);
        if (decoded != raw_size) {
            free(raw_buf);
            close(fd);
            return NULL;
        }
    }
    close(fd);

    if (velo_arena_crc32c(0u, raw_buf, raw_size) != hdr.payload_crc32c) {
        free(raw_buf);
        return NULL;
    }

    uint32_t cap = hdr.capacity > hdr.count ? hdr.capacity : hdr.count;
    VeloArena *arena = velo_arena_create(cap > 64u ? cap : 64u);
    if (!arena) {
        free(raw_buf);
        return NULL;
    }

    size_t c = (size_t)hdr.count;
    size_t expected_cols =
        c * sizeof(VeloNodeID) +
        c * sizeof(uint64_t) * 7u +
        c * sizeof(uint16_t) * 3u +
        c * sizeof(uint32_t) +
        c * sizeof(int64_t) * 2u +
        c * sizeof(float) +
        c * sizeof(int32_t) +
        c * sizeof(uint8_t) * 2u;

    if (raw_size < expected_cols + (size_t)hdr.name_slab_used + (size_t)hdr.folded_slab_used + (size_t)hdr.ext_bytes) {
        velo_arena_destroy(arena);
        free(raw_buf);
        return NULL;
    }

    const uint8_t *p = raw_buf;
    #define UNPACK_COL(arr, elem_sz) do { \
        if (c > 0) { memcpy((arr), p, c * (elem_sz)); p += c * (elem_sz); } \
    } while (0)

    UNPACK_COL(arena->parent_id, sizeof(VeloNodeID));
    UNPACK_COL(arena->name_offset, sizeof(uint64_t));
    UNPACK_COL(arena->name_len, sizeof(uint16_t));
    UNPACK_COL(arena->folded_offset, sizeof(uint64_t));
    UNPACK_COL(arena->folded_len, sizeof(uint16_t));
    UNPACK_COL(arena->ext_id, sizeof(uint16_t));
    UNPACK_COL(arena->name_bloom64, sizeof(uint64_t));
    UNPACK_COL(arena->path_bloom64, sizeof(uint64_t));
    UNPACK_COL(arena->flags, sizeof(uint32_t));
    UNPACK_COL(arena->physical_bytes, sizeof(uint64_t));
    UNPACK_COL(arena->logical_bytes, sizeof(uint64_t));
    UNPACK_COL(arena->mtime_sec, sizeof(int64_t));
    UNPACK_COL(arena->birthtime_sec, sizeof(int64_t));
    UNPACK_COL(arena->frecency, sizeof(float));
    UNPACK_COL(arena->ino, sizeof(uint64_t));
    UNPACK_COL(arena->dev, sizeof(int32_t));
    UNPACK_COL(arena->git_status, sizeof(uint8_t));
    UNPACK_COL(arena->tag_mask, sizeof(uint8_t));
    #undef UNPACK_COL

    if (hdr.name_slab_used > 0) {
        if (velo_slab_ensure(&arena->name_slab, (size_t)hdr.name_slab_used) != 0) {
            velo_arena_destroy(arena);
            free(raw_buf);
            return NULL;
        }
        memcpy(arena->name_slab.base, p, (size_t)hdr.name_slab_used);
        arena->name_slab.used = (size_t)hdr.name_slab_used;
        p += hdr.name_slab_used;
    }

    if (hdr.folded_slab_used > 0) {
        if (velo_slab_init(&arena->folded_slab, (size_t)hdr.folded_slab_used) != 0) {
            velo_arena_destroy(arena);
            free(raw_buf);
            return NULL;
        }
        memcpy(arena->folded_slab.base, p, (size_t)hdr.folded_slab_used);
        arena->folded_slab.used = (size_t)hdr.folded_slab_used;
        p += hdr.folded_slab_used;
    } else {
        arena->folded_slab = arena->name_slab;
    }

    /* Restore interned extensions */
    for (uint16_t i = 0; i < arena->ext_count; i++) {
        free(arena->ext_names[i]);
    }
    arena->ext_count = 0;
    if (hdr.ext_count > arena->ext_cap) {
        char **narr = (char **)realloc(arena->ext_names, (size_t)hdr.ext_count * sizeof(char *));
        if (!narr) {
            velo_arena_destroy(arena);
            free(raw_buf);
            return NULL;
        }
        arena->ext_names = narr;
        arena->ext_cap = (uint16_t)hdr.ext_count;
    }

    for (uint32_t i = 0; i < hdr.ext_count; i++) {
        uint16_t elen = 0;
        memcpy(&elen, p, sizeof(elen));
        p += sizeof(elen);
        char *s = (char *)malloc((size_t)elen + 1u);
        if (!s) {
            velo_arena_destroy(arena);
            free(raw_buf);
            return NULL;
        }
        if (elen > 0) {
            memcpy(s, p, elen);
            p += elen;
        }
        s[elen] = '\0';
        arena->ext_names[arena->ext_count++] = s;
    }

    free(raw_buf);

    arena->count = hdr.count;
    for (uint32_t i = 0; i < hdr.count; i++) {
        if (arena->ino[i] != 0) {
            (void)velo_ino_insert(arena, arena->dev[i], arena->ino[i], i);
        }
    }

    if (out_fsevents_id) {
        *out_fsevents_id = hdr.fsevents_id;
    }
    return arena;
}
