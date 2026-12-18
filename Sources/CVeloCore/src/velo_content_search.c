#include "../include/velocore_abi.h"
#include "velo_internal.h"

#include <arm_neon.h>
#include <dirent.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <regex.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <time.h>
#include <unistd.h>

#define VELO_CONTENT_CHUNK_BYTES   (64u * 1024u * 1024u)
#define VELO_CONTENT_BINARY_PROBE  4096u
#define VELO_CONTENT_PREVIEW_MAX   240u

typedef struct {
    char    *path;
    uint64_t size;
} VeloFileItem;

typedef struct {
    VeloFileItem *items;
    size_t        count;
    size_t        cap;
} VeloFileList;

typedef struct {
    VeloContentMatch *items;
    size_t            count;
    size_t            cap;
} VeloMatchVec;

static bool velo_file_list_push(VeloFileList *list, const char *path, uint64_t size) {
    if (list->count == list->cap) {
        size_t new_cap = (list->cap == 0) ? 256u : (list->cap * 2u);
        VeloFileItem *grown = (VeloFileItem *)realloc(list->items, new_cap * sizeof(VeloFileItem));
        if (!grown) return false;
        list->items = grown;
        list->cap = new_cap;
    }
    char *copy = strdup(path);
    if (!copy) return false;
    list->items[list->count++] = (VeloFileItem){ .path = copy, .size = size };
    return true;
}

static void velo_file_list_free(VeloFileList *list) {
    for (size_t i = 0; i < list->count; i++) {
        free(list->items[i].path);
    }
    free(list->items);
    list->items = NULL;
    list->count = 0;
    list->cap = 0;
}

static bool velo_match_vec_push(VeloMatchVec *vec, VeloContentMatch m) {
    if (vec->count == vec->cap) {
        size_t new_cap = (vec->cap == 0) ? 64u : (vec->cap * 2u);
        VeloContentMatch *grown = (VeloContentMatch *)realloc(
            vec->items, new_cap * sizeof(VeloContentMatch));
        if (!grown) return false;
        vec->items = grown;
        vec->cap = new_cap;
    }
    vec->items[vec->count++] = m;
    return true;
}

static void velo_match_vec_free_items(VeloMatchVec *vec) {
    for (size_t i = 0; i < vec->count; i++) {
        free(vec->items[i].file_path);
        free(vec->items[i].line_preview);
    }
    free(vec->items);
    vec->items = NULL;
    vec->count = 0;
    vec->cap = 0;
}

static int velo_collect_files(
    const char *root_or_file,
    VeloFileList *out_files,
    size_t *out_skipped_dataless
) {
    struct stat st;
    if (lstat(root_or_file, &st) != 0) {
        return -errno;
    }

    if ((st.st_flags & SF_DATALESS) != 0) {
        (*out_skipped_dataless)++;
        return 0;
    }

    if (S_ISREG(st.st_mode)) {
        if (!velo_file_list_push(out_files, root_or_file, (uint64_t)st.st_size)) {
            return -ENOMEM;
        }
        return 0;
    }

    if (!S_ISDIR(st.st_mode)) {
        /* Skip symlinks, FIFOs, sockets, char/block devices */
        return 0;
    }

    size_t dir_cap = 64u;
    size_t dir_count = 0;
    char **dir_stack = (char **)malloc(dir_cap * sizeof(char *));
    if (!dir_stack) return -ENOMEM;

    char *root_copy = strdup(root_or_file);
    if (!root_copy) {
        free(dir_stack);
        return -ENOMEM;
    }
    dir_stack[dir_count++] = root_copy;

    while (dir_count > 0) {
        char *dir_path = dir_stack[--dir_count];
        DIR *dp = opendir(dir_path);
        if (!dp) {
            free(dir_path);
            continue;
        }

        size_t dir_len = strlen(dir_path);
        bool has_slash = (dir_len > 0 && dir_path[dir_len - 1] == '/');

        struct dirent *ent;
        while ((ent = readdir(dp)) != NULL) {
            const char *name = ent->d_name;
            if (name[0] == '.' &&
                (name[1] == '\0' || (name[1] == '.' && name[2] == '\0'))) {
                continue;
            }
            if (strcmp(name, ".git") == 0) {
                continue;
            }

            size_t nlen = strlen(name);
            size_t full_len = dir_len + (has_slash ? 0u : 1u) + nlen;
            char *child = (char *)malloc(full_len + 1u);
            if (!child) continue;

            memcpy(child, dir_path, dir_len);
            size_t pos = dir_len;
            if (!has_slash) child[pos++] = '/';
            memcpy(child + pos, name, nlen);
            child[full_len] = '\0';

            struct stat cst;
            if (lstat(child, &cst) != 0) {
                free(child);
                continue;
            }

            if ((cst.st_flags & SF_DATALESS) != 0) {
                (*out_skipped_dataless)++;
                free(child);
                continue;
            }

            if (S_ISDIR(cst.st_mode)) {
                if (dir_count == dir_cap) {
                    size_t new_cap = dir_cap * 2u;
                    char **grown = (char **)realloc(dir_stack, new_cap * sizeof(char *));
                    if (!grown) {
                        free(child);
                        continue;
                    }
                    dir_stack = grown;
                    dir_cap = new_cap;
                }
                dir_stack[dir_count++] = child;
            } else if (S_ISREG(cst.st_mode)) {
                velo_file_list_push(out_files, child, (uint64_t)cst.st_size);
                free(child);
            } else {
                free(child);
            }
        }

        closedir(dp);
        free(dir_path);
    }

    free(dir_stack);
    return 0;
}

static bool velo_buffer_has_nul_neon(const uint8_t *buf, size_t len) {
    size_t i = 0;
    while (i + 16u <= len) {
        uint8x16_t v = vld1q_u8(buf + i);
        if (vminvq_u8(v) == 0u) {
            return true;
        }
        i += 16u;
    }
    for (; i < len; i++) {
        if (buf[i] == 0u) return true;
    }
    return false;
}

static inline uint8x16_t velo_neon_ascii_lower(uint8x16_t v) {
    uint8x16_t ge_a = vcgeq_u8(v, vdupq_n_u8('A'));
    uint8x16_t le_z = vcleq_u8(v, vdupq_n_u8('Z'));
    uint8x16_t is_up = vandq_u8(ge_a, le_z);
    return vorrq_u8(v, vandq_u8(is_up, vdupq_n_u8(0x20u)));
}

static inline bool velo_bytes_match(
    const uint8_t *a,
    const uint8_t *b,
    size_t len,
    bool case_sensitive
) {
    if (case_sensitive) {
        return memcmp(a, b, len) == 0;
    }
    for (size_t i = 0; i < len; i++) {
        if (velo_ascii_lower((char)a[i]) != velo_ascii_lower((char)b[i])) {
            return false;
        }
    }
    return true;
}

static void velo_advance_line_state(
    const uint8_t *buf,
    size_t from_pos,
    size_t to_pos,
    uint64_t chunk_offset,
    uint64_t *io_line_num,
    uint64_t *io_line_start_abs
) {
    size_t p = from_pos;
    while (p < to_pos) {
        const uint8_t *nl = (const uint8_t *)memchr(buf + p, '\n', to_pos - p);
        if (!nl) break;
        size_t nl_pos = (size_t)(nl - buf);
        (*io_line_num)++;
        *io_line_start_abs = chunk_offset + (uint64_t)nl_pos + 1u;
        p = nl_pos + 1u;
    }
}

static char *velo_extract_line_preview(
    const uint8_t *buf,
    size_t buf_len,
    uint64_t chunk_offset,
    uint64_t line_start_abs,
    size_t match_pos
) {
    size_t lstart = 0;
    if (line_start_abs >= chunk_offset) {
        uint64_t rel = line_start_abs - chunk_offset;
        lstart = (rel <= match_pos) ? (size_t)rel : match_pos;
    } else {
        /* Line started in previous chunk; scan backwards within buf if needed */
        lstart = 0;
    }

    size_t max_scan = buf_len - lstart;
    if (max_scan > VELO_CONTENT_PREVIEW_MAX) {
        max_scan = VELO_CONTENT_PREVIEW_MAX;
    }
    const uint8_t *nl = (const uint8_t *)memchr(buf + lstart, '\n', max_scan);
    size_t plen = nl ? (size_t)(nl - (buf + lstart)) : max_scan;
    if (plen > 0 && buf[lstart + plen - 1u] == '\r') {
        plen--;
    }

    char *preview = (char *)malloc(plen + 1u);
    if (!preview) return NULL;
    if (plen > 0) memcpy(preview, buf + lstart, plen);
    preview[plen] = '\0';
    return preview;
}

static void velo_record_content_match(
    const char *file_path,
    const uint8_t *buf,
    size_t buf_len,
    uint64_t chunk_offset,
    size_t match_pos,
    size_t match_len,
    uint64_t line_num,
    uint64_t line_start_abs,
    size_t max_matches,
    atomic_size_t *shared_match_count,
    VeloMatchVec *out_vec
) {
    size_t prev = atomic_fetch_add_explicit(shared_match_count, 1u, memory_order_relaxed);
    if (prev >= max_matches) {
        return;
    }

    uint64_t byte_off = chunk_offset + (uint64_t)match_pos;
    uint64_t col64 = (byte_off >= line_start_abs) ? (byte_off - line_start_abs) : 0u;
    uint16_t col = (col64 > UINT16_MAX) ? UINT16_MAX : (uint16_t)col64;
    uint16_t mlen = (match_len > UINT16_MAX) ? UINT16_MAX : (uint16_t)match_len;

    char *fp_copy = strdup(file_path);
    char *preview = velo_extract_line_preview(buf, buf_len, chunk_offset, line_start_abs, match_pos);
    if (!fp_copy || !preview) {
        free(fp_copy);
        free(preview);
        return;
    }

    VeloContentMatch m = {
        .file_path = fp_copy,
        .line_number = line_num,
        .byte_offset = byte_off,
        .match_col = col,
        .match_len = mlen,
        .line_preview = preview
    };
    if (!velo_match_vec_push(out_vec, m)) {
        free(fp_copy);
        free(preview);
    }
}

static void velo_search_chunk_literal(
    const char *file_path,
    const uint8_t *buf,
    size_t buf_len,
    size_t search_end,
    uint64_t chunk_offset,
    const uint8_t *pat_folded,
    size_t pat_len,
    const size_t shift[256],
    bool case_sensitive,
    uint64_t *io_line_num,
    uint64_t *io_line_start_abs,
    size_t *io_counted_pos,
    size_t max_matches,
    atomic_size_t *shared_match_count,
    VeloMatchVec *out_vec
) {
    if (search_end < pat_len) return;

    if (pat_len == 1u) {
        uint8x16_t vp0 = vdupq_n_u8(pat_folded[0]);
        size_t pos = 0;
        while (pos + 16u <= search_end) {
            if (atomic_load_explicit(shared_match_count, memory_order_relaxed) >= max_matches) {
                return;
            }
            uint8x16_t v = vld1q_u8(buf + pos);
            if (!case_sensitive) v = velo_neon_ascii_lower(v);
            uint8x16_t eq = vceqq_u8(v, vp0);
            if (vmaxvq_u8(eq) != 0u) {
                uint8_t lanes[16];
                vst1q_u8(lanes, eq);
                for (size_t k = 0; k < 16u; k++) {
                    if (lanes[k] != 0u) {
                        size_t mpos = pos + k;
                        velo_advance_line_state(
                            buf, *io_counted_pos, mpos, chunk_offset,
                            io_line_num, io_line_start_abs);
                        *io_counted_pos = mpos;
                        velo_record_content_match(
                            file_path, buf, buf_len, chunk_offset, mpos, 1u,
                            *io_line_num, *io_line_start_abs, max_matches,
                            shared_match_count, out_vec);
                        if (atomic_load_explicit(shared_match_count, memory_order_relaxed) >= max_matches) {
                            return;
                        }
                    }
                }
            }
            pos += 16u;
        }
        for (; pos < search_end; pos++) {
            uint8_t c = case_sensitive ? buf[pos] : (uint8_t)velo_ascii_lower((char)buf[pos]);
            if (c == pat_folded[0]) {
                velo_advance_line_state(
                    buf, *io_counted_pos, pos, chunk_offset,
                    io_line_num, io_line_start_abs);
                *io_counted_pos = pos;
                velo_record_content_match(
                    file_path, buf, buf_len, chunk_offset, pos, 1u,
                    *io_line_num, *io_line_start_abs, max_matches,
                    shared_match_count, out_vec);
                if (atomic_load_explicit(shared_match_count, memory_order_relaxed) >= max_matches) {
                    return;
                }
            }
        }
        return;
    }

    /* pat_len >= 2: ARM64 NEON vceqq_u8 first/last prefilter + Boyer-Moore-Horspool */
    uint8x16_t v_first = vdupq_n_u8(pat_folded[0]);
    uint8x16_t v_last = vdupq_n_u8(pat_folded[pat_len - 1u]);

    size_t pos = 0;
    size_t min_next_pos = 0;
    while (pos + 16u + pat_len - 1u <= search_end) {
        if (atomic_load_explicit(shared_match_count, memory_order_relaxed) >= max_matches) {
            return;
        }

        uint8x16_t b0 = vld1q_u8(buf + pos);
        uint8x16_t b1 = vld1q_u8(buf + pos + pat_len - 1u);
        if (!case_sensitive) {
            b0 = velo_neon_ascii_lower(b0);
            b1 = velo_neon_ascii_lower(b1);
        }

        uint8x16_t hits = vandq_u8(vceqq_u8(b0, v_first), vceqq_u8(b1, v_last));
        if (vmaxvq_u8(hits) != 0u) {
            uint8_t lanes[16];
            vst1q_u8(lanes, hits);
            for (size_t k = 0; k < 16u; k++) {
                size_t cand = pos + k;
                if (lanes[k] != 0u && cand >= min_next_pos) {
                    if (pat_len <= 2u || velo_bytes_match(
                            buf + cand + 1u, pat_folded + 1u, pat_len - 2u, case_sensitive)) {
                        velo_advance_line_state(
                            buf, *io_counted_pos, cand, chunk_offset,
                            io_line_num, io_line_start_abs);
                        *io_counted_pos = cand;
                        velo_record_content_match(
                            file_path, buf, buf_len, chunk_offset, cand, pat_len,
                            *io_line_num, *io_line_start_abs, max_matches,
                            shared_match_count, out_vec);
                        min_next_pos = cand + pat_len;
                        if (atomic_load_explicit(shared_match_count, memory_order_relaxed) >= max_matches) {
                            return;
                        }
                    }
                }
            }
        }
        pos += 16u;
        if (pos < min_next_pos) {
            pos = min_next_pos;
        }
    }

    /* Scalar Boyer-Moore-Horspool tail */
    while (pos + pat_len <= search_end) {
        if (atomic_load_explicit(shared_match_count, memory_order_relaxed) >= max_matches) {
            return;
        }
        uint8_t last_c = buf[pos + pat_len - 1u];
        uint8_t last_f = case_sensitive ? last_c : (uint8_t)velo_ascii_lower((char)last_c);
        if (last_f == pat_folded[pat_len - 1u] &&
            velo_bytes_match(buf + pos, pat_folded, pat_len - 1u, case_sensitive)) {
            velo_advance_line_state(
                buf, *io_counted_pos, pos, chunk_offset,
                io_line_num, io_line_start_abs);
            *io_counted_pos = pos;
            velo_record_content_match(
                file_path, buf, buf_len, chunk_offset, pos, pat_len,
                *io_line_num, *io_line_start_abs, max_matches,
                shared_match_count, out_vec);
            pos += pat_len;
        } else {
            pos += shift[last_c];
        }
    }
}

static void velo_search_chunk_regex(
    const char *file_path,
    const uint8_t *buf,
    size_t scan_len,
    uint64_t chunk_offset,
    const regex_t *re,
    uint64_t *io_line_num,
    uint64_t *io_line_start_abs,
    size_t max_matches,
    atomic_size_t *shared_match_count,
    VeloMatchVec *out_vec
) {
    size_t line_pos = 0;
    while (line_pos < scan_len) {
        if (atomic_load_explicit(shared_match_count, memory_order_relaxed) >= max_matches) {
            return;
        }

        const uint8_t *nl = (const uint8_t *)memchr(buf + line_pos, '\n', scan_len - line_pos);
        size_t line_end = nl ? (size_t)(nl - buf) : scan_len;
        size_t line_len = line_end - line_pos;
        if (line_len > 0 && buf[line_pos + line_len - 1u] == '\r') {
            line_len--;
        }

        if (line_len > 0) {
            regmatch_t pmatch[1];
            pmatch[0].rm_so = 0;
            pmatch[0].rm_eo = (regoff_t)line_len;
            int eflags = REG_STARTEND;

            while (pmatch[0].rm_so <= (regoff_t)line_len) {
                if (regexec(re, (const char *)(buf + line_pos), 1u, pmatch, eflags) != 0) {
                    break;
                }
                size_t moff = line_pos + (size_t)pmatch[0].rm_so;
                size_t mlen = (size_t)(pmatch[0].rm_eo - pmatch[0].rm_so);
                if (mlen > 0) {
                    velo_record_content_match(
                        file_path, buf, scan_len, chunk_offset, moff, mlen,
                        *io_line_num, *io_line_start_abs, max_matches,
                        shared_match_count, out_vec);
                    if (atomic_load_explicit(shared_match_count, memory_order_relaxed) >= max_matches) {
                        return;
                    }
                }
                regoff_t next_so = (pmatch[0].rm_eo > pmatch[0].rm_so)
                    ? pmatch[0].rm_eo
                    : (pmatch[0].rm_so + 1);
                if (next_so >= (regoff_t)line_len) break;
                pmatch[0].rm_so = next_so;
                pmatch[0].rm_eo = (regoff_t)line_len;
                eflags = REG_STARTEND | REG_NOTBOL;
            }
        }

        if (nl) {
            (*io_line_num)++;
            *io_line_start_abs = chunk_offset + (uint64_t)line_end + 1u;
            line_pos = line_end + 1u;
        } else {
            break;
        }
    }
}

static void velo_search_single_file(
    const VeloFileItem *item,
    const uint8_t *pat_folded,
    size_t pat_len,
    const size_t shift[256],
    bool use_regex,
    bool case_sensitive,
    const regex_t *re,
    size_t page_size,
    bool stop_after_first,
    size_t max_matches,
    const volatile int *cancel_flag,
    atomic_size_t *shared_match_count,
    VeloMatchVec *out_vec,
    size_t *out_scanned,
    size_t *out_skipped_dataless,
    size_t *out_skipped_binary
) {
    if ((cancel_flag && *cancel_flag != 0) ||
        atomic_load_explicit(shared_match_count, memory_order_relaxed) >= max_matches) {
        return;
    }

    /* Safety pre-check BEFORE open(): never touch SF_DATALESS iCloud stubs or blocking FIFOs/devices */
    struct stat lst;
    if (lstat(item->path, &lst) != 0) return;
    if ((lst.st_flags & SF_DATALESS) != 0) {
        (*out_skipped_dataless)++;
        return;
    }
    if (!S_ISREG(lst.st_mode)) {
        return;
    }

    int fd = open(item->path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return;

    struct stat st;
    if (fstat(fd, &st) != 0) {
        close(fd);
        return;
    }
    if ((st.st_flags & SF_DATALESS) != 0) {
        (*out_skipped_dataless)++;
        close(fd);
        return;
    }
    if (!S_ISREG(st.st_mode)) {
        close(fd);
        return;
    }

    size_t initial_vec_count = out_vec->count;

    uint64_t file_size = (uint64_t)st.st_size;
    if (file_size == 0u) {
        (*out_scanned)++;
        close(fd);
        return;
    }

    uint64_t cursor = 0;
    uint64_t line_num = 1u;
    uint64_t line_start_abs = 0u;
    bool binary_checked = false;
    bool counted_scan = false;

    while (cursor < file_size) {
        if ((cancel_flag && *cancel_flag != 0) ||
            atomic_load_explicit(shared_match_count, memory_order_relaxed) >= max_matches) {
            break;
        }
        if (stop_after_first && out_vec->count > initial_vec_count) {
            break;
        }

        uint64_t map_off = (cursor / (uint64_t)page_size) * (uint64_t)page_size;
        size_t head_skip = (size_t)(cursor - map_off);
        uint64_t rem = file_size - cursor;
        size_t chunk_len = (rem > (uint64_t)VELO_CONTENT_CHUNK_BYTES)
            ? (size_t)VELO_CONTENT_CHUNK_BYTES
            : (size_t)rem;
        size_t map_len = chunk_len + head_skip;

        bool used_mmap = true;
        void *mapped = mmap(NULL, map_len, PROT_READ, MAP_PRIVATE, fd, (off_t)map_off);
        uint8_t *heap_buf = NULL;
        const uint8_t *buf = NULL;

        if (mapped == MAP_FAILED) {
            used_mmap = false;
            heap_buf = (uint8_t *)malloc(chunk_len);
            if (!heap_buf) break;
            size_t total_read = 0;
            while (total_read < chunk_len) {
                ssize_t r = pread(
                    fd,
                    heap_buf + total_read,
                    chunk_len - total_read,
                    (off_t)(cursor + total_read));
                if (r <= 0) {
                    if (r < 0 && errno == EINTR) continue;
                    break;
                }
                total_read += (size_t)r;
            }
            if (total_read == 0) {
                free(heap_buf);
                break;
            }
            chunk_len = total_read;
            buf = heap_buf;
        } else {
            madvise(mapped, map_len, MADV_SEQUENTIAL);
            buf = (const uint8_t *)mapped + head_skip;
        }

        if (!binary_checked) {
            binary_checked = true;
            size_t probe = (chunk_len < VELO_CONTENT_BINARY_PROBE)
                ? chunk_len
                : (size_t)VELO_CONTENT_BINARY_PROBE;
            if (velo_buffer_has_nul_neon(buf, probe)) {
                (*out_skipped_binary)++;
                if (used_mmap) munmap(mapped, map_len);
                else free(heap_buf);
                close(fd);
                return;
            }
        }

        if (!counted_scan) {
            (*out_scanned)++;
            counted_scan = true;
        }

        bool is_last_chunk = (cursor + chunk_len >= file_size);
        size_t scan_end = chunk_len;

        if (!is_last_chunk) {
            /* Align chunk boundary to last newline so lines and matches never split */
            const uint8_t *last_nl = NULL;
            for (size_t p = chunk_len; p > 0; p--) {
                if (buf[p - 1u] == '\n') {
                    last_nl = &buf[p - 1u];
                    break;
                }
            }
            if (last_nl != NULL && (size_t)(last_nl - buf) + 1u > pat_len) {
                scan_end = (size_t)(last_nl - buf) + 1u;
            } else if (!use_regex && chunk_len > pat_len) {
                scan_end = chunk_len - (pat_len - 1u);
            }
        }

        size_t chunk_max = max_matches;
        if (stop_after_first) {
            /* Only need 1 match for this file; cap local check cleanly */
            if (out_vec->count > initial_vec_count) {
                if (used_mmap) munmap(mapped, map_len);
                else free(heap_buf);
                break;
            }
        }

        if (use_regex) {
            velo_search_chunk_regex(
                item->path,
                buf,
                scan_end,
                cursor,
                re,
                &line_num,
                &line_start_abs,
                chunk_max,
                shared_match_count,
                out_vec);
        } else {
            size_t counted_pos = 0;
            velo_search_chunk_literal(
                item->path,
                buf,
                chunk_len,
                scan_end,
                cursor,
                pat_folded,
                pat_len,
                shift,
                case_sensitive,
                &line_num,
                &line_start_abs,
                &counted_pos,
                chunk_max,
                shared_match_count,
                out_vec);
            if (!stop_after_first || out_vec->count == initial_vec_count) {
                velo_advance_line_state(
                    buf, counted_pos, scan_end, cursor, &line_num, &line_start_abs);
            }
        }

        if (used_mmap) munmap(mapped, map_len);
        else free(heap_buf);

        if (stop_after_first && out_vec->count > initial_vec_count) {
            /* Trim extra matches from this chunk beyond first match for this file */
            while (out_vec->count > initial_vec_count + 1u) {
                out_vec->count--;
                free(out_vec->items[out_vec->count].file_path);
                free(out_vec->items[out_vec->count].line_preview);
                atomic_fetch_sub_explicit(shared_match_count, 1u, memory_order_relaxed);
            }
            break;
        }

        cursor += scan_end;
    }

    close(fd);
}

static int velo_content_search_filelist_internal(
    const VeloFileList *files,
    size_t pre_skipped_dataless,
    const char *pattern,
    bool use_regex,
    bool case_sensitive,
    bool stop_after_first_match_per_file,
    size_t max_matches,
    const volatile int *cancel_flag,
    uint64_t t_start,
    VeloContentResults *out_results
) {
    out_results->files_skipped_dataless = pre_skipped_dataless;

    if (files->count == 0) {
        uint64_t t_end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        out_results->elapsed_ms = (double)(t_end - t_start) / 1e6;
        return 0;
    }

    int reg_flags = REG_EXTENDED | (case_sensitive ? 0 : REG_ICASE);
#ifdef REG_ENHANCED
    reg_flags |= REG_ENHANCED;
#endif
    if (use_regex) {
        regex_t test_re;
        if (regcomp(&test_re, pattern, reg_flags) != 0) {
            return -EINVAL;
        }
        regfree(&test_re);
    }

    size_t pat_len = strlen(pattern);
    uint8_t *pat_folded = (uint8_t *)malloc(pat_len);
    if (!pat_folded) {
        return -ENOMEM;
    }
    for (size_t i = 0; i < pat_len; i++) {
        pat_folded[i] = case_sensitive
            ? (uint8_t)pattern[i]
            : (uint8_t)velo_ascii_lower(pattern[i]);
    }

    size_t shift_table[256];
    for (size_t i = 0; i < 256u; i++) {
        shift_table[i] = pat_len;
    }
    if (pat_len >= 2u) {
        for (size_t i = 0; i < pat_len - 1u; i++) {
            size_t s = pat_len - 1u - i;
            if (case_sensitive) {
                shift_table[(uint8_t)pattern[i]] = s;
            } else {
                uint8_t lo = (uint8_t)velo_ascii_lower(pattern[i]);
                uint8_t hi = (lo >= 'a' && lo <= 'z') ? (uint8_t)(lo - 32u) : lo;
                shift_table[lo] = s;
                shift_table[hi] = s;
            }
        }
    }

    int psz = getpagesize();
    size_t page_size = (psz > 0) ? (size_t)psz : 16384u;

    size_t n_workers = (files->count < 8u) ? files->count : 8u;
    if (files->count == 1u) n_workers = 1u;

    VeloMatchVec *worker_vecs = (VeloMatchVec *)calloc(n_workers, sizeof(VeloMatchVec));
    size_t *worker_scanned = (size_t *)calloc(n_workers, sizeof(size_t));
    size_t *worker_dataless = (size_t *)calloc(n_workers, sizeof(size_t));
    size_t *worker_binary = (size_t *)calloc(n_workers, sizeof(size_t));
    if (!worker_vecs || !worker_scanned || !worker_dataless || !worker_binary) {
        free(worker_vecs);
        free(worker_scanned);
        free(worker_dataless);
        free(worker_binary);
        free(pat_folded);
        return -ENOMEM;
    }

    atomic_size_t shared_match_count = 0;
    atomic_size_t *match_counter_ptr = &shared_match_count;
    const VeloFileItem *items_ptr = files->items;
    size_t total_files = files->count;
    const size_t *shift_ptr = shift_table;

    dispatch_apply(n_workers, DISPATCH_APPLY_AUTO, ^(size_t w) {
        regex_t local_re;
        bool re_ready = false;
        if (use_regex) {
            if (regcomp(&local_re, pattern, reg_flags) == 0) {
                re_ready = true;
            } else {
                return;
            }
        }

        for (size_t idx = w; idx < total_files; idx += n_workers) {
            if ((cancel_flag && *cancel_flag != 0) ||
                atomic_load_explicit(match_counter_ptr, memory_order_relaxed) >= max_matches) {
                break;
            }
            velo_search_single_file(
                &items_ptr[idx],
                pat_folded,
                pat_len,
                shift_ptr,
                use_regex,
                case_sensitive,
                re_ready ? &local_re : NULL,
                page_size,
                stop_after_first_match_per_file,
                max_matches,
                cancel_flag,
                match_counter_ptr,
                &worker_vecs[w],
                &worker_scanned[w],
                &worker_dataless[w],
                &worker_binary[w]);
        }

        if (re_ready) {
            regfree(&local_re);
        }
    });

    size_t total_collected = 0;
    for (size_t w = 0; w < n_workers; w++) {
        out_results->files_scanned += worker_scanned[w];
        out_results->files_skipped_dataless += worker_dataless[w];
        out_results->files_skipped_binary += worker_binary[w];
        total_collected += worker_vecs[w].count;
    }

    if (total_collected > max_matches) {
        total_collected = max_matches;
    }

    if (total_collected > 0) {
        out_results->matches = (VeloContentMatch *)calloc(total_collected, sizeof(VeloContentMatch));
        if (!out_results->matches) {
            for (size_t w = 0; w < n_workers; w++) velo_match_vec_free_items(&worker_vecs[w]);
            free(worker_vecs);
            free(worker_scanned);
            free(worker_dataless);
            free(worker_binary);
            free(pat_folded);
            return -ENOMEM;
        }

        size_t out_idx = 0;
        for (size_t w = 0; w < n_workers && out_idx < total_collected; w++) {
            for (size_t k = 0; k < worker_vecs[w].count; k++) {
                if (out_idx < total_collected) {
                    out_results->matches[out_idx++] = worker_vecs[w].items[k];
                } else {
                    free(worker_vecs[w].items[k].file_path);
                    free(worker_vecs[w].items[k].line_preview);
                }
            }
            free(worker_vecs[w].items);
            worker_vecs[w].items = NULL;
            worker_vecs[w].count = 0;
        }
        for (size_t w = 0; w < n_workers; w++) {
            if (worker_vecs[w].items != NULL) {
                velo_match_vec_free_items(&worker_vecs[w]);
            }
        }
        out_results->count = out_idx;
    } else {
        for (size_t w = 0; w < n_workers; w++) {
            velo_match_vec_free_items(&worker_vecs[w]);
        }
    }

    free(worker_vecs);
    free(worker_scanned);
    free(worker_dataless);
    free(worker_binary);
    free(pat_folded);

    uint64_t t_end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    out_results->elapsed_ms = (double)(t_end - t_start) / 1e6;
    return 0;
}

int velo_content_search_files(
    const char *const *file_paths,
    size_t file_count,
    const char *pattern,
    bool use_regex,
    bool case_sensitive,
    bool stop_after_first_match_per_file,
    size_t max_matches,
    const volatile int *cancel_flag,
    VeloContentResults *out_results
) {
    if (!out_results) return -EINVAL;
    memset(out_results, 0, sizeof(*out_results));
    if (!pattern || pattern[0] == '\0') return -EINVAL;

    uint64_t t_start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    if (max_matches == 0 || !file_paths || file_count == 0) {
        uint64_t t_end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        out_results->elapsed_ms = (double)(t_end - t_start) / 1e6;
        return 0;
    }

    VeloFileList files = {0};
    files.items = (VeloFileItem *)calloc(file_count, sizeof(VeloFileItem));
    if (!files.items) return -ENOMEM;
    files.cap = file_count;
    for (size_t i = 0; i < file_count; i++) {
        if (!file_paths[i] || file_paths[i][0] == '\0') continue;
        char *dup = strdup(file_paths[i]);
        if (!dup) {
            velo_file_list_free(&files);
            return -ENOMEM;
        }
        files.items[files.count++] = (VeloFileItem){ .path = dup, .size = 0 };
    }

    int rc = velo_content_search_filelist_internal(
        &files,
        0u,
        pattern,
        use_regex,
        case_sensitive,
        stop_after_first_match_per_file,
        max_matches,
        cancel_flag,
        t_start,
        out_results
    );
    velo_file_list_free(&files);
    return rc;
}

bool velo_file_is_text_probe(const char *path) {
    if (!path || path[0] == '\0') return false;
    struct stat st;
    if (lstat(path, &st) != 0) return false;
    if ((st.st_flags & SF_DATALESS) != 0) return false;
    if (!S_ISREG(st.st_mode)) return false;
    if (st.st_size == 0) return true;

    int fd = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC);
    if (fd < 0) return false;
    uint8_t buf[VELO_CONTENT_BINARY_PROBE];
    ssize_t n = read(fd, buf, sizeof(buf));
    close(fd);
    if (n <= 0) return n == 0;
    if (velo_buffer_has_nul_neon(buf, (size_t)n)) return false;

    /* Count non-printable control characters (excluding tab, LF, CR, FF, ESC) */
    size_t ctrl = 0;
    for (ssize_t i = 0; i < n; i++) {
        uint8_t b = buf[i];
        if (b < 0x20u && b != '\t' && b != '\n' && b != '\r' && b != '\f' && b != 0x1Bu) {
            ctrl++;
        }
    }
    return (ctrl * 20u) <= (size_t)n; /* <= 5% control chars */
}

int velo_content_search(
    const char *root_or_file,
    const char *pattern,
    bool use_regex,
    bool case_sensitive,
    size_t max_matches,
    VeloContentResults *out_results
) {
    if (!out_results) return -EINVAL;
    memset(out_results, 0, sizeof(*out_results));

    if (!root_or_file || !pattern || pattern[0] == '\0') {
        return -EINVAL;
    }

    uint64_t t_start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);

    if (max_matches == 0) {
        uint64_t t_end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        out_results->elapsed_ms = (double)(t_end - t_start) / 1e6;
        return 0;
    }

    int reg_flags = REG_EXTENDED | (case_sensitive ? 0 : REG_ICASE);
#ifdef REG_ENHANCED
    reg_flags |= REG_ENHANCED;
#endif
    if (use_regex) {
        regex_t test_re;
        if (regcomp(&test_re, pattern, reg_flags) != 0) {
            return -EINVAL;
        }
        regfree(&test_re);
    }

    VeloFileList files = {0};
    size_t skipped_dataless = 0;
    int rc = velo_collect_files(root_or_file, &files, &skipped_dataless);
    if (rc != 0) {
        velo_file_list_free(&files);
        return rc;
    }

    rc = velo_content_search_filelist_internal(
        &files,
        skipped_dataless,
        pattern,
        use_regex,
        case_sensitive,
        false,
        max_matches,
        NULL,
        t_start,
        out_results
    );
    velo_file_list_free(&files);
    return rc;
}

void velo_content_results_free(VeloContentResults *results) {
    if (!results) return;
    for (size_t i = 0; i < results->count; i++) {
        free(results->matches[i].file_path);
        free(results->matches[i].line_preview);
    }
    free(results->matches);
    memset(results, 0, sizeof(*results));
}
