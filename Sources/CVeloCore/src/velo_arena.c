#include "velo_internal.h"

#include <CoreFoundation/CoreFoundation.h>
#include <compression.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#if defined(__aarch64__)
#include <arm_neon.h>
#endif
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
    size_t needed = slab->used + extra_bytes;
    size_t new_cap = slab->capacity ? slab->capacity : 65536u;
    if (new_cap < (16u * 1024u * 1024u)) {
        while (new_cap < needed) {
            if (new_cap > SIZE_MAX / 2u) return -1;
            new_cap *= 2u;
        }
    } else {
        while (new_cap < needed) {
            size_t step = new_cap / 4u;
            if (step < (4u * 1024u * 1024u)) step = (4u * 1024u * 1024u);
            if (new_cap > SIZE_MAX - step) return -1;
            new_cap += step;
        }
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

/* =========================================================================
 * UTF-8 NFD/NFC Folding & 64-bit Bloom Hash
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
 * Extension Interning
 * ========================================================================= */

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
    if (!(arena->name_offset    = velo_mmap_aligned(c * sizeof(uint32_t), NULL))) return -1;
    if (!(arena->name_len       = velo_mmap_aligned(c * sizeof(uint16_t), NULL))) return -1;
    if (!(arena->folded_offset  = velo_mmap_aligned(c * sizeof(uint32_t), NULL))) return -1;
    if (!(arena->folded_len     = velo_mmap_aligned(c * sizeof(uint16_t), NULL))) return -1;
    if (!(arena->ext_id         = velo_mmap_aligned(c * sizeof(uint16_t), NULL))) return -1;
    if (!(arena->name_bloom64   = velo_mmap_aligned(c * sizeof(uint64_t), NULL))) return -1;
    if (!(arena->path_bloom64   = velo_mmap_aligned(c * sizeof(uint64_t), NULL))) return -1;
    if (!(arena->flags          = velo_mmap_aligned(c * sizeof(uint32_t), NULL))) return -1;
    if (!(arena->physical_bytes = velo_mmap_aligned(c * sizeof(uint64_t), NULL))) return -1;
    if (!(arena->logical_bytes  = velo_mmap_aligned(c * sizeof(uint64_t), NULL))) return -1;
    if (!(arena->mtime_sec      = velo_mmap_aligned(c * sizeof(int64_t), NULL))) return -1;
    if (!(arena->birthtime_sec  = velo_mmap_aligned(c * sizeof(uint32_t), NULL))) return -1;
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
    if (velo_grow_column((void **)&arena->name_offset, old_cap, new_cap, sizeof(uint32_t)) != 0) return -1;
    if (velo_grow_column((void **)&arena->name_len, old_cap, new_cap, sizeof(uint16_t)) != 0) return -1;
    if (velo_grow_column((void **)&arena->folded_offset, old_cap, new_cap, sizeof(uint32_t)) != 0) return -1;
    if (velo_grow_column((void **)&arena->folded_len, old_cap, new_cap, sizeof(uint16_t)) != 0) return -1;
    if (velo_grow_column((void **)&arena->ext_id, old_cap, new_cap, sizeof(uint16_t)) != 0) return -1;
    if (velo_grow_column((void **)&arena->name_bloom64, old_cap, new_cap, sizeof(uint64_t)) != 0) return -1;
    if (velo_grow_column((void **)&arena->path_bloom64, old_cap, new_cap, sizeof(uint64_t)) != 0) return -1;
    if (velo_grow_column((void **)&arena->flags, old_cap, new_cap, sizeof(uint32_t)) != 0) return -1;
    if (velo_grow_column((void **)&arena->physical_bytes, old_cap, new_cap, sizeof(uint64_t)) != 0) return -1;
    if (velo_grow_column((void **)&arena->logical_bytes, old_cap, new_cap, sizeof(uint64_t)) != 0) return -1;
    if (velo_grow_column((void **)&arena->mtime_sec, old_cap, new_cap, sizeof(int64_t)) != 0) return -1;
    if (velo_grow_column((void **)&arena->birthtime_sec, old_cap, new_cap, sizeof(uint32_t)) != 0) return -1;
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

    return arena;
}

void velo_arena_destroy(VeloArena *arena) {
    if (!arena) return;
    size_t c = (size_t)arena->capacity;

    velo_munmap_aligned(arena->parent_id, c * sizeof(VeloNodeID));
    velo_munmap_aligned(arena->name_offset, c * sizeof(uint32_t));
    velo_munmap_aligned(arena->name_len, c * sizeof(uint16_t));
    velo_munmap_aligned(arena->folded_offset, c * sizeof(uint32_t));
    velo_munmap_aligned(arena->folded_len, c * sizeof(uint16_t));
    velo_munmap_aligned(arena->ext_id, c * sizeof(uint16_t));
    velo_munmap_aligned(arena->name_bloom64, c * sizeof(uint64_t));
    velo_munmap_aligned(arena->path_bloom64, c * sizeof(uint64_t));
    velo_munmap_aligned(arena->flags, c * sizeof(uint32_t));
    velo_munmap_aligned(arena->physical_bytes, c * sizeof(uint64_t));
    velo_munmap_aligned(arena->logical_bytes, c * sizeof(uint64_t));
    velo_munmap_aligned(arena->mtime_sec, c * sizeof(int64_t));
    velo_munmap_aligned(arena->birthtime_sec, c * sizeof(uint32_t));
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
    if (arena->name_slab.used > (size_t)UINT32_MAX - (size_t)name_len - 1u) {
        pthread_rwlock_unlock(&arena->rwlock);
        return VELO_NODE_INVALID;
    }
    uint32_t raw_off = (uint32_t)arena->name_slab.used;
    if (name_len > 0) {
        memcpy(arena->name_slab.base + raw_off, raw_name, name_len);
    }
    arena->name_slab.base[raw_off + name_len] = '\0';
    arena->name_slab.used += (size_t)name_len + 1u;
    if (unified_slab) {
        arena->folded_slab = arena->name_slab;
    }

    uint32_t fold_off = raw_off;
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
            if (arena->name_slab.used > (size_t)UINT32_MAX - fl - 1u ||
                velo_slab_ensure(&arena->name_slab, fl + 1u) != 0) {
                free(heap_buf);
                pthread_rwlock_unlock(&arena->rwlock);
                return VELO_NODE_INVALID;
            }
            fold_off = (uint32_t)arena->name_slab.used;
            if (fl > 0) memcpy(arena->name_slab.base + fold_off, tmp, fl);
            arena->name_slab.base[fold_off + fl] = '\0';
            arena->name_slab.used += fl + 1u;
            arena->folded_slab = arena->name_slab;
        } else {
            if (arena->folded_slab.used > (size_t)UINT32_MAX - fl - 1u ||
                velo_slab_ensure(&arena->folded_slab, fl + 1u) != 0) {
                free(heap_buf);
                pthread_rwlock_unlock(&arena->rwlock);
                return VELO_NODE_INVALID;
            }
            fold_off = (uint32_t)arena->folded_slab.used;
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
    uint32_t btime32 = (birthtime_sec > 0)
        ? ((uint64_t)birthtime_sec > UINT32_MAX ? UINT32_MAX : (uint32_t)birthtime_sec)
        : 0u;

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
    arena->birthtime_sec[id]  = btime32;
    arena->frecency[id]       = 0.0f;
    arena->ino[id]            = ino;
    arena->dev[id]            = dev;
    arena->git_status[id]     = git_status;
    arena->tag_mask[id]       = tag_mask;

    arena->count = id + 1u;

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
    out_view->birthtime_sec  = (int64_t)arena->birthtime_sec[node_id];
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

    size_t c = (size_t)arena->capacity;
    size_t total = sizeof(VeloArena);
    total += velo_round_up_page(c * sizeof(VeloNodeID));          /* parent_id */
    total += velo_round_up_page(c * sizeof(uint32_t)) * 4u;       /* name_offset, folded_offset, flags, birthtime_sec */
    total += velo_round_up_page(c * sizeof(uint16_t)) * 3u;       /* name_len, folded_len, ext_id */
    total += velo_round_up_page(c * sizeof(uint64_t)) * 5u;       /* name_bloom64, path_bloom64, physical_bytes, logical_bytes, ino */
    total += velo_round_up_page(c * sizeof(int64_t));             /* mtime_sec */
    total += velo_round_up_page(c * sizeof(float));               /* frecency */
    total += velo_round_up_page(c * sizeof(int32_t));             /* dev */
    total += velo_round_up_page(c * sizeof(uint8_t)) * 2u;        /* git_status, tag_mask */

    total += arena->name_slab.capacity;
    if (arena->folded_slab.base && arena->folded_slab.base != arena->name_slab.base) {
        total += arena->folded_slab.capacity;
    }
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

    uint32_t count = arena->count;
    const uint64_t *inos = arena->ino;
    const int32_t *devs = arena->dev;
    const uint32_t *flags = arena->flags;
    uint32_t i = 0;

#if defined(__aarch64__)
    uint64x2_t target = vdupq_n_u64(ino);
    for (; i + 8u <= count && found < max_nodes; i += 8u) {
        uint64x2_t v0 = vld1q_u64(inos + i);
        uint64x2_t v1 = vld1q_u64(inos + i + 2u);
        uint64x2_t v2 = vld1q_u64(inos + i + 4u);
        uint64x2_t v3 = vld1q_u64(inos + i + 6u);
        uint64x2_t m0 = vceqq_u64(v0, target);
        uint64x2_t m1 = vceqq_u64(v1, target);
        uint64x2_t m2 = vceqq_u64(v2, target);
        uint64x2_t m3 = vceqq_u64(v3, target);
        uint64x2_t any = vorrq_u64(vorrq_u64(m0, m1), vorrq_u64(m2, m3));
        if (vmaxvq_u32(vreinterpretq_u32_u64(any)) != 0u) {
            for (uint32_t k = 0; k < 8u && found < max_nodes; k++) {
                uint32_t nid = i + k;
                if (inos[nid] == ino && devs[nid] == dev && !(flags[nid] & VELO_FLAG_TOMBSTONE)) {
                    out_nodes[found++] = nid;
                }
            }
        }
    }
#endif
    for (; i < count && found < max_nodes; i++) {
        if (inos[i] == ino && devs[i] == dev && !(flags[i] & VELO_FLAG_TOMBSTONE)) {
            out_nodes[found++] = i;
        }
    }

    pthread_rwlock_unlock((pthread_rwlock_t *)&arena->rwlock);
    return found;
}

/* =========================================================================
 * Warm-Start Parallel Section LZ4 Cache (.velocache v2)
 * ========================================================================= */

#define VELO_CACHE_SECTIONS 21u
#define VELO_SEC_RAW        1u

typedef struct {
    uint64_t comp_offset;
    uint64_t comp_size;
    uint64_t raw_size;
    uint32_t crc32c;
    uint32_t flags;
} VeloCacheSection;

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
    VeloCacheSection sections[VELO_CACHE_SECTIONS];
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
    uint8_t *ext_buf = NULL;
    if (ext_bytes > 0) {
        ext_buf = (uint8_t *)malloc(ext_bytes);
        if (!ext_buf) {
            pthread_rwlock_unlock((pthread_rwlock_t *)&arena->rwlock);
            return -1;
        }
        uint8_t *ep = ext_buf;
        for (uint16_t i = 0; i < arena->ext_count; i++) {
            uint16_t elen = (uint16_t)strlen(arena->ext_names[i]);
            memcpy(ep, &elen, sizeof(elen));
            ep += sizeof(elen);
            if (elen > 0) {
                memcpy(ep, arena->ext_names[i], elen);
                ep += elen;
            }
        }
    }

    size_t c = (size_t)count;
    const void *src_ptrs[VELO_CACHE_SECTIONS] = {
        arena->parent_id,
        arena->name_offset,
        arena->name_len,
        arena->folded_offset,
        arena->folded_len,
        arena->ext_id,
        arena->name_bloom64,
        arena->path_bloom64,
        arena->flags,
        arena->physical_bytes,
        arena->logical_bytes,
        arena->mtime_sec,
        arena->birthtime_sec,
        arena->frecency,
        arena->ino,
        arena->dev,
        arena->git_status,
        arena->tag_mask,
        arena->name_slab.base,
        separate_folded ? arena->folded_slab.base : NULL,
        ext_buf
    };
    size_t raw_sizes[VELO_CACHE_SECTIONS] = {
        c * sizeof(VeloNodeID),
        c * sizeof(uint32_t),
        c * sizeof(uint16_t),
        c * sizeof(uint32_t),
        c * sizeof(uint16_t),
        c * sizeof(uint16_t),
        c * sizeof(uint64_t),
        c * sizeof(uint64_t),
        c * sizeof(uint32_t),
        c * sizeof(uint64_t),
        c * sizeof(uint64_t),
        c * sizeof(int64_t),
        c * sizeof(uint32_t),
        c * sizeof(float),
        c * sizeof(uint64_t),
        c * sizeof(int32_t),
        c * sizeof(uint8_t),
        c * sizeof(uint8_t),
        (size_t)name_used,
        (size_t)folded_used,
        ext_bytes
    };

    VeloCacheHeader hdr;
    memset(&hdr, 0, sizeof(hdr));
    hdr.magic = VELO_CACHE_MAGIC;
    hdr.version = VELO_CACHE_VERSION;
    hdr.fsevents_id = fsevents_id;
    hdr.count = count;
    hdr.capacity = arena->capacity;
    hdr.name_slab_used = name_used;
    hdr.folded_slab_used = folded_used;
    hdr.ext_count = arena->ext_count;
    hdr.ext_bytes = (uint32_t)ext_bytes;

    uint8_t *comp_bufs[VELO_CACHE_SECTIONS] = {0};
    __block atomic_bool enc_failed = false;

    const void *const *src_arr = src_ptrs;
    const size_t *raw_arr = raw_sizes;
    uint8_t **comp_arr = comp_bufs;
    VeloCacheSection *sec_arr = hdr.sections;

    dispatch_apply(VELO_CACHE_SECTIONS, DISPATCH_APPLY_AUTO, ^(size_t s) {
        size_t rsz = raw_arr[s];
        const uint8_t *src = (const uint8_t *)src_arr[s];
        sec_arr[s].raw_size = (uint64_t)rsz;
        if (rsz == 0 || !src) {
            sec_arr[s].comp_size = 0;
            sec_arr[s].crc32c = 0;
            sec_arr[s].flags = 0;
            return;
        }
        sec_arr[s].crc32c = velo_arena_crc32c(0u, src, rsz);

        size_t cap = rsz + (rsz >> 4) + 4096u;
        uint8_t *cbuf = (uint8_t *)malloc(cap);
        if (!cbuf) {
            atomic_store(&enc_failed, true);
            return;
        }
        size_t clen = compression_encode_buffer(cbuf, cap, src, rsz, NULL, COMPRESSION_LZ4);
        if (clen > 0 && clen < rsz) {
            comp_arr[s] = cbuf;
            sec_arr[s].comp_size = (uint64_t)clen;
            sec_arr[s].flags = 0u;
        } else {
            /* Store uncompressed when LZ4 does not shrink */
            memcpy(cbuf, src, rsz);
            comp_arr[s] = cbuf;
            sec_arr[s].comp_size = (uint64_t)rsz;
            sec_arr[s].flags = VELO_SEC_RAW;
        }
    });

    pthread_rwlock_unlock((pthread_rwlock_t *)&arena->rwlock);
    free(ext_buf);

    if (atomic_load(&enc_failed)) {
        for (size_t s = 0; s < VELO_CACHE_SECTIONS; s++) free(comp_bufs[s]);
        return -1;
    }

    uint64_t offset = sizeof(VeloCacheHeader);
    for (size_t s = 0; s < VELO_CACHE_SECTIONS; s++) {
        if (hdr.sections[s].comp_size > 0) {
            hdr.sections[s].comp_offset = offset;
            offset += hdr.sections[s].comp_size;
        }
    }

    char tmp_path[PATH_MAX];
    int n = snprintf(tmp_path, sizeof(tmp_path), "%s.tmp.%d", cache_path, (int)getpid());
    if (n < 0 || (size_t)n >= sizeof(tmp_path)) {
        for (size_t s = 0; s < VELO_CACHE_SECTIONS; s++) free(comp_bufs[s]);
        return -1;
    }

    int fd = open(tmp_path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0) {
        for (size_t s = 0; s < VELO_CACHE_SECTIONS; s++) free(comp_bufs[s]);
        return -1;
    }

    int rc = velo_write_all(fd, (const uint8_t *)&hdr, sizeof(hdr));
    for (size_t s = 0; s < VELO_CACHE_SECTIONS && rc == 0; s++) {
        if (hdr.sections[s].comp_size > 0 && comp_bufs[s]) {
            rc = velo_write_all(fd, comp_bufs[s], (size_t)hdr.sections[s].comp_size);
        }
    }
    if (rc == 0 && fsync(fd) != 0) {
        rc = -1;
    }
    close(fd);
    for (size_t s = 0; s < VELO_CACHE_SECTIONS; s++) free(comp_bufs[s]);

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
    if (fstat(fd, &st) != 0 || st.st_size < (off_t)sizeof(VeloCacheHeader)) {
        close(fd);
        return NULL;
    }
    size_t file_size = (size_t)st.st_size;

    uint8_t *mapped = (uint8_t *)mmap(NULL, file_size, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (mapped == MAP_FAILED) return NULL;

    VeloCacheHeader hdr;
    memcpy(&hdr, mapped, sizeof(hdr));

    if (hdr.magic != VELO_CACHE_MAGIC ||
        hdr.version != VELO_CACHE_VERSION ||
        hdr.count > hdr.capacity) {
        munmap(mapped, file_size);
        return NULL;
    }

    size_t c = (size_t)hdr.count;
    size_t expected_raw[VELO_CACHE_SECTIONS] = {
        c * sizeof(VeloNodeID),
        c * sizeof(uint32_t),
        c * sizeof(uint16_t),
        c * sizeof(uint32_t),
        c * sizeof(uint16_t),
        c * sizeof(uint16_t),
        c * sizeof(uint64_t),
        c * sizeof(uint64_t),
        c * sizeof(uint32_t),
        c * sizeof(uint64_t),
        c * sizeof(uint64_t),
        c * sizeof(int64_t),
        c * sizeof(uint32_t),
        c * sizeof(float),
        c * sizeof(uint64_t),
        c * sizeof(int32_t),
        c * sizeof(uint8_t),
        c * sizeof(uint8_t),
        (size_t)hdr.name_slab_used,
        (size_t)hdr.folded_slab_used,
        (size_t)hdr.ext_bytes
    };

    for (size_t s = 0; s < VELO_CACHE_SECTIONS; s++) {
        const VeloCacheSection *sec = &hdr.sections[s];
        if (sec->raw_size != (uint64_t)expected_raw[s]) {
            munmap(mapped, file_size);
            return NULL;
        }
        if (sec->comp_size > 0) {
            if (sec->comp_offset < sizeof(VeloCacheHeader) ||
                sec->comp_offset > (uint64_t)file_size ||
                sec->comp_size > (uint64_t)file_size - sec->comp_offset) {
                munmap(mapped, file_size);
                return NULL;
            }
        } else if (sec->raw_size > 0) {
            munmap(mapped, file_size);
            return NULL;
        }
    }

    uint32_t cap = hdr.capacity > hdr.count ? hdr.capacity : hdr.count;
    VeloArena *arena = velo_arena_create(cap > 64u ? cap : 64u);
    if (!arena) {
        munmap(mapped, file_size);
        return NULL;
    }

    if (hdr.name_slab_used > 0) {
        if (velo_slab_ensure(&arena->name_slab, (size_t)hdr.name_slab_used) != 0) {
            velo_arena_destroy(arena);
            munmap(mapped, file_size);
            return NULL;
        }
        arena->name_slab.used = (size_t)hdr.name_slab_used;
    }
    if (hdr.folded_slab_used > 0) {
        if (velo_slab_init(&arena->folded_slab, (size_t)hdr.folded_slab_used) != 0) {
            velo_arena_destroy(arena);
            munmap(mapped, file_size);
            return NULL;
        }
        arena->folded_slab.used = (size_t)hdr.folded_slab_used;
    } else {
        arena->folded_slab = arena->name_slab;
    }

    uint8_t *ext_raw = NULL;
    if (hdr.ext_bytes > 0) {
        ext_raw = (uint8_t *)malloc((size_t)hdr.ext_bytes);
        if (!ext_raw) {
            velo_arena_destroy(arena);
            munmap(mapped, file_size);
            return NULL;
        }
    }

    void *dst_ptrs[VELO_CACHE_SECTIONS] = {
        arena->parent_id,
        arena->name_offset,
        arena->name_len,
        arena->folded_offset,
        arena->folded_len,
        arena->ext_id,
        arena->name_bloom64,
        arena->path_bloom64,
        arena->flags,
        arena->physical_bytes,
        arena->logical_bytes,
        arena->mtime_sec,
        arena->birthtime_sec,
        arena->frecency,
        arena->ino,
        arena->dev,
        arena->git_status,
        arena->tag_mask,
        arena->name_slab.base,
        (hdr.folded_slab_used > 0) ? arena->folded_slab.base : NULL,
        ext_raw
    };

    __block atomic_bool dec_failed = false;
    const VeloCacheSection *sec_arr = hdr.sections;
    void *const *dst_arr = dst_ptrs;

    dispatch_apply(VELO_CACHE_SECTIONS, DISPATCH_APPLY_AUTO, ^(size_t s) {
        const VeloCacheSection *sec = &sec_arr[s];
        uint8_t *dst = (uint8_t *)dst_arr[s];
        if (sec->raw_size == 0 || !dst) return;

        const uint8_t *src = mapped + sec->comp_offset;
        if (sec->flags & VELO_SEC_RAW) {
            memcpy(dst, src, (size_t)sec->raw_size);
        } else {
            size_t decoded = compression_decode_buffer(
                dst, (size_t)sec->raw_size, src, (size_t)sec->comp_size, NULL, COMPRESSION_LZ4
            );
            if (decoded != (size_t)sec->raw_size) {
                atomic_store(&dec_failed, true);
                return;
            }
        }
        if (velo_arena_crc32c(0u, dst, (size_t)sec->raw_size) != sec->crc32c) {
            atomic_store(&dec_failed, true);
        }
    });

    munmap(mapped, file_size);

    if (atomic_load(&dec_failed)) {
        free(ext_raw);
        velo_arena_destroy(arena);
        return NULL;
    }

    /* Restore interned extensions */
    for (uint16_t i = 0; i < arena->ext_count; i++) {
        free(arena->ext_names[i]);
    }
    arena->ext_count = 0;
    if (hdr.ext_count > arena->ext_cap) {
        char **narr = (char **)realloc(arena->ext_names, (size_t)hdr.ext_count * sizeof(char *));
        if (!narr) {
            free(ext_raw);
            velo_arena_destroy(arena);
            return NULL;
        }
        arena->ext_names = narr;
        arena->ext_cap = (uint16_t)hdr.ext_count;
    }

    const uint8_t *ep = ext_raw;
    const uint8_t *ep_end = ext_raw ? (ext_raw + hdr.ext_bytes) : NULL;
    for (uint32_t i = 0; i < hdr.ext_count; i++) {
        if (!ep || ep + sizeof(uint16_t) > ep_end) {
            free(ext_raw);
            velo_arena_destroy(arena);
            return NULL;
        }
        uint16_t elen = 0;
        memcpy(&elen, ep, sizeof(elen));
        ep += sizeof(elen);
        if (ep + elen > ep_end) {
            free(ext_raw);
            velo_arena_destroy(arena);
            return NULL;
        }
        char *s = (char *)malloc((size_t)elen + 1u);
        if (!s) {
            free(ext_raw);
            velo_arena_destroy(arena);
            return NULL;
        }
        if (elen > 0) {
            memcpy(s, ep, elen);
            ep += elen;
        }
        s[elen] = '\0';
        arena->ext_names[arena->ext_count++] = s;
    }

    free(ext_raw);
    arena->count = hdr.count;

    if (out_fsevents_id) {
        *out_fsevents_id = hdr.fsevents_id;
    }
    return arena;
}
