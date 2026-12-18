#include "velo_internal.h"

#include <copyfile.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <libproc.h>
#include <limits.h>
#include <pwd.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/clonefile.h>
#include <sys/proc_info.h>
#include <sys/stat.h>
#include <unistd.h>

/* =========================================================================
 * Self-Contained Compact BLAKE3 Helper (Standalone-Safe Verification)
 * ========================================================================= */

#define VELO_B3_OUT_LEN   32u
#define VELO_B3_BLOCK_LEN 64u
#define VELO_B3_CHUNK_LEN 1024u

enum {
    B3_CHUNK_START         = 1u << 0,
    B3_CHUNK_END           = 1u << 1,
    B3_PARENT              = 1u << 2,
    B3_ROOT                = 1u << 3
};

static const uint32_t k_b3_iv[8] = {
    0x6A09E667u, 0xBB67AE85u, 0x3C6EF372u, 0xA54FF53Au,
    0x510E527Fu, 0x9B05688Cu, 0x1F83D9ABu, 0x5BE0CD19u
};

static const uint8_t k_b3_perm[16] = {
    2, 6, 3, 10, 7, 0, 4, 13, 1, 11, 12, 5, 9, 14, 15, 8
};

static inline uint32_t b3_rotr32(uint32_t x, uint32_t n) {
    return (x >> n) | (x << (32u - n));
}

static inline void b3_g(uint32_t state[16], size_t a, size_t b, size_t c, size_t d, uint32_t mx, uint32_t my) {
    state[a] = state[a] + state[b] + mx;
    state[d] = b3_rotr32(state[d] ^ state[a], 16u);
    state[c] = state[c] + state[d];
    state[b] = b3_rotr32(state[b] ^ state[c], 12u);
    state[a] = state[a] + state[b] + my;
    state[d] = b3_rotr32(state[d] ^ state[a], 8u);
    state[c] = state[c] + state[d];
    state[b] = b3_rotr32(state[b] ^ state[c], 7u);
}

static void b3_compress(
    const uint32_t cv[8],
    const uint8_t block[VELO_B3_BLOCK_LEN],
    uint8_t block_len,
    uint64_t counter,
    uint8_t flags,
    uint32_t out[16]
) {
    uint32_t m[16];
    for (size_t i = 0; i < 16u; i++) {
        memcpy(&m[i], block + i * 4u, 4u);
    }

    uint32_t state[16] = {
        cv[0], cv[1], cv[2], cv[3],
        cv[4], cv[5], cv[6], cv[7],
        k_b3_iv[0], k_b3_iv[1], k_b3_iv[2], k_b3_iv[3],
        (uint32_t)counter, (uint32_t)(counter >> 32), (uint32_t)block_len, (uint32_t)flags
    };

    for (int round = 0; round < 7; round++) {
        b3_g(state, 0, 4,  8, 12, m[0],  m[1]);
        b3_g(state, 1, 5,  9, 13, m[2],  m[3]);
        b3_g(state, 2, 6, 10, 14, m[4],  m[5]);
        b3_g(state, 3, 7, 11, 15, m[6],  m[7]);
        b3_g(state, 0, 5, 10, 15, m[8],  m[9]);
        b3_g(state, 1, 6, 11, 12, m[10], m[11]);
        b3_g(state, 2, 7,  8, 13, m[12], m[13]);
        b3_g(state, 3, 4,  9, 14, m[14], m[15]);

        uint32_t permuted[16];
        for (size_t i = 0; i < 16u; i++) {
            permuted[i] = m[k_b3_perm[i]];
        }
        memcpy(m, permuted, sizeof(m));
    }

    for (size_t i = 0; i < 8u; i++) {
        out[i] = state[i] ^ state[i + 8u];
        out[i + 8u] = state[i + 8u] ^ cv[i];
    }
}

typedef struct {
    uint32_t cv[8];
    uint64_t chunk_counter;
    uint8_t  buf[VELO_B3_BLOCK_LEN];
    uint8_t  buf_len;
    uint8_t  blocks_compressed;
} VeloB3ChunkState;

static void b3_chunk_init(VeloB3ChunkState *cs, uint64_t chunk_counter) {
    memcpy(cs->cv, k_b3_iv, sizeof(k_b3_iv));
    cs->chunk_counter = chunk_counter;
    memset(cs->buf, 0, sizeof(cs->buf));
    cs->buf_len = 0;
    cs->blocks_compressed = 0;
}

static void b3_chunk_update(VeloB3ChunkState *cs, const uint8_t *in, size_t len) {
    while (len > 0) {
        if (cs->buf_len == VELO_B3_BLOCK_LEN) {
            uint32_t out16[16];
            uint8_t f = (cs->blocks_compressed == 0) ? B3_CHUNK_START : 0u;
            b3_compress(cs->cv, cs->buf, VELO_B3_BLOCK_LEN, cs->chunk_counter, f, out16);
            memcpy(cs->cv, out16, 32u);
            cs->blocks_compressed++;
            memset(cs->buf, 0, sizeof(cs->buf));
            cs->buf_len = 0;
        }
        size_t take = VELO_B3_BLOCK_LEN - cs->buf_len;
        if (take > len) take = len;
        memcpy(cs->buf + cs->buf_len, in, take);
        cs->buf_len += (uint8_t)take;
        in += take;
        len -= take;
    }
}

static void b3_chunk_finalize(VeloB3ChunkState *cs, bool is_root, uint8_t out_cv[32]) {
    uint8_t f = B3_CHUNK_END | (cs->blocks_compressed == 0 ? B3_CHUNK_START : 0u) | (is_root ? B3_ROOT : 0u);
    uint32_t out16[16];
    b3_compress(cs->cv, cs->buf, cs->buf_len, cs->chunk_counter, f, out16);
    memcpy(out_cv, out16, 32u);
}

static void b3_parent_cv(const uint8_t left[32], const uint8_t right[32], bool is_root, uint8_t out_cv[32]) {
    uint8_t block[VELO_B3_BLOCK_LEN];
    memcpy(block, left, 32u);
    memcpy(block + 32u, right, 32u);
    uint32_t out16[16];
    b3_compress(k_b3_iv, block, VELO_B3_BLOCK_LEN, 0ULL, (uint8_t)(B3_PARENT | (is_root ? B3_ROOT : 0u)), out16);
    memcpy(out_cv, out16, 32u);
}

static int velo_io_blake3_file(const char *path, uint8_t out_hash[32]) {
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd < 0) return -1;

    uint8_t cv_stack[54][32];
    size_t stack_len = 0;
    VeloB3ChunkState cs;
    b3_chunk_init(&cs, 0ULL);

    uint8_t io_buf[16384];
    size_t chunk_bytes = 0;
    uint64_t total_chunks = 0;

    for (;;) {
        ssize_t n = read(fd, io_buf, sizeof(io_buf));
        if (n < 0) {
            if (errno == EINTR) continue;
            close(fd);
            return -1;
        }
        if (n == 0) break;

        size_t off = 0;
        while (off < (size_t)n) {
            if (chunk_bytes == VELO_B3_CHUNK_LEN) {
                uint8_t chunk_cv[32];
                b3_chunk_finalize(&cs, false, chunk_cv);
                uint64_t idx = total_chunks + 1ULL;
                while ((idx & 1ULL) == 0ULL && stack_len > 0) {
                    b3_parent_cv(cv_stack[stack_len - 1u], chunk_cv, false, chunk_cv);
                    stack_len--;
                    idx >>= 1;
                }
                memcpy(cv_stack[stack_len++], chunk_cv, 32u);
                total_chunks++;
                b3_chunk_init(&cs, total_chunks);
                chunk_bytes = 0;
            }
            size_t want = VELO_B3_CHUNK_LEN - chunk_bytes;
            size_t avail = (size_t)n - off;
            if (want > avail) want = avail;
            b3_chunk_update(&cs, io_buf + off, want);
            chunk_bytes += want;
            off += want;
        }
    }
    close(fd);

    if (stack_len == 0) {
        b3_chunk_finalize(&cs, true, out_hash);
    } else {
        uint8_t acc[32];
        b3_chunk_finalize(&cs, false, acc);
        while (stack_len > 1u) {
            b3_parent_cv(cv_stack[stack_len - 1u], acc, false, acc);
            stack_len--;
        }
        b3_parent_cv(cv_stack[0], acc, true, out_hash);
    }
    return 0;
}

/* =========================================================================
 * Filesystem Utility Helpers (mkdir -p, recursive delete, unique suffix)
 * ========================================================================= */

static int velo_ensure_parent_dirs(const char *path) {
    char tmp[PATH_MAX];
    size_t len = strlen(path);
    if (len == 0 || len >= sizeof(tmp)) return -1;
    memcpy(tmp, path, len + 1u);

    for (char *p = tmp + 1; *p; p++) {
        if (*p == '/') {
            *p = '\0';
            if (mkdir(tmp, 0755) != 0 && errno != EEXIST) {
                return -1;
            }
            *p = '/';
        }
    }
    return 0;
}

static int velo_remove_recursive(const char *path) {
    struct stat st;
    if (lstat(path, &st) != 0) {
        return (errno == ENOENT) ? 0 : -1;
    }
    if (!S_ISDIR(st.st_mode)) {
        return unlink(path);
    }

    DIR *d = opendir(path);
    if (!d) return -1;

    struct dirent *de;
    int rc = 0;
    while ((de = readdir(d)) != NULL) {
        if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) continue;
        char child[PATH_MAX];
        if (snprintf(child, sizeof(child), "%s/%s", path, de->d_name) >= (int)sizeof(child)) {
            rc = -1;
            break;
        }
        if (velo_remove_recursive(child) != 0) {
            rc = -1;
            break;
        }
    }
    closedir(d);
    if (rc == 0) {
        rc = rmdir(path);
    }
    return rc;
}

static void velo_split_stem_ext(const char *name, char *stem, size_t stem_cap, char *ext, size_t ext_cap) {
    const char *dot = strrchr(name, '.');
    if (!dot || dot == name) {
        snprintf(stem, stem_cap, "%s", name);
        if (ext_cap > 0) ext[0] = '\0';
    } else {
        size_t slen = (size_t)(dot - name);
        if (slen >= stem_cap) slen = stem_cap - 1u;
        memcpy(stem, name, slen);
        stem[slen] = '\0';
        snprintf(ext, ext_cap, "%s", dot);
    }
}

static void velo_make_unique_path(const char *desired, char *out, size_t out_cap) {
    struct stat st;
    if (lstat(desired, &st) != 0 && errno == ENOENT) {
        snprintf(out, out_cap, "%s", desired);
        return;
    }

    const char *slash = strrchr(desired, '/');
    char dir[PATH_MAX];
    const char *base = desired;
    if (slash) {
        size_t dlen = (size_t)(slash - desired);
        if (dlen == 0) {
            snprintf(dir, sizeof(dir), "/");
        } else {
            if (dlen >= sizeof(dir)) dlen = sizeof(dir) - 1u;
            memcpy(dir, desired, dlen);
            dir[dlen] = '\0';
        }
        base = slash + 1;
    } else {
        snprintf(dir, sizeof(dir), ".");
    }

    char stem[NAME_MAX + 1];
    char ext[NAME_MAX + 1];
    velo_split_stem_ext(base, stem, sizeof(stem), ext, sizeof(ext));

    for (unsigned int idx = 2u; idx < 100000u; idx++) {
        if (strcmp(dir, "/") == 0) {
            snprintf(out, out_cap, "/%s (%u)%s", stem, idx, ext);
        } else {
            snprintf(out, out_cap, "%s/%s (%u)%s", dir, stem, idx, ext);
        }
        if (lstat(out, &st) != 0 && errno == ENOENT) {
            return;
        }
    }
    snprintf(out, out_cap, "%s.%d", desired, (int)getpid());
}

/* =========================================================================
 * fsync-Backed JSONL Undo / Redo Ledger
 * ========================================================================= */

typedef struct {
    uint64_t id;
    char     op[32];
    char     src[PATH_MAX];
    char     dst[PATH_MAX];
    char     backup[PATH_MAX];
    bool     undone;
} VeloLedgerEntry;

static void velo_json_escape(const char *in, char *out, size_t out_cap) {
    size_t w = 0;
    for (size_t i = 0; in && in[i] != '\0' && w + 2u < out_cap; i++) {
        unsigned char c = (unsigned char)in[i];
        if (c == '"' || c == '\\') {
            if (w + 2u >= out_cap) break;
            out[w++] = '\\';
            out[w++] = (char)c;
        } else if (c == '\n') {
            if (w + 2u >= out_cap) break;
            out[w++] = '\\';
            out[w++] = 'n';
        } else if (c == '\r') {
            if (w + 2u >= out_cap) break;
            out[w++] = '\\';
            out[w++] = 'r';
        } else if (c == '\t') {
            if (w + 2u >= out_cap) break;
            out[w++] = '\\';
            out[w++] = 't';
        } else {
            out[w++] = (char)c;
        }
    }
    if (out_cap > 0) out[w] = '\0';
}

static bool velo_json_extract_str(const char *line, const char *key, char *out, size_t out_cap) {
    if (out_cap > 0) out[0] = '\0';
    char needle[64];
    snprintf(needle, sizeof(needle), "\"%s\":\"", key);
    const char *p = strstr(line, needle);
    if (!p) return false;
    p += strlen(needle);

    size_t w = 0;
    while (*p != '\0' && *p != '"' && w + 1u < out_cap) {
        if (*p == '\\' && p[1] != '\0') {
            p++;
            switch (*p) {
                case 'n': out[w++] = '\n'; break;
                case 'r': out[w++] = '\r'; break;
                case 't': out[w++] = '\t'; break;
                default:  out[w++] = *p; break;
            }
            p++;
        } else {
            out[w++] = *p++;
        }
    }
    out[w] = '\0';
    return true;
}

static bool velo_json_extract_u64(const char *line, const char *key, uint64_t *out_val) {
    char needle[64];
    snprintf(needle, sizeof(needle), "\"%s\":", key);
    const char *p = strstr(line, needle);
    if (!p) return false;
    p += strlen(needle);
    *out_val = strtoull(p, NULL, 10);
    return true;
}

static bool velo_json_extract_bool(const char *line, const char *key, bool *out_val) {
    char needle[64];
    snprintf(needle, sizeof(needle), "\"%s\":", key);
    const char *p = strstr(line, needle);
    if (!p) return false;
    p += strlen(needle);
    *out_val = (strncmp(p, "true", 4) == 0);
    return true;
}

static int velo_ledger_load(const char *ledger_path, VeloLedgerEntry **out_entries, size_t *out_count) {
    *out_entries = NULL;
    *out_count = 0;
    FILE *fp = fopen(ledger_path, "r");
    if (!fp) {
        return (errno == ENOENT) ? 0 : -1;
    }

    VeloLedgerEntry *arr = NULL;
    size_t count = 0;
    size_t cap = 0;
    char line[PATH_MAX * 4];

    while (fgets(line, sizeof(line), fp) != NULL) {
        if (line[0] != '{') continue;
        if (count >= cap) {
            size_t new_cap = cap ? cap * 2u : 32u;
            VeloLedgerEntry *na = (VeloLedgerEntry *)realloc(arr, new_cap * sizeof(VeloLedgerEntry));
            if (!na) {
                free(arr);
                fclose(fp);
                return -1;
            }
            arr = na;
            cap = new_cap;
        }
        VeloLedgerEntry *e = &arr[count];
        memset(e, 0, sizeof(*e));
        velo_json_extract_u64(line, "id", &e->id);
        velo_json_extract_str(line, "op", e->op, sizeof(e->op));
        velo_json_extract_str(line, "src", e->src, sizeof(e->src));
        velo_json_extract_str(line, "dst", e->dst, sizeof(e->dst));
        velo_json_extract_str(line, "backup", e->backup, sizeof(e->backup));
        velo_json_extract_bool(line, "undone", &e->undone);
        count++;
    }

    fclose(fp);
    *out_entries = arr;
    *out_count = count;
    return 0;
}

static int velo_ledger_rewrite(const char *ledger_path, const VeloLedgerEntry *entries, size_t count) {
    if (velo_ensure_parent_dirs(ledger_path) != 0) return -1;

    char tmp_path[PATH_MAX];
    if (snprintf(tmp_path, sizeof(tmp_path), "%s.tmp.%d", ledger_path, (int)getpid()) >= (int)sizeof(tmp_path)) {
        return -1;
    }

    int fd = open(tmp_path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0) return -1;

    FILE *fp = fdopen(fd, "w");
    if (!fp) {
        close(fd);
        unlink(tmp_path);
        return -1;
    }

    char esc_src[PATH_MAX * 2];
    char esc_dst[PATH_MAX * 2];
    char esc_bak[PATH_MAX * 2];
    for (size_t i = 0; i < count; i++) {
        velo_json_escape(entries[i].src, esc_src, sizeof(esc_src));
        velo_json_escape(entries[i].dst, esc_dst, sizeof(esc_dst));
        velo_json_escape(entries[i].backup, esc_bak, sizeof(esc_bak));
        fprintf(
            fp,
            "{\"id\":%llu,\"op\":\"%s\",\"src\":\"%s\",\"dst\":\"%s\",\"backup\":\"%s\",\"undone\":%s}\n",
            (unsigned long long)entries[i].id,
            entries[i].op,
            esc_src,
            esc_dst,
            esc_bak,
            entries[i].undone ? "true" : "false"
        );
    }

    fflush(fp);
    fsync(fileno(fp));
    fclose(fp);

    if (rename(tmp_path, ledger_path) != 0) {
        unlink(tmp_path);
        return -1;
    }
    return 0;
}

static int velo_ledger_append(
    const char *ledger_path,
    const char *op,
    const char *src,
    const char *dst,
    const char *backup
) {
    if (!ledger_path || !*ledger_path) return 0;

    VeloLedgerEntry *entries = NULL;
    size_t count = 0;
    if (velo_ledger_load(ledger_path, &entries, &count) != 0) {
        return -1;
    }

    /* Discard any trailing undone entries on new forward action */
    while (count > 0 && entries[count - 1u].undone) {
        count--;
    }

    uint64_t next_id = (count > 0) ? (entries[count - 1u].id + 1ULL) : 1ULL;
    VeloLedgerEntry *na = (VeloLedgerEntry *)realloc(entries, (count + 1u) * sizeof(VeloLedgerEntry));
    if (!na) {
        free(entries);
        return -1;
    }
    entries = na;

    VeloLedgerEntry *e = &entries[count++];
    memset(e, 0, sizeof(*e));
    e->id = next_id;
    snprintf(e->op, sizeof(e->op), "%s", op ? op : "");
    snprintf(e->src, sizeof(e->src), "%s", src ? src : "");
    snprintf(e->dst, sizeof(e->dst), "%s", dst ? dst : "");
    snprintf(e->backup, sizeof(e->backup), "%s", backup ? backup : "");
    e->undone = false;

    int rc = velo_ledger_rewrite(ledger_path, entries, count);
    free(entries);
    return rc;
}

/* =========================================================================
 * 1. Transactional APFS CoW Clone / Copyfile + BLAKE3 Verification
 * ========================================================================= */

typedef struct {
    VeloIOProgressCallback cb;
    void                  *cb_ctx;
    uint64_t               bytes_total;
    bool                   cancelled;
} VeloCopyCtx;

static int velo_copyfile_progress_cb(
    int what,
    int stage,
    copyfile_state_t state,
    const char *src,
    const char *dst,
    void *ctx
) {
    (void)src;
    (void)dst;
    VeloCopyCtx *c = (VeloCopyCtx *)ctx;
    if (!c || !c->cb) return COPYFILE_CONTINUE;

    if (what == COPYFILE_COPY_DATA && stage == COPYFILE_PROGRESS) {
        off_t copied = 0;
        copyfile_state_get(state, COPYFILE_STATE_COPIED, &copied);
        VeloIOProgress p = {
            .bytes_done = (copied > 0) ? (uint64_t)copied : 0ULL,
            .bytes_total = c->bytes_total,
            .items_done = 0u,
            .items_total = 1u,
            .used_apfs_clone = false,
            .cancelled = false
        };
        if (!c->cb(c->cb_ctx, &p)) {
            c->cancelled = true;
            return COPYFILE_QUIT;
        }
    }
    return COPYFILE_CONTINUE;
}

int velo_io_clone_or_copy(
    const char *src_path,
    const char *dst_path,
    bool verify_blake3,
    bool record_undo,
    const char *ledger_path,
    VeloIOProgressCallback cb,
    void *cb_ctx,
    bool *out_used_clone
) {
    if (out_used_clone) *out_used_clone = false;
    if (!src_path || !*src_path || !dst_path || !*dst_path) {
        errno = EINVAL;
        return -1;
    }

    struct stat src_st;
    if (lstat(src_path, &src_st) != 0) {
        return -1;
    }
    uint64_t total_bytes = (src_st.st_size > 0) ? (uint64_t)src_st.st_size : 0ULL;

    bool used_clone = false;
    if (clonefile(src_path, dst_path, 0) == 0) {
        used_clone = true;
    } else {
        int err = errno;
        if (err != EXDEV && err != ENOTSUP && err != EINVAL) {
            return -1;
        }

        copyfile_state_t state = copyfile_state_alloc();
        if (!state) {
            errno = ENOMEM;
            return -1;
        }

        VeloCopyCtx cctx = {
            .cb = cb,
            .cb_ctx = cb_ctx,
            .bytes_total = total_bytes,
            .cancelled = false
        };
        if (cb) {
            copyfile_state_set(state, COPYFILE_STATE_STATUS_CB, (void *)(uintptr_t)velo_copyfile_progress_cb);
            copyfile_state_set(state, COPYFILE_STATE_STATUS_CTX, &cctx);
        }

        copyfile_flags_t cflags = COPYFILE_ALL | COPYFILE_EXCL;
        if (S_ISDIR(src_st.st_mode)) {
            cflags |= COPYFILE_RECURSIVE;
        }

        int rc = copyfile(src_path, dst_path, state, cflags);
        int saved_err = errno;
        copyfile_state_free(state);

        if (rc != 0) {
            if (cctx.cancelled) errno = ECANCELED;
            else errno = saved_err;
            return -1;
        }
    }

    if (verify_blake3 && S_ISREG(src_st.st_mode)) {
        uint8_t h_src[32], h_dst[32];
        if (velo_io_blake3_file(src_path, h_src) != 0 ||
            velo_io_blake3_file(dst_path, h_dst) != 0 ||
            memcmp(h_src, h_dst, 32u) != 0) {
            (void)velo_remove_recursive(dst_path);
            errno = EIO;
            return -1;
        }
    }

    if (out_used_clone) *out_used_clone = used_clone;

    if (cb) {
        VeloIOProgress done_p = {
            .bytes_done = total_bytes,
            .bytes_total = total_bytes,
            .items_done = 1u,
            .items_total = 1u,
            .used_apfs_clone = used_clone,
            .cancelled = false
        };
        (void)cb(cb_ctx, &done_p);
    }

    if (record_undo && ledger_path) {
        if (velo_ledger_append(ledger_path, used_clone ? "clone" : "copy", src_path, dst_path, "") != 0) {
            return -1;
        }
    }
    return 0;
}

/* =========================================================================
 * 2. Exclusive Move, Atomic Swap & Safe Trash
 * ========================================================================= */

static int velo_move_excl_internal(const char *src_path, const char *dst_path) {
    if (renamex_np(src_path, dst_path, RENAME_EXCL) == 0) {
        return 0;
    }
    if (errno != EXDEV) {
        return -1;
    }
    bool used_clone = false;
    if (velo_io_clone_or_copy(src_path, dst_path, true, false, NULL, NULL, NULL, &used_clone) != 0) {
        return -1;
    }
    if (velo_remove_recursive(src_path) != 0) {
        return -1;
    }
    return 0;
}

int velo_io_move_excl(const char *src_path, const char *dst_path, bool record_undo, const char *ledger_path) {
    if (!src_path || !*src_path || !dst_path || !*dst_path) {
        errno = EINVAL;
        return -1;
    }
    if (velo_move_excl_internal(src_path, dst_path) != 0) {
        return -1;
    }
    if (record_undo && ledger_path) {
        if (velo_ledger_append(ledger_path, "move", src_path, dst_path, "") != 0) {
            return -1;
        }
    }
    return 0;
}

int velo_io_swap_atomic(const char *path_a, const char *path_b, bool record_undo, const char *ledger_path) {
    if (!path_a || !*path_a || !path_b || !*path_b) {
        errno = EINVAL;
        return -1;
    }
    if (renamex_np(path_a, path_b, RENAME_SWAP) != 0) {
        return -1;
    }
    if (record_undo && ledger_path) {
        if (velo_ledger_append(ledger_path, "swap", path_a, path_b, "") != 0) {
            return -1;
        }
    }
    return 0;
}

static int velo_get_trash_dir(char *out_dir, size_t cap) {
    const char *home = getenv("HOME");
    struct passwd pwd;
    struct passwd *res = NULL;
    char buf[4096];
    if (!home || !*home) {
        if (getpwuid_r(getuid(), &pwd, buf, sizeof(buf), &res) == 0 && res && res->pw_dir) {
            home = res->pw_dir;
        }
    }
    if (!home || !*home) return -1;

    if (snprintf(out_dir, cap, "%s/.Trash", home) >= (int)cap) return -1;
    if (mkdir(out_dir, 0700) != 0 && errno != EEXIST) return -1;
    return 0;
}

int velo_io_trash(
    const char *path,
    bool record_undo,
    const char *ledger_path,
    char *out_trash_path,
    size_t trash_cap
) {
    if (!path || !*path) {
        errno = EINVAL;
        return -1;
    }

    char clean_src[PATH_MAX];
    snprintf(clean_src, sizeof(clean_src), "%s", path);
    size_t slen = strlen(clean_src);
    while (slen > 1u && clean_src[slen - 1u] == '/') clean_src[--slen] = '\0';

    struct stat src_st;
    if (lstat(clean_src, &src_st) != 0) return -1;

    char trash_dir[PATH_MAX];
    if (velo_get_trash_dir(trash_dir, sizeof(trash_dir)) != 0) return -1;

    const char *slash = strrchr(clean_src, '/');
    const char *base = slash ? (slash + 1) : clean_src;

    char stem[NAME_MAX + 1];
    char ext[NAME_MAX + 1];
    velo_split_stem_ext(base, stem, sizeof(stem), ext, sizeof(ext));

    char candidate[PATH_MAX];
    bool moved = false;

    for (unsigned int attempt = 1u; attempt < 10000u; attempt++) {
        int n;
        if (attempt == 1u) {
            n = snprintf(candidate, sizeof(candidate), "%s/%s", trash_dir, base);
        } else {
            n = snprintf(candidate, sizeof(candidate), "%s/%s (%u)%s", trash_dir, stem, attempt, ext);
        }
        if (n < 0 || (size_t)n >= sizeof(candidate)) {
            errno = ENAMETOOLONG;
            return -1;
        }

        if (renamex_np(clean_src, candidate, RENAME_EXCL) == 0) {
            moved = true;
            break;
        }
        if (errno == EEXIST) {
            continue;
        }
        if (errno == EXDEV) {
            struct stat tst;
            if (lstat(candidate, &tst) == 0) continue;
            bool used_clone = false;
            if (velo_io_clone_or_copy(clean_src, candidate, true, false, NULL, NULL, NULL, &used_clone) != 0) {
                return -1;
            }
            if (velo_remove_recursive(clean_src) != 0) {
                return -1;
            }
            moved = true;
            break;
        }
        return -1;
    }

    if (!moved) {
        errno = EEXIST;
        return -1;
    }

    if (out_trash_path && trash_cap > 0) {
        snprintf(out_trash_path, trash_cap, "%s", candidate);
    }

    if (record_undo && ledger_path) {
        if (velo_ledger_append(ledger_path, "trash", clean_src, candidate, "") != 0) {
            return -1;
        }
    }
    return 0;
}

/* =========================================================================
 * 3. Conflict Matrix Analyzer & Resolver
 * ========================================================================= */

static int velo_matrix_push(
    VeloConflictMatrix *m,
    size_t *cap,
    const char *rel_path,
    const char *src_path,
    const char *dst_path,
    uint64_t src_size,
    uint64_t dst_size,
    int64_t src_mtime,
    int64_t dst_mtime,
    VeloConflictKind kind,
    VeloConflictResolution res
) {
    if (m->count >= *cap) {
        size_t new_cap = (*cap) ? (*cap) * 2u : 32u;
        VeloConflictEntry *ne = (VeloConflictEntry *)realloc(m->entries, new_cap * sizeof(VeloConflictEntry));
        if (!ne) return -1;
        m->entries = ne;
        *cap = new_cap;
    }
    VeloConflictEntry *e = &m->entries[m->count++];
    e->rel_path = strdup(rel_path);
    e->src_path = strdup(src_path);
    e->dst_path = strdup(dst_path);
    e->src_size = src_size;
    e->dst_size = dst_size;
    e->src_mtime = src_mtime;
    e->dst_mtime = dst_mtime;
    e->kind = kind;
    e->resolution = res;
    if (!e->rel_path || !e->src_path || !e->dst_path) return -1;
    return 0;
}

static bool velo_files_identical(const char *a, const char *b) {
    uint8_t ha[32], hb[32];
    if (velo_io_blake3_file(a, ha) != 0) return false;
    if (velo_io_blake3_file(b, hb) != 0) return false;
    return memcmp(ha, hb, 32u) == 0;
}

static int velo_analyze_walk(
    const char *src_root,
    const char *dst_root,
    const char *rel_prefix,
    VeloConflictMatrix *matrix,
    size_t *cap
) {
    char cur_src_dir[PATH_MAX];
    if (rel_prefix[0] == '\0') {
        snprintf(cur_src_dir, sizeof(cur_src_dir), "%s", src_root);
    } else {
        snprintf(cur_src_dir, sizeof(cur_src_dir), "%s/%s", src_root, rel_prefix);
    }

    DIR *d = opendir(cur_src_dir);
    if (!d) return -1;

    struct dirent *de;
    int rc = 0;
    while ((de = readdir(d)) != NULL) {
        if (strcmp(de->d_name, ".") == 0 || strcmp(de->d_name, "..") == 0) continue;

        char rel[PATH_MAX];
        char src_path[PATH_MAX];
        char dst_path[PATH_MAX];
        if (rel_prefix[0] == '\0') {
            snprintf(rel, sizeof(rel), "%s", de->d_name);
        } else {
            snprintf(rel, sizeof(rel), "%s/%s", rel_prefix, de->d_name);
        }
        snprintf(src_path, sizeof(src_path), "%s/%s", src_root, rel);
        snprintf(dst_path, sizeof(dst_path), "%s/%s", dst_root, rel);

        struct stat src_st;
        if (lstat(src_path, &src_st) != 0) continue;

        struct stat dst_st;
        if (lstat(dst_path, &dst_st) != 0) {
            if (errno == ENOENT) {
                if (velo_matrix_push(
                        matrix, cap, rel, src_path, dst_path,
                        (uint64_t)(src_st.st_size > 0 ? src_st.st_size : 0),
                        0ULL,
                        (int64_t)src_st.st_mtimespec.tv_sec,
                        0LL,
                        VELO_CONFLICT_UNIQUE,
                        VELO_RESOLVE_OVERWRITE) != 0) {
                    rc = -1;
                    break;
                }
            }
            continue;
        }

        if ((src_st.st_mode & S_IFMT) != (dst_st.st_mode & S_IFMT)) {
            if (velo_matrix_push(
                    matrix, cap, rel, src_path, dst_path,
                    (uint64_t)(src_st.st_size > 0 ? src_st.st_size : 0),
                    (uint64_t)(dst_st.st_size > 0 ? dst_st.st_size : 0),
                    (int64_t)src_st.st_mtimespec.tv_sec,
                    (int64_t)dst_st.st_mtimespec.tv_sec,
                    VELO_CONFLICT_TYPE_MISMATCH,
                    VELO_RESOLVE_SKIP) != 0) {
                rc = -1;
                break;
            }
            continue;
        }

        if (S_ISDIR(src_st.st_mode)) {
            if (velo_analyze_walk(src_root, dst_root, rel, matrix, cap) != 0) {
                rc = -1;
                break;
            }
            continue;
        }

        uint64_t s_sz = (uint64_t)(src_st.st_size > 0 ? src_st.st_size : 0);
        uint64_t d_sz = (uint64_t)(dst_st.st_size > 0 ? dst_st.st_size : 0);
        int64_t s_mt = (int64_t)src_st.st_mtimespec.tv_sec;
        int64_t d_mt = (int64_t)dst_st.st_mtimespec.tv_sec;

        VeloConflictKind kind;
        VeloConflictResolution def_res;

        if (S_ISREG(src_st.st_mode) && s_sz == d_sz && velo_files_identical(src_path, dst_path)) {
            kind = VELO_CONFLICT_IDENTICAL;
            def_res = VELO_RESOLVE_SKIP;
        } else if (s_mt > d_mt) {
            kind = VELO_CONFLICT_NEWER;
            def_res = VELO_RESOLVE_KEEP_NEWER;
        } else {
            kind = VELO_CONFLICT_OLDER;
            def_res = VELO_RESOLVE_KEEP_NEWER;
        }

        if (velo_matrix_push(matrix, cap, rel, src_path, dst_path, s_sz, d_sz, s_mt, d_mt, kind, def_res) != 0) {
            rc = -1;
            break;
        }
    }

    closedir(d);
    return rc;
}

int velo_io_analyze_conflicts(const char *src_dir, const char *dst_dir, VeloConflictMatrix *out_matrix) {
    if (!out_matrix) return -1;
    memset(out_matrix, 0, sizeof(*out_matrix));
    if (!src_dir || !*src_dir || !dst_dir || !*dst_dir) {
        errno = EINVAL;
        return -1;
    }

    size_t cap = 0;
    if (velo_analyze_walk(src_dir, dst_dir, "", out_matrix, &cap) != 0) {
        velo_io_conflict_matrix_free(out_matrix);
        return -1;
    }
    return 0;
}

void velo_io_conflict_matrix_free(VeloConflictMatrix *matrix) {
    if (!matrix) return;
    for (size_t i = 0; i < matrix->count; i++) {
        free(matrix->entries[i].rel_path);
        free(matrix->entries[i].src_path);
        free(matrix->entries[i].dst_path);
    }
    free(matrix->entries);
    memset(matrix, 0, sizeof(*matrix));
}

int velo_io_apply_conflicts(const VeloConflictMatrix *matrix, bool is_move, const char *ledger_path) {
    if (!matrix) return -1;

    for (size_t i = 0; i < matrix->count; i++) {
        const VeloConflictEntry *e = &matrix->entries[i];
        VeloConflictResolution res = e->resolution;

        if (res == VELO_RESOLVE_SKIP) {
            continue;
        }

        if (res == VELO_RESOLVE_KEEP_NEWER) {
            if (e->kind != VELO_CONFLICT_UNIQUE && e->kind != VELO_CONFLICT_NEWER) {
                continue;
            }
        }

        if (velo_ensure_parent_dirs(e->dst_path) != 0) {
            return -1;
        }

        if (res == VELO_RESOLVE_RENAME_BOTH) {
            char unique_dst[PATH_MAX];
            velo_make_unique_path(e->dst_path, unique_dst, sizeof(unique_dst));
            if (is_move) {
                if (velo_io_move_excl(e->src_path, unique_dst, ledger_path != NULL, ledger_path) != 0) return -1;
            } else {
                bool used_clone = false;
                if (velo_io_clone_or_copy(e->src_path, unique_dst, false, ledger_path != NULL, ledger_path, NULL, NULL, &used_clone) != 0) {
                    return -1;
                }
            }
            continue;
        }

        if (res == VELO_RESOLVE_CLONE_BACKUP && e->kind != VELO_CONFLICT_UNIQUE) {
            char desired_bak[PATH_MAX];
            char unique_bak[PATH_MAX];
            if (snprintf(desired_bak, sizeof(desired_bak), "%s.bak", e->dst_path) >= (int)sizeof(desired_bak)) {
                errno = ENAMETOOLONG;
                return -1;
            }
            velo_make_unique_path(desired_bak, unique_bak, sizeof(unique_bak));
            bool bak_clone = false;
            if (velo_io_clone_or_copy(e->dst_path, unique_bak, false, ledger_path != NULL, ledger_path, NULL, NULL, &bak_clone) != 0) {
                return -1;
            }
        }

        /* Overwrite / Keep-Newer / Post-Backup replacement */
        if (e->kind != VELO_CONFLICT_UNIQUE) {
            if (velo_remove_recursive(e->dst_path) != 0) return -1;
        }

        if (is_move) {
            if (velo_io_move_excl(e->src_path, e->dst_path, ledger_path != NULL, ledger_path) != 0) return -1;
        } else {
            bool used_clone = false;
            if (velo_io_clone_or_copy(e->src_path, e->dst_path, false, ledger_path != NULL, ledger_path, NULL, NULL, &used_clone) != 0) {
                return -1;
            }
        }
    }

    return 0;
}

/* =========================================================================
 * 4. Undo & Redo Operations
 * ========================================================================= */

int velo_io_undo_last(const char *ledger_path, char *out_summary, size_t summary_cap) {
    if (out_summary && summary_cap > 0) out_summary[0] = '\0';
    if (!ledger_path || !*ledger_path) {
        errno = EINVAL;
        return -1;
    }

    VeloLedgerEntry *entries = NULL;
    size_t count = 0;
    if (velo_ledger_load(ledger_path, &entries, &count) != 0) return -1;

    ssize_t target = -1;
    for (ssize_t i = (ssize_t)count - 1; i >= 0; i--) {
        if (!entries[i].undone) {
            target = i;
            break;
        }
    }
    if (target < 0) {
        free(entries);
        errno = ENOENT;
        return -1;
    }

    VeloLedgerEntry *e = &entries[target];
    int rc = 0;
    if (strcmp(e->op, "copy") == 0 || strcmp(e->op, "clone") == 0) {
        rc = velo_remove_recursive(e->dst);
    } else if (strcmp(e->op, "move") == 0 || strcmp(e->op, "trash") == 0) {
        rc = velo_move_excl_internal(e->dst, e->src);
    } else if (strcmp(e->op, "swap") == 0) {
        rc = renamex_np(e->src, e->dst, RENAME_SWAP);
    } else {
        errno = EINVAL;
        rc = -1;
    }

    if (rc == 0) {
        e->undone = true;
        rc = velo_ledger_rewrite(ledger_path, entries, count);
        if (rc == 0 && out_summary && summary_cap > 0) {
            snprintf(out_summary, summary_cap, "Undid %s: %s -> %s", e->op, e->src, e->dst);
        }
    }

    free(entries);
    return rc;
}

int velo_io_redo_last(const char *ledger_path, char *out_summary, size_t summary_cap) {
    if (out_summary && summary_cap > 0) out_summary[0] = '\0';
    if (!ledger_path || !*ledger_path) {
        errno = EINVAL;
        return -1;
    }

    VeloLedgerEntry *entries = NULL;
    size_t count = 0;
    if (velo_ledger_load(ledger_path, &entries, &count) != 0) return -1;

    /* Find first undone entry in trailing undone block */
    ssize_t target = -1;
    for (ssize_t i = (ssize_t)count - 1; i >= 0; i--) {
        if (entries[i].undone) {
            target = i;
        } else {
            break;
        }
    }
    if (target < 0) {
        free(entries);
        errno = ENOENT;
        return -1;
    }

    VeloLedgerEntry *e = &entries[target];
    int rc = 0;
    if (strcmp(e->op, "copy") == 0 || strcmp(e->op, "clone") == 0) {
        bool used_clone = false;
        rc = velo_io_clone_or_copy(e->src, e->dst, false, false, NULL, NULL, NULL, &used_clone);
    } else if (strcmp(e->op, "move") == 0 || strcmp(e->op, "trash") == 0) {
        rc = velo_move_excl_internal(e->src, e->dst);
    } else if (strcmp(e->op, "swap") == 0) {
        rc = renamex_np(e->src, e->dst, RENAME_SWAP);
    } else {
        errno = EINVAL;
        rc = -1;
    }

    if (rc == 0) {
        e->undone = false;
        rc = velo_ledger_rewrite(ledger_path, entries, count);
        if (rc == 0 && out_summary && summary_cap > 0) {
            snprintf(out_summary, summary_cap, "Redid %s: %s -> %s", e->op, e->src, e->dst);
        }
    }

    free(entries);
    return rc;
}

/* =========================================================================
 * 5. Busy PID Lookup via libproc (PROC_PIDLISTFDS + PROC_PIDFDVNODEPATHINFO)
 * ========================================================================= */

static bool velo_path_has_prefix(const char *candidate, const char *prefix) {
    if (!candidate || !*candidate || !prefix || !*prefix) return false;
    size_t plen = strlen(prefix);
    while (plen > 1u && prefix[plen - 1u] == '/') plen--;
    if (plen == 1u && prefix[0] == '/') return candidate[0] == '/';
    if (strncmp(candidate, prefix, plen) != 0) return false;
    return candidate[plen] == '\0' || candidate[plen] == '/';
}

int velo_io_find_busy_pids(const char *mount_or_path, VeloBusyPIDList *out_list) {
    if (!out_list) return -1;
    memset(out_list, 0, sizeof(*out_list));
    if (!mount_or_path || !*mount_or_path) {
        errno = EINVAL;
        return -1;
    }

    char resolved_buf[PATH_MAX];
    const char *resolved = realpath(mount_or_path, resolved_buf);

    int bytes_needed = proc_listpids(PROC_ALL_PIDS, 0u, NULL, 0);
    if (bytes_needed <= 0) return -1;

    int pid_buf_bytes = bytes_needed + (int)(128u * sizeof(pid_t));
    pid_t *pids = (pid_t *)malloc((size_t)pid_buf_bytes);
    if (!pids) {
        errno = ENOMEM;
        return -1;
    }

    int actual_bytes = proc_listpids(PROC_ALL_PIDS, 0u, pids, pid_buf_bytes);
    if (actual_bytes <= 0) {
        free(pids);
        return -1;
    }

    size_t num_pids = (size_t)actual_bytes / sizeof(pid_t);
    size_t cap = 0;

    for (size_t i = 0; i < num_pids; i++) {
        pid_t pid = pids[i];
        if (pid <= 0) continue;

        int fd_bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0ULL, NULL, 0);
        if (fd_bytes <= 0) continue;

        int fd_buf_size = fd_bytes + (int)(32u * sizeof(struct proc_fdinfo));
        struct proc_fdinfo *fds = (struct proc_fdinfo *)malloc((size_t)fd_buf_size);
        if (!fds) continue;

        int fd_actual = proc_pidinfo(pid, PROC_PIDLISTFDS, 0ULL, fds, fd_buf_size);
        if (fd_actual > 0) {
            size_t n_fds = (size_t)fd_actual / sizeof(struct proc_fdinfo);
            char pname[256];
            memset(pname, 0, sizeof(pname));
            if (proc_name(pid, pname, (uint32_t)sizeof(pname)) <= 0) {
                snprintf(pname, sizeof(pname), "pid:%d", (int)pid);
            }

            for (size_t j = 0; j < n_fds; j++) {
                if (fds[j].proc_fdtype != PROX_FDTYPE_VNODE) continue;

                struct vnode_fdinfowithpath vpi;
                int vret = proc_pidfdinfo(
                    pid,
                    fds[j].proc_fd,
                    PROC_PIDFDVNODEPATHINFO,
                    &vpi,
                    (int)sizeof(vpi)
                );
                if (vret != (int)sizeof(vpi)) continue;

                const char *vpath = vpi.pvip.vip_path;
                if (vpath[0] == '\0') continue;

                if (velo_path_has_prefix(vpath, mount_or_path) ||
                    (resolved && velo_path_has_prefix(vpath, resolved))) {
                    if (out_list->count >= cap) {
                        size_t new_cap = cap ? cap * 2u : 16u;
                        VeloBusyPID *ni = (VeloBusyPID *)realloc(out_list->items, new_cap * sizeof(VeloBusyPID));
                        if (!ni) break;
                        out_list->items = ni;
                        cap = new_cap;
                    }
                    VeloBusyPID *item = &out_list->items[out_list->count++];
                    item->pid = (int32_t)pid;
                    snprintf(item->proc_name, sizeof(item->proc_name), "%s", pname);
                    snprintf(item->open_path, sizeof(item->open_path), "%s", vpath);
                }
            }
        }
        free(fds);
    }

    free(pids);
    return 0;
}

void velo_io_busy_pids_free(VeloBusyPIDList *list) {
    if (!list) return;
    free(list->items);
    memset(list, 0, sizeof(*list));
}
