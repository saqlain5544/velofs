#include "../include/velocore_abi.h"
#include "velo_internal.h"

#include <arm_neon.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

#define VELO_TEXT_MAX_WINDOW_BYTES (4u * 1024u * 1024u)
#define VELO_TEXT_BINARY_PROBE     4096u
#define VELO_TEXT_DEFAULT_LINES    262144u
#define VELO_HEX_DEFAULT_SCAN      (4u * 1024u * 1024u)
#define VELO_HEX_MAX_SCAN          (16u * 1024u * 1024u)

typedef struct {
    void  *base;
    size_t len;
} VeloTextMapHandle;

VeloFileKind velo_preview_classify(const char *path, int *out_errno, uint64_t *out_size) {
    return velo_stat_classify(path, out_errno, out_size, NULL, NULL);
}

static bool velo_safe_open_regular_rdonly(
    const char *path,
    VeloFileKind *out_kind,
    int *out_errno,
    uint64_t *out_size,
    int *out_fd
) {
    *out_fd = -1;
    int err = 0;
    uint64_t size = 0;
    uint32_t flags = 0;
    VeloFileKind kind = velo_stat_classify(path, &err, &size, &flags, NULL);

    if (kind == VELO_KIND_CLOUD_DATALESS) {
        *out_kind = kind;
        *out_errno = err ? err : EAGAIN;
        *out_size = size;
        return false;
    }
    if (kind == VELO_KIND_SPECIAL_DEVICE) {
        *out_kind = kind;
        *out_errno = err ? err : ENXIO;
        *out_size = size;
        return false;
    }
    if (kind == VELO_KIND_PERMISSION_DENIED) {
        *out_kind = kind;
        *out_errno = err ? err : EACCES;
        *out_size = size;
        return false;
    }
    if (kind == VELO_KIND_DIRECTORY) {
        *out_kind = kind;
        *out_errno = err ? err : EISDIR;
        *out_size = size;
        return false;
    }
    if (kind == VELO_KIND_NOT_FOUND || kind == VELO_KIND_UNKNOWN) {
        *out_kind = kind;
        *out_errno = err ? err : ENOENT;
        *out_size = size;
        return false;
    }

    if (kind == VELO_KIND_SYMLINK) {
        if (flags & VELO_FLAG_BROKEN_LINK) {
            *out_kind = VELO_KIND_SYMLINK;
            *out_errno = ENOENT;
            *out_size = 0;
            return false;
        }
        struct stat tst;
        if (stat(path, &tst) != 0) {
            int serr = errno;
            *out_kind = (serr == EACCES || serr == EPERM) ? VELO_KIND_PERMISSION_DENIED : VELO_KIND_NOT_FOUND;
            *out_errno = serr;
            *out_size = 0;
            return false;
        }
        if (tst.st_flags & SF_DATALESS) {
            *out_kind = VELO_KIND_CLOUD_DATALESS;
            *out_errno = EAGAIN;
            *out_size = (uint64_t)tst.st_size;
            return false;
        }
        if (S_ISDIR(tst.st_mode)) {
            *out_kind = VELO_KIND_DIRECTORY;
            *out_errno = EISDIR;
            *out_size = (uint64_t)tst.st_size;
            return false;
        }
        if (S_ISFIFO(tst.st_mode) || S_ISCHR(tst.st_mode) || S_ISBLK(tst.st_mode) || S_ISSOCK(tst.st_mode)) {
            *out_kind = VELO_KIND_SPECIAL_DEVICE;
            *out_errno = ENXIO;
            *out_size = (uint64_t)tst.st_size;
            return false;
        }
        if (!S_ISREG(tst.st_mode)) {
            *out_kind = VELO_KIND_UNKNOWN;
            *out_errno = EINVAL;
            *out_size = 0;
            return false;
        }
        size = (tst.st_size > 0) ? (uint64_t)tst.st_size : 0ULL;
    }

    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) {
        int oerr = errno;
        *out_kind = (oerr == EACCES || oerr == EPERM) ? VELO_KIND_PERMISSION_DENIED : VELO_KIND_NOT_FOUND;
        *out_errno = oerr;
        *out_size = size;
        return false;
    }

    struct stat fst;
    if (fstat(fd, &fst) != 0) {
        int ferr = errno;
        close(fd);
        *out_kind = VELO_KIND_UNKNOWN;
        *out_errno = ferr;
        *out_size = size;
        return false;
    }

    if (fst.st_flags & SF_DATALESS) {
        close(fd);
        *out_kind = VELO_KIND_CLOUD_DATALESS;
        *out_errno = EAGAIN;
        *out_size = (fst.st_size > 0) ? (uint64_t)fst.st_size : 0ULL;
        return false;
    }
    if (!S_ISREG(fst.st_mode)) {
        close(fd);
        *out_kind = S_ISDIR(fst.st_mode) ? VELO_KIND_DIRECTORY : VELO_KIND_SPECIAL_DEVICE;
        *out_errno = S_ISDIR(fst.st_mode) ? EISDIR : ENXIO;
        *out_size = 0;
        return false;
    }

    *out_kind = VELO_KIND_REGULAR;
    *out_errno = 0;
    *out_size = (fst.st_size > 0) ? (uint64_t)fst.st_size : 0ULL;
    *out_fd = fd;
    return true;
}

static bool velo_neon_has_nul(const uint8_t *buf, size_t len) {
    size_t i = 0;
    uint8x16_t zero = vdupq_n_u8(0);
    while (i + 16u <= len) {
        uint8x16_t v = vld1q_u8(buf + i);
        uint8x16_t eq = vceqq_u8(v, zero);
        if (vmaxvq_u8(eq) != 0) {
            return true;
        }
        i += 16u;
    }
    while (i < len) {
        if (buf[i] == 0) return true;
        i++;
    }
    return false;
}

static void velo_identify_magic(const uint8_t *buf, size_t len, bool is_binary, char out_desc[128]) {
    if (len == 0) {
        snprintf(out_desc, 128, "Empty file");
        return;
    }
    if (len >= 4 && memcmp(buf, "%PDF", 4) == 0) {
        snprintf(out_desc, 128, "PDF Document");
    } else if (len >= 8 && memcmp(buf, "\x89PNG\r\n\x1a\n", 8) == 0) {
        snprintf(out_desc, 128, "PNG Image");
    } else if (len >= 3 && buf[0] == 0xFF && buf[1] == 0xD8 && buf[2] == 0xFF) {
        snprintf(out_desc, 128, "JPEG Image");
    } else if (len >= 6 && (memcmp(buf, "GIF87a", 6) == 0 || memcmp(buf, "GIF89a", 6) == 0)) {
        snprintf(out_desc, 128, "GIF Image");
    } else if (len >= 12 && memcmp(buf, "RIFF", 4) == 0 && memcmp(buf + 8, "WEBP", 4) == 0) {
        snprintf(out_desc, 128, "WebP Image");
    } else if (len >= 16 && memcmp(buf, "SQLite format 3\0", 16) == 0) {
        snprintf(out_desc, 128, "SQLite 3 Database");
    } else if (len >= 4 && memcmp(buf, "PAR1", 4) == 0) {
        snprintf(out_desc, 128, "Apache Parquet");
    } else if (len >= 4 && memcmp(buf, "PK\x03\x04", 4) == 0) {
        snprintf(out_desc, 128, "ZIP Archive");
    } else if (len >= 2 && buf[0] == 0x1F && buf[1] == 0x8B) {
        snprintf(out_desc, 128, "GZIP Compressed");
    } else if (len >= 3 && memcmp(buf, "BZh", 3) == 0) {
        snprintf(out_desc, 128, "BZIP2 Compressed");
    } else if (len >= 4 && memcmp(buf, "xar!", 4) == 0) {
        snprintf(out_desc, 128, "XAR / PKG Archive");
    } else if (len >= 4) {
        uint32_t m32;
        memcpy(&m32, buf, 4);
        if (m32 == 0xFEEDFACEu || m32 == 0xFEEDFACFu || m32 == 0xCAFEBABEu || m32 == 0xBEBAFECA) {
            snprintf(out_desc, 128, "Mach-O Binary");
            return;
        }
        if (m32 == 0x464C457Fu) {
            snprintf(out_desc, 128, "ELF Binary");
            return;
        }
        if (len >= 3 && buf[0] == 0xEF && buf[1] == 0xBB && buf[2] == 0xBF) {
            snprintf(out_desc, 128, "UTF-8 Text (BOM)");
        } else if (len >= 2 && ((buf[0] == 0xFF && buf[1] == 0xFE) || (buf[0] == 0xFE && buf[1] == 0xFF))) {
            snprintf(out_desc, 128, "UTF-16 Text (BOM)");
        } else if (is_binary) {
            snprintf(out_desc, 128, "Binary Data");
        } else {
            snprintf(out_desc, 128, "UTF-8 / ASCII Text");
        }
    } else {
        snprintf(out_desc, 128, is_binary ? "Binary Data" : "UTF-8 / ASCII Text");
    }
}

static uint16_t velo_neon_movemask_u8(uint8x16_t cmp) {
    static const uint8_t k_weights[16] = {
        0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80,
        0x01, 0x02, 0x04, 0x08, 0x10, 0x20, 0x40, 0x80
    };
    uint8x16_t w = vld1q_u8(k_weights);
    uint8x16_t masked = vandq_u8(cmp, w);
    uint8x8_t lo = vget_low_u8(masked);
    uint8x8_t hi = vget_high_u8(masked);
    uint8_t lo_sum = vaddv_u8(lo);
    uint8_t hi_sum = vaddv_u8(hi);
    return (uint16_t)lo_sum | ((uint16_t)hi_sum << 8);
}

static size_t velo_scan_newlines_neon(
    const uint8_t *data,
    size_t len,
    size_t max_lines,
    uint64_t **out_offsets
) {
    if (len == 0 || max_lines == 0) {
        *out_offsets = NULL;
        return 0;
    }

    size_t cap = (max_lines < 4096u) ? max_lines : 4096u;
    uint64_t *offsets = (uint64_t *)malloc(cap * sizeof(uint64_t));
    if (!offsets) {
        *out_offsets = NULL;
        return 0;
    }

    size_t count = 0;
    offsets[count++] = 0; /* First line starts at window offset 0 */

    uint8x16_t nl = vdupq_n_u8((uint8_t)'\n');
    size_t i = 0;

    while (i + 16u <= len && count < max_lines) {
        uint8x16_t chunk = vld1q_u8(data + i);
        uint8x16_t eq = vceqq_u8(chunk, nl);
        if (vmaxvq_u8(eq) != 0) {
            uint16_t mask = velo_neon_movemask_u8(eq);
            while (mask != 0 && count < max_lines) {
                int bit = __builtin_ctz((unsigned)mask);
                uint64_t next_off = (uint64_t)(i + (size_t)bit + 1u);
                if (next_off < len) {
                    if (count == cap) {
                        size_t new_cap = cap * 2u;
                        if (new_cap > max_lines) new_cap = max_lines;
                        uint64_t *grown = (uint64_t *)realloc(offsets, new_cap * sizeof(uint64_t));
                        if (!grown) {
                            *out_offsets = offsets;
                            return count;
                        }
                        offsets = grown;
                        cap = new_cap;
                    }
                    offsets[count++] = next_off;
                }
                mask &= (uint16_t)(mask - 1u);
            }
        }
        i += 16u;
    }

    while (i < len && count < max_lines) {
        if (data[i] == (uint8_t)'\n') {
            uint64_t next_off = (uint64_t)(i + 1u);
            if (next_off < len) {
                if (count == cap) {
                    size_t new_cap = cap * 2u;
                    if (new_cap > max_lines) new_cap = max_lines;
                    uint64_t *grown = (uint64_t *)realloc(offsets, new_cap * sizeof(uint64_t));
                    if (!grown) {
                        *out_offsets = offsets;
                        return count;
                    }
                    offsets = grown;
                    cap = new_cap;
                }
                offsets[count++] = next_off;
            }
        }
        i++;
    }

    *out_offsets = offsets;
    return count;
}

int velo_text_open_window(
    const char *path,
    uint64_t offset,
    size_t max_window_bytes,
    size_t max_lines,
    VeloTextWindow *out_win
) {
    if (!out_win) return -EINVAL;
    memset(out_win, 0, sizeof(*out_win));

    if (!path || !*path) {
        out_win->kind = VELO_KIND_NOT_FOUND;
        out_win->error_code = EINVAL;
        return -EINVAL;
    }

    VeloFileKind kind = VELO_KIND_UNKNOWN;
    int err = 0;
    uint64_t file_size = 0;
    int fd = -1;

    if (!velo_safe_open_regular_rdonly(path, &kind, &err, &file_size, &fd)) {
        out_win->kind = kind;
        out_win->error_code = err;
        out_win->file_size = file_size;
        return -(err ? err : EACCES);
    }

    out_win->kind = VELO_KIND_REGULAR;
    out_win->file_size = file_size;

    if (file_size == 0 || offset >= file_size) {
        close(fd);
        out_win->window_offset = (offset > file_size) ? file_size : offset;
        out_win->window_len = 0;
        out_win->truncated = false;
        snprintf(out_win->magic_desc, sizeof(out_win->magic_desc),
                 file_size == 0 ? "Empty file" : "End of file");
        return 0;
    }

    if (max_window_bytes == 0 || max_window_bytes > VELO_TEXT_MAX_WINDOW_BYTES) {
        max_window_bytes = VELO_TEXT_MAX_WINDOW_BYTES;
    }
    if (max_lines == 0) {
        max_lines = VELO_TEXT_DEFAULT_LINES;
    }

    uint64_t remaining = file_size - offset;
    size_t req_len = (remaining < (uint64_t)max_window_bytes) ? (size_t)remaining : max_window_bytes;

    long ps = sysconf(_SC_PAGESIZE);
    size_t page_size = (ps > 0) ? (size_t)ps : 4096u;
    uint64_t page_mask = (uint64_t)page_size - 1ULL;
    uint64_t aligned_offset = offset & ~page_mask;
    size_t lead_pad = (size_t)(offset - aligned_offset);
    size_t map_len = lead_pad + req_len;

    void *raw_map = mmap(NULL, map_len, PROT_READ, MAP_PRIVATE, fd, (off_t)aligned_offset);
    int mmap_err = errno;
    close(fd);

    if (raw_map == MAP_FAILED) {
        out_win->error_code = mmap_err ? mmap_err : ENOMEM;
        return -(out_win->error_code);
    }

    VeloTextMapHandle *handle = (VeloTextMapHandle *)malloc(sizeof(VeloTextMapHandle));
    if (!handle) {
        munmap(raw_map, map_len);
        out_win->error_code = ENOMEM;
        return -ENOMEM;
    }
    handle->base = raw_map;
    handle->len = map_len;

    const uint8_t *view_ptr = (const uint8_t *)raw_map + lead_pad;
    out_win->_internal_map = handle;
    out_win->data = (const char *)view_ptr;
    out_win->window_offset = offset;
    out_win->window_len = req_len;
    out_win->truncated = (offset + (uint64_t)req_len < file_size);

    size_t probe_len = (req_len < VELO_TEXT_BINARY_PROBE) ? req_len : VELO_TEXT_BINARY_PROBE;
    out_win->is_binary = velo_neon_has_nul(view_ptr, probe_len);
    velo_identify_magic(view_ptr, probe_len, out_win->is_binary, out_win->magic_desc);

    out_win->line_count = velo_scan_newlines_neon(view_ptr, req_len, max_lines, &out_win->line_offsets);
    return 0;
}

void velo_text_window_free(VeloTextWindow *win) {
    if (!win) return;
    if (win->_internal_map) {
        VeloTextMapHandle *handle = (VeloTextMapHandle *)win->_internal_map;
        if (handle->base && handle->len > 0) {
            munmap(handle->base, handle->len);
        }
        free(handle);
    }
    free(win->line_offsets);
    memset(win, 0, sizeof(*win));
}

/* =========================================================================
 * CSV / TSV / JSONL Parser & Type Inference
 * ========================================================================= */

typedef struct {
    char  **items;
    size_t  count;
    size_t  cap;
} VeloStrList;

static bool velo_str_list_push(VeloStrList *list, const char *s, size_t len) {
    if (list->count == list->cap) {
        size_t ncap = (list->cap == 0) ? 16u : (list->cap * 2u);
        char **grown = (char **)realloc(list->items, ncap * sizeof(char *));
        if (!grown) return false;
        list->items = grown;
        list->cap = ncap;
    }
    char *copy = (char *)malloc(len + 1u);
    if (!copy) return false;
    if (len > 0) memcpy(copy, s, len);
    copy[len] = '\0';
    list->items[list->count++] = copy;
    return true;
}

static void velo_str_list_free(VeloStrList *list) {
    for (size_t i = 0; i < list->count; i++) {
        free(list->items[i]);
    }
    free(list->items);
    list->items = NULL;
    list->count = 0;
    list->cap = 0;
}

static bool velo_is_int_str(const char *s) {
    if (!s || !*s) return false;
    size_t i = 0;
    if (s[0] == '+' || s[0] == '-') i++;
    if (!isdigit((unsigned char)s[i])) return false;
    while (s[i]) {
        if (!isdigit((unsigned char)s[i])) return false;
        i++;
    }
    return true;
}

static bool velo_is_float_str(const char *s) {
    if (!s || !*s) return false;
    char *end = NULL;
    errno = 0;
    (void)strtod(s, &end);
    return end != s && *end == '\0' && errno == 0;
}

static bool velo_is_bool_str(const char *s) {
    if (!s || !*s) return false;
    return strcasecmp(s, "true") == 0 || strcasecmp(s, "false") == 0;
}

static bool velo_is_date_str(const char *s) {
    if (!s) return false;
    size_t len = strlen(s);
    if (len < 10) return false;
    /* YYYY-MM-DD or YYYY/MM/DD */
    return isdigit((unsigned char)s[0]) && isdigit((unsigned char)s[1]) &&
           isdigit((unsigned char)s[2]) && isdigit((unsigned char)s[3]) &&
           (s[4] == '-' || s[4] == '/') &&
           isdigit((unsigned char)s[5]) && isdigit((unsigned char)s[6]) &&
           (s[7] == '-' || s[7] == '/') &&
           isdigit((unsigned char)s[8]) && isdigit((unsigned char)s[9]);
}

static char *velo_infer_col_type(char *const *cells, size_t row_count, size_t col_idx, size_t col_count) {
    bool seen = false;
    bool all_int = true;
    bool all_float = true;
    bool all_bool = true;
    bool all_date = true;

    for (size_t r = 0; r < row_count; r++) {
        const char *val = cells[r * col_count + col_idx];
        if (!val || val[0] == '\0' || strcmp(val, "null") == 0 || strcmp(val, "NULL") == 0) {
            continue;
        }
        seen = true;
        if (all_int && !velo_is_int_str(val)) all_int = false;
        if (all_float && !velo_is_float_str(val)) all_float = false;
        if (all_bool && !velo_is_bool_str(val)) all_bool = false;
        if (all_date && !velo_is_date_str(val)) all_date = false;
    }

    if (!seen) return strdup("string");
    if (all_bool) return strdup("bool");
    if (all_int) return strdup("int");
    if (all_float) return strdup("float");
    if (all_date) return strdup("date");
    return strdup("string");
}

static char velo_detect_csv_delimiter(const char *data, size_t len) {
    static const char k_delims[4] = { ',', '\t', ';', '|' };
    size_t best_score = 0;
    char best = ',';

    for (size_t d = 0; d < 4; d++) {
        char delim = k_delims[d];
        size_t line = 0;
        size_t first_count = 0;
        size_t consistent_lines = 0;
        size_t cur_count = 1;
        bool in_quotes = false;
        bool line_has_content = false;

        for (size_t i = 0; i < len && line < 16u; i++) {
            char c = data[i];
            if (c == '"') {
                in_quotes = !in_quotes;
                line_has_content = true;
            } else if (!in_quotes && c == delim) {
                cur_count++;
                line_has_content = true;
            } else if (!in_quotes && c == '\n') {
                if (line_has_content) {
                    if (line == 0) {
                        first_count = cur_count;
                    } else if (cur_count == first_count && first_count > 1u) {
                        consistent_lines++;
                    }
                    line++;
                }
                cur_count = 1;
                line_has_content = false;
            } else if (c != '\r') {
                line_has_content = true;
            }
        }
        if (line_has_content && line < 16u) {
            if (line == 0) first_count = cur_count;
            else if (cur_count == first_count && first_count > 1u) consistent_lines++;
        }

        size_t score = (first_count > 1u) ? (consistent_lines * 100u + first_count) : 0u;
        if (score > best_score) {
            best_score = score;
            best = delim;
        }
    }
    return best;
}

static size_t velo_parse_csv_record(
    const char *data,
    size_t len,
    size_t *io_pos,
    char delim,
    VeloStrList *out_fields
) {
    out_fields->count = 0;
    size_t pos = *io_pos;
    if (pos >= len) return 0;

    char *buf = (char *)malloc(4096u);
    size_t buf_cap = 4096u;
    if (!buf) return 0;

    while (pos <= len) {
        size_t flen = 0;
        bool in_quotes = false;

        if (pos < len && data[pos] == '"') {
            in_quotes = true;
            pos++;
        }

        while (pos < len) {
            char c = data[pos];
            if (in_quotes) {
                if (c == '"') {
                    if (pos + 1u < len && data[pos + 1u] == '"') {
                        c = '"';
                        pos += 2u;
                    } else {
                        in_quotes = false;
                        pos++;
                        continue;
                    }
                } else {
                    pos++;
                }
            } else {
                if (c == delim || c == '\n') {
                    break;
                }
                if (c == '\r') {
                    pos++;
                    continue;
                }
                pos++;
            }

            if (flen + 1u >= buf_cap) {
                size_t ncap = buf_cap * 2u;
                char *grown = (char *)realloc(buf, ncap);
                if (!grown) {
                    free(buf);
                    return 0;
                }
                buf = grown;
                buf_cap = ncap;
            }
            buf[flen++] = c;
        }

        buf[flen] = '\0';
        if (!velo_str_list_push(out_fields, buf, flen)) {
            free(buf);
            return 0;
        }

        if (pos < len && data[pos] == delim) {
            pos++;
            if (pos == len) {
                /* Trailing delimiter creates final empty field */
                if (!velo_str_list_push(out_fields, "", 0)) {
                    free(buf);
                    return 0;
                }
                break;
            }
            continue;
        }

        if (pos < len && data[pos] == '\n') {
            pos++;
        }
        break;
    }

    free(buf);
    *io_pos = pos;
    return out_fields->count;
}

static void velo_skip_ws(const char *s, size_t len, size_t *io_pos) {
    while (*io_pos < len && (s[*io_pos] == ' ' || s[*io_pos] == '\t' || s[*io_pos] == '\r')) {
        (*io_pos)++;
    }
}

static bool velo_parse_json_string(const char *s, size_t len, size_t *io_pos, char **out_str) {
    size_t pos = *io_pos;
    if (pos >= len || s[pos] != '"') return false;
    pos++;

    size_t cap = 128u;
    size_t out_len = 0;
    char *buf = (char *)malloc(cap);
    if (!buf) return false;

    while (pos < len) {
        char c = s[pos++];
        if (c == '"') {
            buf[out_len] = '\0';
            *io_pos = pos;
            *out_str = buf;
            return true;
        }
        if (c == '\\' && pos < len) {
            char esc = s[pos++];
            switch (esc) {
                case 'n': c = '\n'; break;
                case 'r': c = '\r'; break;
                case 't': c = '\t'; break;
                case '\\': c = '\\'; break;
                case '"': c = '"'; break;
                case '/': c = '/'; break;
                default: c = esc; break;
            }
        }
        if (out_len + 2u >= cap) {
            size_t ncap = cap * 2u;
            char *grown = (char *)realloc(buf, ncap);
            if (!grown) {
                free(buf);
                return false;
            }
            buf = grown;
            cap = ncap;
        }
        buf[out_len++] = c;
    }

    free(buf);
    return false;
}

static bool velo_parse_json_raw_value(const char *s, size_t len, size_t *io_pos, char **out_str) {
    velo_skip_ws(s, len, io_pos);
    size_t pos = *io_pos;
    if (pos >= len) return false;

    if (s[pos] == '"') {
        return velo_parse_json_string(s, len, io_pos, out_str);
    }

    size_t start = pos;
    if (s[pos] == '{' || s[pos] == '[') {
        int depth = 0;
        bool in_str = false;
        while (pos < len) {
            char c = s[pos++];
            if (in_str) {
                if (c == '\\' && pos < len) {
                    pos++;
                } else if (c == '"') {
                    in_str = false;
                }
            } else {
                if (c == '"') in_str = true;
                else if (c == '{' || c == '[') depth++;
                else if (c == '}' || c == ']') {
                    depth--;
                    if (depth == 0) break;
                }
            }
        }
    } else {
        while (pos < len && s[pos] != ',' && s[pos] != '}' && s[pos] != ']' &&
               s[pos] != '\n' && s[pos] != '\r') {
            pos++;
        }
        while (pos > start && (s[pos - 1] == ' ' || s[pos - 1] == '\t')) {
            pos--;
        }
    }

    size_t vlen = pos - start;
    char *copy = (char *)malloc(vlen + 1u);
    if (!copy) return false;
    if (vlen > 0) memcpy(copy, s + start, vlen);
    copy[vlen] = '\0';
    *io_pos = pos;
    *out_str = copy;
    return true;
}

static int velo_parse_jsonl_window(const char *data, size_t len, size_t max_rows, VeloCsvTable *out_table) {
    typedef struct {
        VeloStrList keys;
        VeloStrList vals;
    } JsonRow;

    size_t row_cap = 64u;
    size_t row_count = 0;
    JsonRow *rows = (JsonRow *)calloc(row_cap, sizeof(JsonRow));
    if (!rows) return -ENOMEM;

    VeloStrList all_cols = {0};

    size_t pos = 0;
    while (pos < len && row_count < max_rows) {
        const char *nl = (const char *)memchr(data + pos, '\n', len - pos);
        size_t line_end = nl ? (size_t)(nl - data) : len;
        size_t lpos = pos;
        pos = nl ? (line_end + 1u) : len;

        velo_skip_ws(data, line_end, &lpos);
        if (lpos >= line_end || data[lpos] != '{') continue;
        lpos++;

        if (row_count == row_cap) {
            size_t ncap = row_cap * 2u;
            JsonRow *grown = (JsonRow *)realloc(rows, ncap * sizeof(JsonRow));
            if (!grown) break;
            memset(grown + row_cap, 0, (ncap - row_cap) * sizeof(JsonRow));
            rows = grown;
            row_cap = ncap;
        }

        JsonRow *jr = &rows[row_count];
        while (lpos < line_end) {
            velo_skip_ws(data, line_end, &lpos);
            if (lpos >= line_end || data[lpos] == '}') break;
            if (data[lpos] == ',') {
                lpos++;
                continue;
            }
            char *key = NULL;
            if (!velo_parse_json_string(data, line_end, &lpos, &key)) break;
            velo_skip_ws(data, line_end, &lpos);
            if (lpos >= line_end || data[lpos] != ':') {
                free(key);
                break;
            }
            lpos++;
            char *val = NULL;
            if (!velo_parse_json_raw_value(data, line_end, &lpos, &val)) {
                free(key);
                break;
            }

            bool found_col = false;
            for (size_t c = 0; c < all_cols.count; c++) {
                if (strcmp(all_cols.items[c], key) == 0) {
                    found_col = true;
                    break;
                }
            }
            if (!found_col) {
                (void)velo_str_list_push(&all_cols, key, strlen(key));
            }
            (void)velo_str_list_push(&jr->keys, key, strlen(key));
            (void)velo_str_list_push(&jr->vals, val, strlen(val));
            free(key);
            free(val);
        }
        row_count++;
    }

    size_t col_count = all_cols.count;
    out_table->delimiter = '\0';
    out_table->col_count = col_count;
    out_table->row_count = row_count;

    if (col_count == 0 || row_count == 0) {
        for (size_t r = 0; r < row_count; r++) {
            velo_str_list_free(&rows[r].keys);
            velo_str_list_free(&rows[r].vals);
        }
        free(rows);
        velo_str_list_free(&all_cols);
        return 0;
    }

    out_table->columns = all_cols.items;
    out_table->cells = (char **)calloc(row_count * col_count, sizeof(char *));
    out_table->col_types = (char **)calloc(col_count, sizeof(char *));
    if (!out_table->cells || !out_table->col_types) {
        for (size_t r = 0; r < row_count; r++) {
            velo_str_list_free(&rows[r].keys);
            velo_str_list_free(&rows[r].vals);
        }
        free(rows);
        velo_csv_free(out_table);
        return -ENOMEM;
    }

    for (size_t r = 0; r < row_count; r++) {
        for (size_t k = 0; k < rows[r].keys.count; k++) {
            for (size_t c = 0; c < col_count; c++) {
                if (strcmp(rows[r].keys.items[k], out_table->columns[c]) == 0) {
                    if (!out_table->cells[r * col_count + c]) {
                        out_table->cells[r * col_count + c] = strdup(rows[r].vals.items[k]);
                    }
                    break;
                }
            }
        }
        for (size_t c = 0; c < col_count; c++) {
            if (!out_table->cells[r * col_count + c]) {
                out_table->cells[r * col_count + c] = strdup("");
            }
        }
        velo_str_list_free(&rows[r].keys);
        velo_str_list_free(&rows[r].vals);
    }
    free(rows);

    for (size_t c = 0; c < col_count; c++) {
        out_table->col_types[c] = velo_infer_col_type(out_table->cells, row_count, c, col_count);
    }
    return 0;
}

int velo_csv_parse_window(
    const char *data,
    size_t len,
    size_t max_rows,
    bool is_jsonl,
    VeloCsvTable *out_table
) {
    if (!out_table) return -EINVAL;
    memset(out_table, 0, sizeof(*out_table));
    if (!data || len == 0) return 0;
    if (max_rows == 0) max_rows = 1000u;

    if (is_jsonl) {
        return velo_parse_jsonl_window(data, len, max_rows, out_table);
    }

    char delim = velo_detect_csv_delimiter(data, len);
    out_table->delimiter = delim;

    size_t pos = 0;
    VeloStrList header = {0};
    if (velo_parse_csv_record(data, len, &pos, delim, &header) == 0 || header.count == 0) {
        velo_str_list_free(&header);
        return 0;
    }

    size_t col_count = header.count;
    out_table->columns = header.items;
    out_table->col_count = col_count;

    size_t row_cap = 64u;
    size_t row_count = 0;
    char **cells = (char **)calloc(row_cap * col_count, sizeof(char *));
    if (!cells) {
        velo_csv_free(out_table);
        return -ENOMEM;
    }

    VeloStrList row_fields = {0};
    while (pos < len && row_count < max_rows) {
        size_t n = velo_parse_csv_record(data, len, &pos, delim, &row_fields);
        if (n == 0) break;
        if (n == 1 && row_fields.items[0][0] == '\0' && pos >= len) {
            free(row_fields.items[0]);
            row_fields.count = 0;
            continue;
        }

        if (row_count == row_cap) {
            size_t ncap = row_cap * 2u;
            char **grown = (char **)realloc(cells, ncap * col_count * sizeof(char *));
            if (!grown) break;
            memset(grown + row_cap * col_count, 0, (ncap - row_cap) * col_count * sizeof(char *));
            cells = grown;
            row_cap = ncap;
        }

        for (size_t c = 0; c < col_count; c++) {
            if (c < row_fields.count) {
                cells[row_count * col_count + c] = row_fields.items[c];
                row_fields.items[c] = NULL;
            } else {
                cells[row_count * col_count + c] = strdup("");
            }
        }
        for (size_t c = col_count; c < row_fields.count; c++) {
            free(row_fields.items[c]);
            row_fields.items[c] = NULL;
        }
        row_fields.count = 0;
        row_count++;
    }
    free(row_fields.items);

    out_table->cells = cells;
    out_table->row_count = row_count;
    out_table->col_types = (char **)calloc(col_count, sizeof(char *));
    if (!out_table->col_types) {
        velo_csv_free(out_table);
        return -ENOMEM;
    }
    for (size_t c = 0; c < col_count; c++) {
        out_table->col_types[c] = velo_infer_col_type(cells, row_count, c, col_count);
    }
    return 0;
}

void velo_csv_free(VeloCsvTable *table) {
    if (!table) return;
    if (table->columns) {
        for (size_t c = 0; c < table->col_count; c++) {
            free(table->columns[c]);
        }
        free(table->columns);
    }
    if (table->col_types) {
        for (size_t c = 0; c < table->col_count; c++) {
            free(table->col_types[c]);
        }
        free(table->col_types);
    }
    if (table->cells) {
        size_t total = table->row_count * table->col_count;
        for (size_t i = 0; i < total; i++) {
            free(table->cells[i]);
        }
        free(table->cells);
    }
    memset(table, 0, sizeof(*table));
}

/* =========================================================================
 * Hex Slice & Printable Strings Extractor
 * ========================================================================= */

int velo_hex_read_slice(
    const char *path,
    uint64_t offset,
    size_t len,
    uint8_t *out_buf,
    size_t *out_read
) {
    if (out_read) *out_read = 0;
    if (!path || !*path || !out_buf || !out_read) return -EINVAL;
    if (len == 0) return 0;

    VeloFileKind kind = VELO_KIND_UNKNOWN;
    int err = 0;
    uint64_t file_size = 0;
    int fd = -1;

    if (!velo_safe_open_regular_rdonly(path, &kind, &err, &file_size, &fd)) {
        return -(err ? err : EACCES);
    }

    if (offset >= file_size) {
        close(fd);
        *out_read = 0;
        return 0;
    }

    uint64_t avail = file_size - offset;
    size_t to_read = (avail < (uint64_t)len) ? (size_t)avail : len;
    size_t total = 0;

    while (total < to_read) {
        ssize_t n = pread(fd, out_buf + total, to_read - total, (off_t)(offset + total));
        if (n < 0) {
            if (errno == EINTR) continue;
            int rerr = errno;
            close(fd);
            *out_read = total;
            return -rerr;
        }
        if (n == 0) break;
        total += (size_t)n;
    }

    close(fd);
    *out_read = total;
    return 0;
}

int velo_hex_extract_strings(
    const char *path,
    uint64_t max_scan_bytes,
    size_t min_run,
    char **out_text,
    size_t *out_len
) {
    if (out_text) *out_text = NULL;
    if (out_len) *out_len = 0;
    if (!path || !*path || !out_text || !out_len) return -EINVAL;

    if (max_scan_bytes == 0) max_scan_bytes = VELO_HEX_DEFAULT_SCAN;
    if (max_scan_bytes > VELO_HEX_MAX_SCAN) max_scan_bytes = VELO_HEX_MAX_SCAN;
    if (min_run == 0) min_run = 4u;

    VeloFileKind kind = VELO_KIND_UNKNOWN;
    int err = 0;
    uint64_t file_size = 0;
    int fd = -1;

    if (!velo_safe_open_regular_rdonly(path, &kind, &err, &file_size, &fd)) {
        return -(err ? err : EACCES);
    }

    if (file_size == 0) {
        close(fd);
        *out_text = strdup("");
        *out_len = 0;
        return *out_text ? 0 : -ENOMEM;
    }

    size_t scan_len = (file_size < max_scan_bytes) ? (size_t)file_size : (size_t)max_scan_bytes;
    uint8_t *raw = (uint8_t *)mmap(NULL, scan_len, PROT_READ, MAP_PRIVATE, fd, 0);
    int mmap_err = errno;
    close(fd);

    if (raw == MAP_FAILED) {
        return -(mmap_err ? mmap_err : ENOMEM);
    }

    size_t out_cap = 4096u;
    size_t out_used = 0;
    char *text = (char *)malloc(out_cap);
    if (!text) {
        munmap(raw, scan_len);
        return -ENOMEM;
    }

    size_t i = 0;
    while (i < scan_len) {
        size_t run_start = i;
        while (i < scan_len && ((raw[i] >= 0x20 && raw[i] <= 0x7E) || raw[i] == '\t')) {
            i++;
        }
        size_t run_len = i - run_start;
        if (run_len >= min_run) {
            size_t needed = out_used + run_len + 2u;
            if (needed > out_cap) {
                size_t ncap = out_cap;
                while (ncap < needed) ncap *= 2u;
                char *grown = (char *)realloc(text, ncap);
                if (!grown) {
                    free(text);
                    munmap(raw, scan_len);
                    return -ENOMEM;
                }
                text = grown;
                out_cap = ncap;
            }
            if (out_used > 0) text[out_used++] = '\n';
            memcpy(text + out_used, raw + run_start, run_len);
            out_used += run_len;
        }
        if (i == run_start) i++;
    }

    munmap(raw, scan_len);
    text[out_used] = '\0';
    *out_text = text;
    *out_len = out_used;
    return 0;
}
