#include "velo_internal.h"

#include <ctype.h>
#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <fnmatch.h>
#include <limits.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>
#include <zlib.h>

/* =========================================================================
 * 1. Small Binary / Hex / Path Utilities
 * ========================================================================= */

static inline uint32_t git_be32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
           ((uint32_t)p[2] << 8)  | (uint32_t)p[3];
}

static inline uint16_t git_be16(const uint8_t *p) {
    return (uint16_t)(((uint16_t)p[0] << 8) | (uint16_t)p[1]);
}

static inline uint64_t git_be64(const uint8_t *p) {
    return ((uint64_t)git_be32(p) << 32) | (uint64_t)git_be32(p + 4);
}

static bool hex_to_bytes20(const char *hex, uint8_t out[20]) {
    for (size_t i = 0; i < 20u; i++) {
        uint8_t v = 0u;
        for (size_t j = 0; j < 2u; j++) {
            char c = hex[i * 2u + j];
            v <<= 4;
            if (c >= '0' && c <= '9') v |= (uint8_t)(c - '0');
            else if (c >= 'a' && c <= 'f') v |= (uint8_t)(c - 'a' + 10);
            else if (c >= 'A' && c <= 'F') v |= (uint8_t)(c - 'A' + 10);
            else return false;
        }
        out[i] = v;
    }
    return true;
}

static void bytes20_to_hex(const uint8_t in[20], char out[41]) {
    static const char HEX[] = "0123456789abcdef";
    for (size_t i = 0; i < 20u; i++) {
        out[i * 2u] = HEX[(in[i] >> 4) & 0x0Fu];
        out[i * 2u + 1u] = HEX[in[i] & 0x0Fu];
    }
    out[40] = '\0';
}

static bool is_hex40(const char *s, size_t len) {
    if (len < 40u) return false;
    for (size_t i = 0; i < 40u; i++) {
        if (!isxdigit((unsigned char)s[i])) return false;
    }
    return true;
}

static void trim_right(char *s) {
    size_t len = strlen(s);
    while (len > 0u && (s[len - 1u] == '\n' || s[len - 1u] == '\r' ||
                        s[len - 1u] == ' '  || s[len - 1u] == '\t')) {
        s[--len] = '\0';
    }
}

/* Mmap helper that skips SF_DATALESS and empty/special files */
static bool mmap_regular_readonly(const char *path, uint8_t **out_data, size_t *out_size) {
    *out_data = NULL;
    *out_size = 0u;

    struct stat st;
    if (lstat(path, &st) != 0) return false;
    if ((st.st_flags & SF_DATALESS) || !S_ISREG(st.st_mode)) return false;
    if (st.st_size <= 0 || st.st_size > (off_t)(128u * 1024u * 1024u)) return false;

    int fd = open(path, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) return false;

    struct stat fst;
    if (fstat(fd, &fst) != 0 || (fst.st_flags & SF_DATALESS) || !S_ISREG(fst.st_mode) || fst.st_size <= 0) {
        close(fd);
        return false;
    }

    size_t sz = (size_t)fst.st_size;
    void *m = mmap(NULL, sz, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (m == MAP_FAILED) return false;

    *out_data = (uint8_t *)m;
    *out_size = sz;
    return true;
}

static bool read_small_text_file(const char *path, char *out_buf, size_t cap) {
    struct stat st;
    if (lstat(path, &st) != 0) return false;
    if ((st.st_flags & SF_DATALESS) || !S_ISREG(st.st_mode)) return false;

    int fd = open(path, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) return false;

    ssize_t nr = read(fd, out_buf, cap - 1u);
    close(fd);
    if (nr < 0) return false;
    out_buf[nr] = '\0';
    trim_right(out_buf);
    return true;
}

/* =========================================================================
 * 2. Repository Discovery (Standard .git & Worktree .git file)
 * ========================================================================= */

static void resolve_rel_path_join(const char *base_dir, const char *rel, char *out, size_t cap) {
    if (rel[0] == '/') {
        snprintf(out, cap, "%s", rel);
    } else {
        snprintf(out, cap, "%s/%s", base_dir, rel);
    }
    char resolved[PATH_MAX];
    if (realpath(out, resolved) != NULL) {
        snprintf(out, cap, "%s", resolved);
    }
}

static bool resolve_input_path(const char *path, char *out_abs, size_t cap, bool *out_exists, bool *out_is_dir) {
    *out_exists = false;
    *out_is_dir = false;

    struct stat st;
    if (lstat(path, &st) == 0) {
        *out_exists = true;
        *out_is_dir = S_ISDIR(st.st_mode);
        if (S_ISDIR(st.st_mode)) {
            char res[PATH_MAX];
            if (realpath(path, res) != NULL) {
                snprintf(out_abs, cap, "%s", res);
                return true;
            }
        }
    }

    char copy[PATH_MAX];
    snprintf(copy, sizeof(copy), "%s", path);
    size_t len = strlen(copy);
    while (len > 1u && copy[len - 1u] == '/') copy[--len] = '\0';

    char *slash = strrchr(copy, '/');
    if (!slash) {
        char cwd[PATH_MAX];
        if (!getcwd(cwd, sizeof(cwd))) return false;
        snprintf(out_abs, cap, "%s/%s", cwd, copy);
        return true;
    }

    const char *base = slash + 1;
    char dir_part[PATH_MAX];
    if (slash == copy) {
        snprintf(dir_part, sizeof(dir_part), "/");
    } else {
        *slash = '\0';
        snprintf(dir_part, sizeof(dir_part), "%s", copy);
    }

    char resolved_dir[PATH_MAX];
    if (realpath(dir_part, resolved_dir) != NULL) {
        if (strcmp(resolved_dir, "/") == 0) {
            snprintf(out_abs, cap, "/%s", base);
        } else {
            snprintf(out_abs, cap, "%s/%s", resolved_dir, base);
        }
    } else {
        snprintf(out_abs, cap, "%s", path);
    }
    return true;
}

static bool find_git_repo(
    const char *abs_target,
    bool target_is_dir,
    char *out_root,
    char *out_git_dir,
    char *out_common_dir
) {
    char cur[PATH_MAX];
    snprintf(cur, sizeof(cur), "%s", abs_target);
    if (!target_is_dir) {
        char *slash = strrchr(cur, '/');
        if (!slash) return false;
        if (slash == cur) cur[1] = '\0';
        else *slash = '\0';
    }

    for (int depth = 0; depth < 128; depth++) {
        char candidate[PATH_MAX];
        if (strcmp(cur, "/") == 0) {
            snprintf(candidate, sizeof(candidate), "/.git");
        } else {
            snprintf(candidate, sizeof(candidate), "%s/.git", cur);
        }

        struct stat st;
        if (lstat(candidate, &st) == 0) {
            if (S_ISDIR(st.st_mode)) {
                snprintf(out_root, PATH_MAX, "%s", cur);
                snprintf(out_git_dir, PATH_MAX, "%s", candidate);
                snprintf(out_common_dir, PATH_MAX, "%s", candidate);
                return true;
            }
            if (S_ISREG(st.st_mode) && !(st.st_flags & SF_DATALESS)) {
                char buf[PATH_MAX + 32];
                if (read_small_text_file(candidate, buf, sizeof(buf)) &&
                    strncmp(buf, "gitdir:", 7) == 0) {
                    const char *gd = buf + 7;
                    while (*gd == ' ' || *gd == '\t') gd++;
                    snprintf(out_root, PATH_MAX, "%s", cur);
                    resolve_rel_path_join(cur, gd, out_git_dir, PATH_MAX);

                    char commondir_file[PATH_MAX];
                    snprintf(commondir_file, sizeof(commondir_file), "%s/commondir", out_git_dir);
                    char cbuf[PATH_MAX];
                    if (read_small_text_file(commondir_file, cbuf, sizeof(cbuf))) {
                        resolve_rel_path_join(out_git_dir, cbuf, out_common_dir, PATH_MAX);
                    } else {
                        snprintf(out_common_dir, PATH_MAX, "%s", out_git_dir);
                    }
                    return true;
                }
            }
        }

        if (strcmp(cur, "/") == 0) break;
        char *slash = strrchr(cur, '/');
        if (!slash) break;
        if (slash == cur) cur[1] = '\0';
        else *slash = '\0';
    }

    return false;
}

/* =========================================================================
 * 3. HEAD & Packed-Refs Resolution
 * ========================================================================= */

static bool resolve_packed_ref(const char *common_dir, const char *ref_name, char out_oid[41]) {
    char packed_path[PATH_MAX];
    snprintf(packed_path, sizeof(packed_path), "%s/packed-refs", common_dir);

    uint8_t *data = NULL;
    size_t sz = 0u;
    if (!mmap_regular_readonly(packed_path, &data, &sz)) {
        return false;
    }

    size_t rlen = strlen(ref_name);
    bool found = false;
    const char *p = (const char *)data;
    const char *end = p + sz;

    while (p < end) {
        const char *nl = memchr(p, '\n', (size_t)(end - p));
        size_t line_len = nl ? (size_t)(nl - p) : (size_t)(end - p);
        while (line_len > 0u && p[line_len - 1u] == '\r') line_len--;

        if (line_len > 41u && p[0] != '#' && p[0] != '^' && is_hex40(p, line_len) && p[40] == ' ') {
            const char *r = p + 41;
            size_t len_r = line_len - 41u;
            if (len_r == rlen && memcmp(r, ref_name, rlen) == 0) {
                memcpy(out_oid, p, 40u);
                out_oid[40] = '\0';
                found = true;
                break;
            }
        }
        if (!nl) break;
        p = nl + 1;
    }

    munmap(data, sz);
    return found;
}

static void resolve_head(
    const char *git_dir,
    const char *common_dir,
    char out_branch[256],
    char out_oid[41]
) {
    char head_path[PATH_MAX];
    snprintf(head_path, sizeof(head_path), "%s/HEAD", git_dir);

    char head_buf[512];
    if (!read_small_text_file(head_path, head_buf, sizeof(head_buf))) {
        return;
    }

    if (strncmp(head_buf, "ref:", 4) == 0) {
        const char *ref = head_buf + 4;
        while (*ref == ' ' || *ref == '\t') ref++;

        if (strncmp(ref, "refs/heads/", 11) == 0) {
            snprintf(out_branch, 256u, "%s", ref + 11);
        } else {
            snprintf(out_branch, 256u, "%s", ref);
        }

        /* Reject path traversal in ref */
        if (strstr(ref, "..") != NULL) return;

        char ref_path[PATH_MAX];
        char oid_buf[128];
        snprintf(ref_path, sizeof(ref_path), "%s/%s", git_dir, ref);
        if (read_small_text_file(ref_path, oid_buf, sizeof(oid_buf)) && is_hex40(oid_buf, strlen(oid_buf))) {
            memcpy(out_oid, oid_buf, 40u);
            out_oid[40] = '\0';
            return;
        }
        if (strcmp(git_dir, common_dir) != 0) {
            snprintf(ref_path, sizeof(ref_path), "%s/%s", common_dir, ref);
            if (read_small_text_file(ref_path, oid_buf, sizeof(oid_buf)) && is_hex40(oid_buf, strlen(oid_buf))) {
                memcpy(out_oid, oid_buf, 40u);
                out_oid[40] = '\0';
                return;
            }
        }
        resolve_packed_ref(common_dir, ref, out_oid);
    } else if (is_hex40(head_buf, strlen(head_buf))) {
        memcpy(out_oid, head_buf, 40u);
        out_oid[40] = '\0';
        snprintf(out_branch, 256u, "HEAD (detached)");
    }
}

/* =========================================================================
 * 4. Git Loose Object & Pack v2 Decompression (zlib inflate)
 * ========================================================================= */

typedef enum {
    GIT_OBJ_COMMIT = 1,
    GIT_OBJ_TREE   = 2,
    GIT_OBJ_BLOB   = 3,
    GIT_OBJ_TAG    = 4,
    GIT_OBJ_OFS_DELTA = 6,
    GIT_OBJ_REF_DELTA = 7
} GitObjType;

static bool zlib_inflate_bounded(
    const uint8_t *src,
    size_t src_len,
    uint8_t **out_buf,
    size_t *out_len,
    size_t *out_consumed
) {
    *out_buf = NULL;
    *out_len = 0u;
    if (out_consumed) *out_consumed = 0u;

    z_stream zs;
    memset(&zs, 0, sizeof(zs));
    if (inflateInit(&zs) != Z_OK) return false;

    zs.next_in = (Bytef *)(uintptr_t)src;
    zs.avail_in = (uInt)((src_len > (size_t)UINT32_MAX) ? UINT32_MAX : src_len);

    size_t cap = 8192u;
    uint8_t *buf = malloc(cap);
    if (!buf) {
        inflateEnd(&zs);
        return false;
    }

    size_t total = 0u;
    int rc = Z_OK;
    const size_t MAX_OBJ_BYTES = 16u * 1024u * 1024u;

    for (;;) {
        if (total == cap) {
            if (cap >= MAX_OBJ_BYTES) {
                free(buf);
                inflateEnd(&zs);
                return false;
            }
            size_t new_cap = cap * 2u;
            if (new_cap > MAX_OBJ_BYTES) new_cap = MAX_OBJ_BYTES;
            uint8_t *grown = realloc(buf, new_cap);
            if (!grown) {
                free(buf);
                inflateEnd(&zs);
                return false;
            }
            buf = grown;
            cap = new_cap;
        }

        zs.next_out = buf + total;
        zs.avail_out = (uInt)(cap - total);
        rc = inflate(&zs, Z_NO_FLUSH);
        total = cap - zs.avail_out;

        if (rc == Z_STREAM_END) {
            break;
        }
        if (rc != Z_OK) {
            free(buf);
            inflateEnd(&zs);
            return false;
        }
        if (zs.avail_in == 0u && zs.avail_out > 0u) {
            free(buf);
            inflateEnd(&zs);
            return false;
        }
    }

    if (out_consumed) *out_consumed = zs.total_in;
    inflateEnd(&zs);

    uint8_t *shrunk = realloc(buf, total + 1u);
    if (shrunk) buf = shrunk;
    buf[total] = 0u;
    *out_buf = buf;
    *out_len = total;
    return true;
}

static bool read_loose_object(
    const char *common_dir,
    const uint8_t oid[20],
    int *out_type,
    uint8_t **out_data,
    size_t *out_len
) {
    char hex[41];
    bytes20_to_hex(oid, hex);

    char obj_path[PATH_MAX];
    snprintf(obj_path, sizeof(obj_path), "%s/objects/%.2s/%s", common_dir, hex, hex + 2);

    uint8_t *mapped = NULL;
    size_t mapped_sz = 0u;
    if (!mmap_regular_readonly(obj_path, &mapped, &mapped_sz)) {
        return false;
    }

    uint8_t *raw = NULL;
    size_t raw_sz = 0u;
    bool ok = zlib_inflate_bounded(mapped, mapped_sz, &raw, &raw_sz, NULL);
    munmap(mapped, mapped_sz);
    if (!ok || !raw) return false;

    const uint8_t *nul = memchr(raw, '\0', raw_sz);
    if (!nul) {
        free(raw);
        return false;
    }

    int type = 0;
    if (strncmp((const char *)raw, "commit ", 7) == 0) type = GIT_OBJ_COMMIT;
    else if (strncmp((const char *)raw, "tree ", 5) == 0) type = GIT_OBJ_TREE;
    else if (strncmp((const char *)raw, "blob ", 5) == 0) type = GIT_OBJ_BLOB;
    else if (strncmp((const char *)raw, "tag ", 4) == 0) type = GIT_OBJ_TAG;
    else {
        free(raw);
        return false;
    }

    size_t hdr_len = (size_t)(nul - raw) + 1u;
    size_t body_len = raw_sz - hdr_len;
    memmove(raw, raw + hdr_len, body_len);
    raw[body_len] = 0u;

    *out_type = type;
    *out_data = raw;
    *out_len = body_len;
    return true;
}

static uint64_t read_delta_varint(const uint8_t *buf, size_t len, size_t *pos) {
    uint64_t val = 0ULL;
    unsigned shift = 0u;
    while (*pos < len) {
        uint8_t c = buf[(*pos)++];
        val |= (uint64_t)(c & 0x7Fu) << shift;
        if ((c & 0x80u) == 0u) break;
        shift += 7u;
        if (shift >= 63u) break;
    }
    return val;
}

static bool apply_git_delta(
    const uint8_t *base, size_t base_len,
    const uint8_t *delta, size_t delta_len,
    uint8_t **out_buf, size_t *out_len
) {
    size_t pos = 0u;
    uint64_t expected_base = read_delta_varint(delta, delta_len, &pos);
    uint64_t target_len = read_delta_varint(delta, delta_len, &pos);
    if (expected_base != base_len || target_len > 16u * 1024u * 1024u) {
        return false;
    }

    uint8_t *out = malloc((size_t)target_len + 1u);
    if (!out) return false;
    size_t out_pos = 0u;

    while (pos < delta_len) {
        uint8_t cmd = delta[pos++];
        if (cmd & 0x80u) {
            uint32_t cp_off = 0u, cp_sz = 0u;
            if (cmd & 0x01u) { if (pos >= delta_len) goto fail; cp_off |= delta[pos++]; }
            if (cmd & 0x02u) { if (pos >= delta_len) goto fail; cp_off |= (uint32_t)delta[pos++] << 8; }
            if (cmd & 0x04u) { if (pos >= delta_len) goto fail; cp_off |= (uint32_t)delta[pos++] << 16; }
            if (cmd & 0x08u) { if (pos >= delta_len) goto fail; cp_off |= (uint32_t)delta[pos++] << 24; }
            if (cmd & 0x10u) { if (pos >= delta_len) goto fail; cp_sz  |= delta[pos++]; }
            if (cmd & 0x20u) { if (pos >= delta_len) goto fail; cp_sz  |= (uint32_t)delta[pos++] << 8; }
            if (cmd & 0x40u) { if (pos >= delta_len) goto fail; cp_sz  |= (uint32_t)delta[pos++] << 16; }
            if (cp_sz == 0u) cp_sz = 0x10000u;
            if ((uint64_t)cp_off + cp_sz > base_len || out_pos + cp_sz > target_len) goto fail;
            memcpy(out + out_pos, base + cp_off, cp_sz);
            out_pos += cp_sz;
        } else if (cmd != 0u) {
            if (pos + cmd > delta_len || out_pos + cmd > target_len) goto fail;
            memcpy(out + out_pos, delta + pos, cmd);
            pos += cmd;
            out_pos += cmd;
        } else {
            goto fail;
        }
    }

    if (out_pos != (size_t)target_len) goto fail;
    out[out_pos] = 0u;
    *out_buf = out;
    *out_len = out_pos;
    return true;

fail:
    free(out);
    return false;
}

static bool read_git_object(
    const char *common_dir,
    const uint8_t oid[20],
    int depth,
    int *out_type,
    uint8_t **out_data,
    size_t *out_len
);

static bool read_pack_object_at(
    const char *common_dir,
    const uint8_t *pack,
    size_t pack_sz,
    uint64_t offset,
    int depth,
    int *out_type,
    uint8_t **out_data,
    size_t *out_len
) {
    if (depth > 32 || offset >= pack_sz) return false;
    size_t pos = (size_t)offset;

    uint8_t c = pack[pos++];
    int type = (c >> 4) & 0x7;
    while (c & 0x80u) {
        if (pos >= pack_sz) return false;
        c = pack[pos++];
    }

    if (type >= GIT_OBJ_COMMIT && type <= GIT_OBJ_TAG) {
        uint8_t *buf = NULL;
        size_t len = 0u;
        if (!zlib_inflate_bounded(pack + pos, pack_sz - pos, &buf, &len, NULL)) return false;
        *out_type = type;
        *out_data = buf;
        *out_len = len;
        return true;
    }

    if (type == GIT_OBJ_OFS_DELTA) {
        if (pos >= pack_sz) return false;
        uint8_t b = pack[pos++];
        uint64_t rel = (uint64_t)(b & 0x7Fu);
        while (b & 0x80u) {
            if (pos >= pack_sz) return false;
            b = pack[pos++];
            rel = ((rel + 1ULL) << 7) | (uint64_t)(b & 0x7Fu);
        }
        if (rel > offset) return false;

        int base_type = 0;
        uint8_t *base = NULL;
        size_t base_len = 0u;
        if (!read_pack_object_at(common_dir, pack, pack_sz, offset - rel, depth + 1, &base_type, &base, &base_len)) {
            return false;
        }

        uint8_t *delta = NULL;
        size_t delta_len = 0u;
        if (!zlib_inflate_bounded(pack + pos, pack_sz - pos, &delta, &delta_len, NULL)) {
            free(base);
            return false;
        }

        uint8_t *res = NULL;
        size_t res_len = 0u;
        bool ok = apply_git_delta(base, base_len, delta, delta_len, &res, &res_len);
        free(base);
        free(delta);
        if (!ok) return false;

        *out_type = base_type;
        *out_data = res;
        *out_len = res_len;
        return true;
    }

    if (type == GIT_OBJ_REF_DELTA) {
        if (pos + 20u > pack_sz) return false;
        uint8_t base_oid[20];
        memcpy(base_oid, pack + pos, 20u);
        pos += 20u;

        int base_type = 0;
        uint8_t *base = NULL;
        size_t base_len = 0u;
        if (!read_git_object(common_dir, base_oid, depth + 1, &base_type, &base, &base_len)) {
            return false;
        }

        uint8_t *delta = NULL;
        size_t delta_len = 0u;
        if (!zlib_inflate_bounded(pack + pos, pack_sz - pos, &delta, &delta_len, NULL)) {
            free(base);
            return false;
        }

        uint8_t *res = NULL;
        size_t res_len = 0u;
        bool ok = apply_git_delta(base, base_len, delta, delta_len, &res, &res_len);
        free(base);
        free(delta);
        if (!ok) return false;

        *out_type = base_type;
        *out_data = res;
        *out_len = res_len;
        return true;
    }

    return false;
}

static bool lookup_oid_in_idx_v2(const uint8_t *idx, size_t idx_sz, const uint8_t oid[20], uint64_t *out_offset) {
    if (idx_sz < 8u + 1024u) return false;
    if (git_be32(idx) != 0xFF744F63u || git_be32(idx + 4) != 2u) return false;

    const uint8_t *fanout = idx + 8u;
    uint32_t total = git_be32(fanout + 255u * 4u);
    if (total == 0u) return false;

    size_t hashes_off = 8u + 1024u;
    size_t crcs_off   = hashes_off + (size_t)total * 20u;
    size_t off32_off  = crcs_off + (size_t)total * 4u;
    size_t off64_off  = off32_off + (size_t)total * 4u;
    if (off64_off > idx_sz) return false;

    uint8_t b0 = oid[0];
    uint32_t lo = (b0 == 0u) ? 0u : git_be32(fanout + (size_t)(b0 - 1u) * 4u);
    uint32_t hi = git_be32(fanout + (size_t)b0 * 4u);
    if (lo >= hi || hi > total) return false;

    while (lo < hi) {
        uint32_t mid = lo + (hi - lo) / 2u;
        int cmp = memcmp(idx + hashes_off + (size_t)mid * 20u, oid, 20u);
        if (cmp == 0) {
            uint32_t o32 = git_be32(idx + off32_off + (size_t)mid * 4u);
            if ((o32 & 0x80000000u) == 0u) {
                *out_offset = (uint64_t)o32;
                return true;
            }
            uint32_t idx64 = o32 & 0x7FFFFFFFu;
            size_t pos64 = off64_off + (size_t)idx64 * 8u;
            if (pos64 + 8u > idx_sz) return false;
            *out_offset = git_be64(idx + pos64);
            return true;
        }
        if (cmp < 0) lo = mid + 1u;
        else hi = mid;
    }
    return false;
}

static bool read_packed_object(
    const char *common_dir,
    const uint8_t oid[20],
    int depth,
    int *out_type,
    uint8_t **out_data,
    size_t *out_len
) {
    char pack_dir[PATH_MAX];
    snprintf(pack_dir, sizeof(pack_dir), "%s/objects/pack", common_dir);
    DIR *d = opendir(pack_dir);
    if (!d) return false;

    bool found = false;
    struct dirent *ent;
    while ((ent = readdir(d)) != NULL) {
        size_t nlen = strlen(ent->d_name);
        if (nlen <= 4u || strcmp(ent->d_name + nlen - 4u, ".idx") != 0) continue;

        char idx_path[PATH_MAX];
        snprintf(idx_path, sizeof(idx_path), "%s/%s", pack_dir, ent->d_name);
        uint8_t *idx = NULL;
        size_t idx_sz = 0u;
        if (!mmap_regular_readonly(idx_path, &idx, &idx_sz)) continue;

        uint64_t pack_off = 0ULL;
        bool in_this_pack = lookup_oid_in_idx_v2(idx, idx_sz, oid, &pack_off);
        munmap(idx, idx_sz);
        if (!in_this_pack) continue;

        char pack_path[PATH_MAX];
        snprintf(pack_path, sizeof(pack_path), "%s/%.*s.pack", pack_dir, (int)(nlen - 4u), ent->d_name);
        uint8_t *pack = NULL;
        size_t pack_sz = 0u;
        if (mmap_regular_readonly(pack_path, &pack, &pack_sz)) {
            found = read_pack_object_at(common_dir, pack, pack_sz, pack_off, depth, out_type, out_data, out_len);
            munmap(pack, pack_sz);
        }
        if (found) break;
    }

    closedir(d);
    return found;
}

static bool read_git_object(
    const char *common_dir,
    const uint8_t oid[20],
    int depth,
    int *out_type,
    uint8_t **out_data,
    size_t *out_len
) {
    if (depth > 32) return false;
    if (read_loose_object(common_dir, oid, out_type, out_data, out_len)) {
        return true;
    }
    return read_packed_object(common_dir, oid, depth, out_type, out_data, out_len);
}

/* =========================================================================
 * 5. HEAD Commit Summary & Flattened Tree Map
 * ========================================================================= */

typedef struct {
    char   *path;
    uint8_t oid[20];
    bool    seen_in_index;
} TreeEntry;

typedef struct {
    TreeEntry *items;
    size_t     count;
    size_t     cap;
    uint32_t  *buckets;
    size_t     bucket_count;
} TreeMap;

static uint32_t fnv1a_str(const char *s) {
    uint32_t h = 2166136261u;
    while (*s) {
        h ^= (uint8_t)*s++;
        h *= 16777619u;
    }
    return h;
}

static void tree_map_init(TreeMap *m) {
    memset(m, 0, sizeof(*m));
}

static void tree_map_free(TreeMap *m) {
    if (m->items) {
        for (size_t i = 0; i < m->count; i++) free(m->items[i].path);
        free(m->items);
    }
    free(m->buckets);
    memset(m, 0, sizeof(*m));
}

static void tree_map_build_index(TreeMap *m) {
    if (m->count == 0u) return;
    size_t b = 1024u;
    while (b < m->count * 2u) b <<= 1;
    m->buckets = malloc(b * sizeof(uint32_t));
    if (!m->buckets) return;
    m->bucket_count = b;
    for (size_t i = 0; i < b; i++) m->buckets[i] = UINT32_MAX;
    for (size_t i = 0; i < m->count; i++) {
        uint32_t slot = fnv1a_str(m->items[i].path) & (uint32_t)(b - 1u);
        while (m->buckets[slot] != UINT32_MAX) {
            slot = (slot + 1u) & (uint32_t)(b - 1u);
        }
        m->buckets[slot] = (uint32_t)i;
    }
}

static TreeEntry *tree_map_find(TreeMap *m, const char *path) {
    if (!m->buckets || m->bucket_count == 0u) return NULL;
    uint32_t slot = fnv1a_str(path) & (uint32_t)(m->bucket_count - 1u);
    while (m->buckets[slot] != UINT32_MAX) {
        TreeEntry *e = &m->items[m->buckets[slot]];
        if (strcmp(e->path, path) == 0) return e;
        slot = (slot + 1u) & (uint32_t)(m->bucket_count - 1u);
    }
    return NULL;
}

static void tree_map_walk(
    const char *common_dir,
    const uint8_t tree_oid[20],
    const char *prefix,
    int depth,
    TreeMap *m
) {
    if (depth > 48 || m->count >= 50000u) return;
    int type = 0;
    uint8_t *buf = NULL;
    size_t len = 0u;
    if (!read_git_object(common_dir, tree_oid, 0, &type, &buf, &len) || type != GIT_OBJ_TREE) {
        free(buf);
        return;
    }

    size_t pos = 0u;
    while (pos < len && m->count < 50000u) {
        const uint8_t *sp = memchr(buf + pos, ' ', len - pos);
        if (!sp) break;
        size_t mode_len = (size_t)(sp - (buf + pos));
        if (mode_len == 0u || mode_len > 8u) break;

        bool is_dir = (buf[pos] == '4' && mode_len == 5u);
        const char *name = (const char *)(sp + 1);
        size_t rem = len - (size_t)(name - (const char *)buf);
        const uint8_t *nul = memchr(name, '\0', rem);
        if (!nul) break;
        size_t name_len = (size_t)(nul - (const uint8_t *)name);
        size_t oid_pos = (size_t)(nul - buf) + 1u;
        if (oid_pos + 20u > len) break;

        char full[PATH_MAX];
        if (prefix[0] == '\0') {
            snprintf(full, sizeof(full), "%.*s", (int)name_len, name);
        } else {
            snprintf(full, sizeof(full), "%s/%.*s", prefix, (int)name_len, name);
        }

        if (is_dir) {
            tree_map_walk(common_dir, buf + oid_pos, full, depth + 1, m);
        } else {
            if (m->count == m->cap) {
                size_t new_cap = (m->cap == 0u) ? 256u : m->cap * 2u;
                TreeEntry *grown = realloc(m->items, new_cap * sizeof(TreeEntry));
                if (!grown) break;
                m->items = grown;
                m->cap = new_cap;
            }
            m->items[m->count].path = strdup(full);
            memcpy(m->items[m->count].oid, buf + oid_pos, 20u);
            m->items[m->count].seen_in_index = false;
            m->count++;
        }
        pos = oid_pos + 20u;
    }

    free(buf);
}

static void inspect_head_commit(
    const char *common_dir,
    const char *head_oid_hex,
    char out_summary[512],
    TreeMap *out_tree_map
) {
    uint8_t oid[20];
    if (!hex_to_bytes20(head_oid_hex, oid)) return;

    int type = 0;
    uint8_t *buf = NULL;
    size_t len = 0u;
    if (!read_git_object(common_dir, oid, 0, &type, &buf, &len) || type != GIT_OBJ_COMMIT) {
        free(buf);
        return;
    }

    const char *txt = (const char *)buf;
    if (len >= 45u && strncmp(txt, "tree ", 5) == 0 && is_hex40(txt + 5, len - 5u)) {
        uint8_t tree_oid[20];
        if (hex_to_bytes20(txt + 5, tree_oid)) {
            tree_map_walk(common_dir, tree_oid, "", 0, out_tree_map);
            tree_map_build_index(out_tree_map);
        }
    }

    const char *msg = strstr(txt, "\n\n");
    if (msg) {
        msg += 2;
        while (*msg == '\n' || *msg == '\r') msg++;
        const char *eol = strpbrk(msg, "\r\n");
        size_t slen = eol ? (size_t)(eol - msg) : strlen(msg);
        if (slen >= 512u) slen = 511u;
        memcpy(out_summary, msg, slen);
        out_summary[slen] = '\0';
    }

    free(buf);
}

/* =========================================================================
 * 6. .gitignore Pattern Matcher
 * ========================================================================= */

typedef struct {
    char *base_rel; /* relative dir containing .gitignore, "" for repo root */
    char *pattern;
    bool  negated;
    bool  dir_only;
    bool  anchored;
} IgnoreRule;

typedef struct {
    IgnoreRule *rules;
    size_t      count;
    size_t      cap;
} IgnoreRuleList;

static void ignore_list_add_file(IgnoreRuleList *list, const char *file_path, const char *base_rel) {
    FILE *fp = fopen(file_path, "r");
    if (!fp) return;

    char line[1024];
    while (fgets(line, sizeof(line), fp)) {
        size_t len = strlen(line);
        while (len > 0u && (line[len - 1u] == '\n' || line[len - 1u] == '\r')) line[--len] = '\0';
        /* Strip unescaped trailing spaces */
        while (len > 0u && line[len - 1u] == ' ' && (len < 2u || line[len - 2u] != '\\')) line[--len] = '\0';
        if (len == 0u || line[0] == '#') continue;

        const char *p = line;
        bool negated = false;
        if (p[0] == '!') {
            negated = true;
            p++;
            len--;
        } else if (p[0] == '\\' && (p[1] == '#' || p[1] == '!')) {
            p++;
            len--;
        }
        if (len == 0u) continue;

        bool dir_only = false;
        if (p[len - 1u] == '/') {
            dir_only = true;
            len--;
        }
        if (len == 0u) continue;

        bool anchored = false;
        if (p[0] == '/') {
            anchored = true;
            p++;
            len--;
        } else {
            for (size_t i = 0; i < len; i++) {
                if (p[i] == '/') {
                    anchored = true;
                    break;
                }
            }
        }
        if (len == 0u) continue;

        if (list->count == list->cap) {
            size_t new_cap = (list->cap == 0u) ? 64u : list->cap * 2u;
            IgnoreRule *grown = realloc(list->rules, new_cap * sizeof(IgnoreRule));
            if (!grown) break;
            list->rules = grown;
            list->cap = new_cap;
        }

        char *pat = malloc(len + 1u);
        if (!pat) break;
        memcpy(pat, p, len);
        pat[len] = '\0';

        list->rules[list->count].base_rel = strdup(base_rel);
        list->rules[list->count].pattern = pat;
        list->rules[list->count].negated = negated;
        list->rules[list->count].dir_only = dir_only;
        list->rules[list->count].anchored = anchored;
        list->count++;
    }
    fclose(fp);
}

static void ignore_list_free(IgnoreRuleList *list) {
    for (size_t i = 0; i < list->count; i++) {
        free(list->rules[i].base_rel);
        free(list->rules[i].pattern);
    }
    free(list->rules);
    memset(list, 0, sizeof(*list));
}

static bool match_glob_stars(const char *pat, const char *str) {
    const char *ds = strstr(pat, "**/");
    if (ds == pat) {
        /* double-star prefix matches direct or nested paths */
        const char *sub = pat + 3;
        if (match_glob_stars(sub, str)) return true;
        const char *s = str;
        while ((s = strchr(s, '/')) != NULL) {
            s++;
            if (match_glob_stars(sub, s)) return true;
        }
        return false;
    }
    return fnmatch(pat, str, FNM_PATHNAME) == 0;
}

static bool is_path_ignored(const IgnoreRuleList *list, const char *rel_path, bool is_dir) {
    if (!rel_path || !*rel_path) return false;
    bool ignored = false;

    for (size_t i = 0; i < list->count; i++) {
        const IgnoreRule *r = &list->rules[i];
        const char *sub = rel_path;
        if (r->base_rel[0] != '\0') {
            size_t blen = strlen(r->base_rel);
            if (strncmp(rel_path, r->base_rel, blen) != 0 || rel_path[blen] != '/') {
                continue;
            }
            sub = rel_path + blen + 1u;
        }

        if (r->dir_only) {
            /* Matches if target is a dir or is inside a dir matching pattern */
            if (!is_dir && strchr(sub, '/') == NULL) continue;
        }

        bool matched = false;
        if (!r->anchored) {
            /* Match against basename OR any path component */
            const char *base = strrchr(sub, '/');
            base = base ? (base + 1) : sub;
            if (fnmatch(r->pattern, base, 0) == 0) {
                matched = true;
            } else {
                /* Check parent directory components if dir_only or general ignore */
                char tmp[PATH_MAX];
                snprintf(tmp, sizeof(tmp), "%s", sub);
                char *slash = strchr(tmp, '/');
                while (slash) {
                    *slash = '\0';
                    const char *comp = strrchr(tmp, '/');
                    comp = comp ? (comp + 1) : tmp;
                    if (fnmatch(r->pattern, comp, 0) == 0) {
                        matched = true;
                        break;
                    }
                    *slash = '/';
                    slash = strchr(slash + 1, '/');
                }
            }
        } else {
            if (match_glob_stars(r->pattern, sub)) {
                matched = true;
            } else if (r->dir_only) {
                /* Check ancestor prefixes */
                char tmp[PATH_MAX];
                snprintf(tmp, sizeof(tmp), "%s", sub);
                char *slash = strchr(tmp, '/');
                while (slash) {
                    *slash = '\0';
                    if (match_glob_stars(r->pattern, tmp)) {
                        matched = true;
                        break;
                    }
                    *slash = '/';
                    slash = strchr(slash + 1, '/');
                }
            }
        }

        if (matched) {
            ignored = !r->negated;
        }
    }

    return ignored;
}

static void load_gitignore_hierarchy(
    const char *repo_root,
    const char *common_dir,
    const char *rel_target,
    IgnoreRuleList *list
) {
    char pbuf[PATH_MAX];
    snprintf(pbuf, sizeof(pbuf), "%s/info/exclude", common_dir);
    ignore_list_add_file(list, pbuf, "");

    snprintf(pbuf, sizeof(pbuf), "%s/.gitignore", repo_root);
    ignore_list_add_file(list, pbuf, "");

    if (!rel_target || !*rel_target) return;
    char dir_rel[PATH_MAX];
    snprintf(dir_rel, sizeof(dir_rel), "%s", rel_target);
    char *slash = strchr(dir_rel, '/');
    while (slash) {
        *slash = '\0';
        snprintf(pbuf, sizeof(pbuf), "%s/%s/.gitignore", repo_root, dir_rel);
        ignore_list_add_file(list, pbuf, dir_rel);
        *slash = '/';
        slash = strchr(slash + 1, '/');
    }
}

/* =========================================================================
 * 7. .git/index Binary Parser (v2 / v3 / v4) & Working Tree Stat Compare
 * ========================================================================= */

static void count_untracked_bounded(
    const char *repo_root,
    const char *cur_dir,
    const char *rel_prefix,
    TreeMap *index_map,
    const IgnoreRuleList *root_ig,
    uint32_t *untracked_count,
    uint32_t *visited_entries,
    int depth
) {
    if (depth > 16 || *visited_entries >= 4096u) return;
    DIR *d = opendir(cur_dir);
    if (!d) return;

    struct dirent *ent;
    while ((ent = readdir(d)) != NULL && *visited_entries < 4096u) {
        if (strcmp(ent->d_name, ".") == 0 || strcmp(ent->d_name, "..") == 0 || strcmp(ent->d_name, ".git") == 0) {
            continue;
        }
        (*visited_entries)++;

        char full_path[PATH_MAX];
        char rel_path[PATH_MAX];
        snprintf(full_path, sizeof(full_path), "%s/%s", cur_dir, ent->d_name);
        if (rel_prefix[0] == '\0') {
            snprintf(rel_path, sizeof(rel_path), "%s", ent->d_name);
        } else {
            snprintf(rel_path, sizeof(rel_path), "%s/%s", rel_prefix, ent->d_name);
        }

        struct stat st;
        if (lstat(full_path, &st) != 0) continue;
        bool is_dir = S_ISDIR(st.st_mode);

        if (is_path_ignored(root_ig, rel_path, is_dir)) {
            continue;
        }

        if (is_dir) {
            count_untracked_bounded(repo_root, full_path, rel_path, index_map, root_ig, untracked_count, visited_entries, depth + 1);
        } else if (!tree_map_find(index_map, rel_path)) {
            (*untracked_count)++;
        }
    }
    closedir(d);
}

static void inspect_git_index(
    const char *git_dir,
    const char *common_dir,
    const char *repo_root,
    const char *target_rel,
    bool target_is_dir,
    TreeMap *tree_map,
    VeloGitRepoInfo *info
) {
    char index_path[PATH_MAX];
    snprintf(index_path, sizeof(index_path), "%s/index", git_dir);

    uint8_t *data = NULL;
    size_t sz = 0u;
    if (!mmap_regular_readonly(index_path, &data, &sz)) {
        return;
    }

    if (sz < 12u || memcmp(data, "DIRC", 4u) != 0) {
        munmap(data, sz);
        return;
    }

    uint32_t version = git_be32(data + 4);
    uint32_t num_entries = git_be32(data + 8);
    if (version < 2u || version > 4u || num_entries > 2000000u) {
        munmap(data, sz);
        return;
    }

    size_t pos = 12u;
    char prev_path[PATH_MAX];
    prev_path[0] = '\0';

    TreeMap index_map;
    tree_map_init(&index_map);
    bool collect_index_map = (num_entries <= 10000u);

    size_t target_rel_len = strlen(target_rel);
    bool target_matched = false;
    VeloGitStatus dir_agg = VELO_GIT_NONE;

    for (uint32_t i = 0; i < num_entries; i++) {
        if (pos + 62u > sz) break;
        size_t entry_start = pos;

        uint32_t mtime_s   = git_be32(data + pos + 8);
        uint32_t file_size = git_be32(data + pos + 36);
        const uint8_t *sha1 = data + pos + 40;
        uint16_t flags     = git_be16(data + pos + 60);
        uint16_t stage     = (uint16_t)((flags >> 12) & 0x3u);
        pos += 62u;

        bool skip_worktree = false;
        if (version >= 3u && (flags & 0x4000u)) {
            if (pos + 2u > sz) break;
            uint16_t ext_flags = git_be16(data + pos);
            skip_worktree = (ext_flags & 0x4000u) != 0u;
            pos += 2u;
        }

        char entry_path[PATH_MAX];
        if (version == 4u) {
            uint64_t strip_len = 0ULL;
            unsigned shift = 0u;
            while (pos < sz) {
                uint8_t c = data[pos++];
                if (shift == 0u) strip_len = (uint64_t)(c & 0x7Fu);
                else strip_len = ((strip_len + 1ULL) << 7) | (uint64_t)(c & 0x7Fu);
                if ((c & 0x80u) == 0u) break;
                shift += 7u;
            }
            size_t prev_len = strlen(prev_path);
            size_t keep = (strip_len <= prev_len) ? (prev_len - (size_t)strip_len) : 0u;
            const char *suf = (const char *)(data + pos);
            size_t max_rem = sz - pos;
            size_t suf_len = strnlen(suf, max_rem);
            if (pos + suf_len >= sz) break;
            pos += suf_len + 1u;

            if (keep + suf_len >= sizeof(entry_path)) {
                entry_path[0] = '\0';
            } else {
                if (keep > 0u) memcpy(entry_path, prev_path, keep);
                memcpy(entry_path + keep, suf, suf_len);
                entry_path[keep + suf_len] = '\0';
            }
            snprintf(prev_path, sizeof(prev_path), "%s", entry_path);
        } else {
            const char *name_ptr = (const char *)(data + pos);
            size_t max_rem = sz - pos;
            size_t nlen = strnlen(name_ptr, max_rem);
            if (pos + nlen >= sz) break;

            size_t cpy = (nlen < sizeof(entry_path) - 1u) ? nlen : (sizeof(entry_path) - 1u);
            memcpy(entry_path, name_ptr, cpy);
            entry_path[cpy] = '\0';

            size_t raw_len = (pos - entry_start) + nlen + 1u;
            size_t padded = (raw_len + 7u) & ~7u;
            pos = entry_start + padded;
        }

        if (entry_path[0] == '\0') continue;

        if (collect_index_map) {
            if (index_map.count == index_map.cap) {
                size_t new_cap = (index_map.cap == 0u) ? 256u : index_map.cap * 2u;
                TreeEntry *grown = realloc(index_map.items, new_cap * sizeof(TreeEntry));
                if (grown) {
                    index_map.items = grown;
                    index_map.cap = new_cap;
                }
            }
            if (index_map.count < index_map.cap) {
                index_map.items[index_map.count].path = strdup(entry_path);
                memcpy(index_map.items[index_map.count].oid, sha1, 20u);
                index_map.items[index_map.count].seen_in_index = true;
                index_map.count++;
            }
        }

        bool is_modified = false;
        if (stage != 0u) {
            info->dirty_count++;
        } else if (!skip_worktree && num_entries <= 50000u) {
            char wt_path[PATH_MAX];
            snprintf(wt_path, sizeof(wt_path), "%s/%s", repo_root, entry_path);
            struct stat wt_st;
            if (lstat(wt_path, &wt_st) != 0) {
                is_modified = true;
                info->dirty_count++;
            } else if ((uint32_t)wt_st.st_mtimespec.tv_sec != mtime_s ||
                       (S_ISREG(wt_st.st_mode) && (uint32_t)wt_st.st_size != file_size)) {
                is_modified = true;
                info->dirty_count++;
            }
        }

        bool is_staged = false;
        if (tree_map->count > 0u) {
            TreeEntry *te = tree_map_find(tree_map, entry_path);
            if (!te) {
                is_staged = true;
                info->staged_count++;
            } else {
                te->seen_in_index = true;
                if (memcmp(te->oid, sha1, 20u) != 0) {
                    is_staged = true;
                    info->staged_count++;
                }
            }
        }

        VeloGitStatus entry_status = VELO_GIT_CLEAN;
        if (stage != 0u) entry_status = VELO_GIT_CONFLICTED;
        else if (is_modified) entry_status = VELO_GIT_MODIFIED;
        else if (is_staged) entry_status = VELO_GIT_STAGED;

        if (!target_is_dir && strcmp(entry_path, target_rel) == 0) {
            target_matched = true;
            info->file_status = entry_status;
        } else if (target_is_dir) {
            bool under_dir = (target_rel_len == 0u) ||
                             (strncmp(entry_path, target_rel, target_rel_len) == 0 &&
                              entry_path[target_rel_len] == '/');
            if (under_dir) {
                /* Priority: CONFLICTED > MODIFIED > STAGED > CLEAN */
                if (entry_status == VELO_GIT_CONFLICTED) dir_agg = VELO_GIT_CONFLICTED;
                else if (entry_status == VELO_GIT_MODIFIED && dir_agg != VELO_GIT_CONFLICTED) dir_agg = VELO_GIT_MODIFIED;
                else if (entry_status == VELO_GIT_STAGED && dir_agg != VELO_GIT_CONFLICTED && dir_agg != VELO_GIT_MODIFIED) dir_agg = VELO_GIT_STAGED;
                else if (dir_agg == VELO_GIT_NONE) dir_agg = entry_status;
            }
        }
    }

    /* Count files deleted from index (present in HEAD tree, absent in index) */
    for (size_t i = 0; i < tree_map->count; i++) {
        if (!tree_map->items[i].seen_in_index) {
            info->staged_count++;
        }
    }

    if (target_is_dir && dir_agg != VELO_GIT_NONE) {
        info->file_status = dir_agg;
        target_matched = true;
    }

    munmap(data, sz);

    if (collect_index_map) {
        tree_map_build_index(&index_map);
        IgnoreRuleList root_ig;
        memset(&root_ig, 0, sizeof(root_ig));
        load_gitignore_hierarchy(repo_root, common_dir, "", &root_ig);
        uint32_t visited = 0u;
        count_untracked_bounded(repo_root, repo_root, "", &index_map, &root_ig, &info->untracked_count, &visited, 0);
        ignore_list_free(&root_ig);
    }
    tree_map_free(&index_map);

    if (!target_matched && target_rel_len > 0u) {
        /* Exclude .git directory contents */
        if (strcmp(target_rel, ".git") == 0 || strncmp(target_rel, ".git/", 5) == 0) {
            info->file_status = VELO_GIT_IGNORED;
            return;
        }
        IgnoreRuleList ig;
        memset(&ig, 0, sizeof(ig));
        load_gitignore_hierarchy(repo_root, common_dir, target_rel, &ig);
        if (is_path_ignored(&ig, target_rel, target_is_dir)) {
            info->file_status = VELO_GIT_IGNORED;
        } else {
            info->file_status = VELO_GIT_UNTRACKED;
        }
        ignore_list_free(&ig);
    }
}

/* =========================================================================
 * 8. Public Git Inspection API
 * ========================================================================= */

int velo_git_inspect_file(const char *path, VeloGitRepoInfo *out_info) {
    if (!out_info) {
        errno = EINVAL;
        return -1;
    }
    memset(out_info, 0, sizeof(*out_info));
    out_info->file_status = VELO_GIT_NONE;

    if (!path || !*path) {
        errno = EINVAL;
        return -1;
    }

    char abs_path[PATH_MAX];
    bool exists = false, is_dir = false;
    if (!resolve_input_path(path, abs_path, sizeof(abs_path), &exists, &is_dir)) {
        return 0;
    }

    char repo_root[PATH_MAX];
    char git_dir[PATH_MAX];
    char common_dir[PATH_MAX];
    if (!find_git_repo(abs_path, is_dir, repo_root, git_dir, common_dir)) {
        out_info->in_repo = false;
        return 0;
    }

    out_info->in_repo = true;
    snprintf(out_info->repo_root, sizeof(out_info->repo_root), "%s", repo_root);

    resolve_head(git_dir, common_dir, out_info->branch, out_info->head_oid);

    TreeMap tree_map;
    tree_map_init(&tree_map);
    if (out_info->head_oid[0] != '\0') {
        inspect_head_commit(common_dir, out_info->head_oid, out_info->commit_summary, &tree_map);
    }

    const char *rel = "";
    size_t root_len = strlen(repo_root);
    if (strlen(abs_path) > root_len) {
        if (strcmp(repo_root, "/") == 0) {
            rel = abs_path + 1;
        } else if (abs_path[root_len] == '/') {
            rel = abs_path + root_len + 1;
        }
    }

    inspect_git_index(git_dir, common_dir, repo_root, rel, is_dir, &tree_map, out_info);
    tree_map_free(&tree_map);
    return 0;
}
