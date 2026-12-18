#include "../include/velocore_abi.h"
#include "velo_internal.h"

#include <errno.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

#define VELO_PARQUET_MAX_META_BYTES (128u * 1024u * 1024u)
#define VELO_PARQUET_MAX_DEPTH      32

typedef struct {
    const uint8_t *buf;
    size_t         len;
    size_t         pos;
} VeloThriftReader;

static bool tr_read_u8(VeloThriftReader *r, uint8_t *out) {
    if (r->pos >= r->len) return false;
    *out = r->buf[r->pos++];
    return true;
}

static bool tr_skip(VeloThriftReader *r, size_t n) {
    if (n > r->len - r->pos) return false;
    r->pos += n;
    return true;
}

static bool tr_read_varint(VeloThriftReader *r, uint64_t *out) {
    uint64_t val = 0;
    uint32_t shift = 0;
    for (int i = 0; i < 10; i++) {
        uint8_t b = 0;
        if (!tr_read_u8(r, &b)) return false;
        val |= (uint64_t)(b & 0x7Fu) << shift;
        if ((b & 0x80u) == 0) {
            *out = val;
            return true;
        }
        shift += 7u;
    }
    return false;
}

static int64_t tr_zigzag_i64(uint64_t n) {
    return (int64_t)((n >> 1) ^ (~(n & 1ULL) + 1ULL));
}

static bool tr_read_zigzag(VeloThriftReader *r, int64_t *out) {
    uint64_t u = 0;
    if (!tr_read_varint(r, &u)) return false;
    *out = tr_zigzag_i64(u);
    return true;
}

static bool tr_read_binary_alloc(VeloThriftReader *r, char **out_str) {
    uint64_t slen = 0;
    if (!tr_read_varint(r, &slen)) return false;
    if (slen > r->len - r->pos || slen > (16u * 1024u * 1024u)) return false;
    char *s = (char *)malloc((size_t)slen + 1u);
    if (!s) return false;
    if (slen > 0) memcpy(s, r->buf + r->pos, (size_t)slen);
    s[slen] = '\0';
    r->pos += (size_t)slen;
    *out_str = s;
    return true;
}

static bool tr_skip_value(VeloThriftReader *r, uint8_t compact_type, int depth);

static bool tr_skip_struct(VeloThriftReader *r, int depth) {
    if (depth >= VELO_PARQUET_MAX_DEPTH) return false;
    int16_t last_id = 0;
    while (true) {
        uint8_t hdr = 0;
        if (!tr_read_u8(r, &hdr)) return false;
        if (hdr == 0) return true;
        uint8_t delta = (uint8_t)(hdr >> 4);
        uint8_t ctype = (uint8_t)(hdr & 0x0Fu);
        if (delta == 0) {
            int64_t fid = 0;
            if (!tr_read_zigzag(r, &fid)) return false;
            last_id = (int16_t)fid;
        } else {
            last_id = (int16_t)(last_id + delta);
        }
        (void)last_id;
        if (!tr_skip_value(r, ctype, depth + 1)) return false;
    }
}

static bool tr_read_list_header(VeloThriftReader *r, uint8_t *out_elem_type, uint64_t *out_count) {
    uint8_t hdr = 0;
    if (!tr_read_u8(r, &hdr)) return false;
    uint8_t sz_nibble = (uint8_t)(hdr >> 4);
    *out_elem_type = (uint8_t)(hdr & 0x0Fu);
    if (sz_nibble < 15u) {
        *out_count = sz_nibble;
        return true;
    }
    return tr_read_varint(r, out_count);
}

static bool tr_skip_value(VeloThriftReader *r, uint8_t compact_type, int depth) {
    if (depth >= VELO_PARQUET_MAX_DEPTH) return false;
    uint64_t u = 0;
    switch (compact_type) {
        case 1: /* BOOLEAN_TRUE */
        case 2: /* BOOLEAN_FALSE */
            return true;
        case 3: /* BYTE */
            return tr_skip(r, 1u);
        case 4: /* I16 */
        case 5: /* I32 */
        case 6: /* I64 */
            return tr_read_varint(r, &u);
        case 7: /* DOUBLE */
            return tr_skip(r, 8u);
        case 8: /* BINARY */
            if (!tr_read_varint(r, &u)) return false;
            return tr_skip(r, (size_t)u);
        case 9: /* LIST */
        case 10: /* SET */ {
            uint8_t etype = 0;
            uint64_t cnt = 0;
            if (!tr_read_list_header(r, &etype, &cnt)) return false;
            if (cnt > 1000000ULL) return false;
            for (uint64_t i = 0; i < cnt; i++) {
                if (!tr_skip_value(r, etype, depth + 1)) return false;
            }
            return true;
        }
        case 11: /* MAP */ {
            uint64_t cnt = 0;
            if (!tr_read_varint(r, &cnt)) return false;
            if (cnt == 0) return true;
            if (cnt > 1000000ULL) return false;
            uint8_t kv = 0;
            if (!tr_read_u8(r, &kv)) return false;
            uint8_t ktype = (uint8_t)(kv >> 4);
            uint8_t vtype = (uint8_t)(kv & 0x0Fu);
            for (uint64_t i = 0; i < cnt; i++) {
                if (!tr_skip_value(r, ktype, depth + 1)) return false;
                if (!tr_skip_value(r, vtype, depth + 1)) return false;
            }
            return true;
        }
        case 12: /* STRUCT */
            return tr_skip_struct(r, depth + 1);
        default:
            return false;
    }
}

static const char *velo_parquet_physical_name(int32_t t) {
    switch (t) {
        case 0: return "BOOLEAN";
        case 1: return "INT32";
        case 2: return "INT64";
        case 3: return "INT96";
        case 4: return "FLOAT";
        case 5: return "DOUBLE";
        case 6: return "BYTE_ARRAY";
        case 7: return "FIXED_LEN_BYTE_ARRAY";
        default: return "GROUP";
    }
}

static const char *velo_parquet_converted_name(int32_t c) {
    switch (c) {
        case 0: return "UTF8";
        case 1: return "MAP";
        case 2: return "MAP_KEY_VALUE";
        case 3: return "LIST";
        case 4: return "ENUM";
        case 5: return "DECIMAL";
        case 6: return "DATE";
        case 7: return "TIME_MILLIS";
        case 8: return "TIME_MICROS";
        case 9: return "TIMESTAMP_MILLIS";
        case 10: return "TIMESTAMP_MICROS";
        case 11: return "UINT_8";
        case 12: return "UINT_16";
        case 13: return "UINT_32";
        case 14: return "UINT_64";
        case 15: return "INT_8";
        case 16: return "INT_16";
        case 17: return "INT_32";
        case 18: return "INT_64";
        case 19: return "JSON";
        case 20: return "BSON";
        case 21: return "INTERVAL";
        default: return "NONE";
    }
}

static const char *velo_parquet_logical_field_name(int16_t fid) {
    switch (fid) {
        case 1: return "STRING";
        case 2: return "MAP";
        case 3: return "LIST";
        case 4: return "ENUM";
        case 5: return "DECIMAL";
        case 6: return "DATE";
        case 7: return "TIME";
        case 8: return "TIMESTAMP";
        case 10: return "INTEGER";
        case 11: return "UNKNOWN";
        case 12: return "JSON";
        case 13: return "BSON";
        case 14: return "UUID";
        case 15: return "FLOAT16";
        default: return "NONE";
    }
}

static const char *velo_parquet_codec_name(int32_t codec) {
    switch (codec) {
        case 0: return "UNCOMPRESSED";
        case 1: return "SNAPPY";
        case 2: return "GZIP";
        case 3: return "LZO";
        case 4: return "BROTLI";
        case 5: return "LZ4";
        case 6: return "ZSTD";
        case 7: return "LZ4_RAW";
        default: return "UNKNOWN";
    }
}

typedef struct {
    char   *name;
    bool    has_type;
    int32_t physical_type;
    bool    has_converted;
    int32_t converted_type;
    char    logical_name[32];
    int32_t num_children;
} VeloParquetRawSchema;

static bool tr_parse_logical_type(VeloThriftReader *r, char out_name[32]) {
    int16_t last_id = 0;
    while (true) {
        uint8_t hdr = 0;
        if (!tr_read_u8(r, &hdr)) return false;
        if (hdr == 0) return true;
        uint8_t delta = (uint8_t)(hdr >> 4);
        uint8_t ctype = (uint8_t)(hdr & 0x0Fu);
        if (delta == 0) {
            int64_t fid = 0;
            if (!tr_read_zigzag(r, &fid)) return false;
            last_id = (int16_t)fid;
        } else {
            last_id = (int16_t)(last_id + delta);
        }
        snprintf(out_name, 32, "%s", velo_parquet_logical_field_name(last_id));
        if (!tr_skip_value(r, ctype, 2)) return false;
    }
}

static bool tr_parse_schema_element(VeloThriftReader *r, VeloParquetRawSchema *out_elem) {
    memset(out_elem, 0, sizeof(*out_elem));
    out_elem->physical_type = -1;
    out_elem->converted_type = -1;
    snprintf(out_elem->logical_name, sizeof(out_elem->logical_name), "NONE");

    int16_t last_id = 0;
    while (true) {
        uint8_t hdr = 0;
        if (!tr_read_u8(r, &hdr)) return false;
        if (hdr == 0) return true;
        uint8_t delta = (uint8_t)(hdr >> 4);
        uint8_t ctype = (uint8_t)(hdr & 0x0Fu);
        if (delta == 0) {
            int64_t fid = 0;
            if (!tr_read_zigzag(r, &fid)) return false;
            last_id = (int16_t)fid;
        } else {
            last_id = (int16_t)(last_id + delta);
        }

        int64_t iv = 0;
        switch (last_id) {
            case 1: /* type (PhysicalType) */
                if (ctype != 5 || !tr_read_zigzag(r, &iv)) return false;
                out_elem->has_type = true;
                out_elem->physical_type = (int32_t)iv;
                break;
            case 4: /* name */
                if (ctype != 8) return false;
                free(out_elem->name);
                if (!tr_read_binary_alloc(r, &out_elem->name)) return false;
                break;
            case 5: /* num_children */
                if (ctype != 5 || !tr_read_zigzag(r, &iv)) return false;
                out_elem->num_children = (int32_t)iv;
                break;
            case 6: /* converted_type */
                if (ctype != 5 || !tr_read_zigzag(r, &iv)) return false;
                out_elem->has_converted = true;
                out_elem->converted_type = (int32_t)iv;
                break;
            case 10: /* logicalType */
                if (ctype != 12) return false;
                if (!tr_parse_logical_type(r, out_elem->logical_name)) return false;
                break;
            default:
                if (!tr_skip_value(r, ctype, 2)) return false;
                break;
        }
    }
}

static bool tr_parse_column_metadata(VeloThriftReader *r, int32_t *out_codec) {
    int16_t last_id = 0;
    while (true) {
        uint8_t hdr = 0;
        if (!tr_read_u8(r, &hdr)) return false;
        if (hdr == 0) return true;
        uint8_t delta = (uint8_t)(hdr >> 4);
        uint8_t ctype = (uint8_t)(hdr & 0x0Fu);
        if (delta == 0) {
            int64_t fid = 0;
            if (!tr_read_zigzag(r, &fid)) return false;
            last_id = (int16_t)fid;
        } else {
            last_id = (int16_t)(last_id + delta);
        }

        if (last_id == 4 && ctype == 5) {
            int64_t c = 0;
            if (!tr_read_zigzag(r, &c)) return false;
            *out_codec = (int32_t)c;
        } else {
            if (!tr_skip_value(r, ctype, 4)) return false;
        }
    }
}

static bool tr_parse_column_chunk(VeloThriftReader *r, int32_t *out_codec) {
    int16_t last_id = 0;
    while (true) {
        uint8_t hdr = 0;
        if (!tr_read_u8(r, &hdr)) return false;
        if (hdr == 0) return true;
        uint8_t delta = (uint8_t)(hdr >> 4);
        uint8_t ctype = (uint8_t)(hdr & 0x0Fu);
        if (delta == 0) {
            int64_t fid = 0;
            if (!tr_read_zigzag(r, &fid)) return false;
            last_id = (int16_t)fid;
        } else {
            last_id = (int16_t)(last_id + delta);
        }

        if (last_id == 3 && ctype == 12) {
            if (!tr_parse_column_metadata(r, out_codec)) return false;
        } else {
            if (!tr_skip_value(r, ctype, 3)) return false;
        }
    }
}

static bool tr_parse_row_group(
    VeloThriftReader *r,
    bool capture_codecs,
    int32_t **out_codecs,
    size_t *out_codec_count
) {
    int16_t last_id = 0;
    while (true) {
        uint8_t hdr = 0;
        if (!tr_read_u8(r, &hdr)) return false;
        if (hdr == 0) return true;
        uint8_t delta = (uint8_t)(hdr >> 4);
        uint8_t ctype = (uint8_t)(hdr & 0x0Fu);
        if (delta == 0) {
            int64_t fid = 0;
            if (!tr_read_zigzag(r, &fid)) return false;
            last_id = (int16_t)fid;
        } else {
            last_id = (int16_t)(last_id + delta);
        }

        if (last_id == 1 && (ctype == 9 || ctype == 10)) {
            uint8_t etype = 0;
            uint64_t cnt = 0;
            if (!tr_read_list_header(r, &etype, &cnt)) return false;
            if (etype != 12 || cnt > 100000ULL) return false;
            if (capture_codecs && cnt > 0 && !*out_codecs) {
                *out_codecs = (int32_t *)malloc((size_t)cnt * sizeof(int32_t));
                if (*out_codecs) {
                    *out_codec_count = (size_t)cnt;
                    for (size_t i = 0; i < (size_t)cnt; i++) (*out_codecs)[i] = -1;
                }
            }
            for (uint64_t i = 0; i < cnt; i++) {
                int32_t codec = -1;
                if (!tr_parse_column_chunk(r, &codec)) return false;
                if (capture_codecs && *out_codecs && i < *out_codec_count) {
                    (*out_codecs)[i] = codec;
                }
            }
        } else {
            if (!tr_skip_value(r, ctype, 2)) return false;
        }
    }
}

static bool velo_pread_all(int fd, void *buf, size_t len, uint64_t offset) {
    uint8_t *dst = (uint8_t *)buf;
    size_t done = 0;
    while (done < len) {
        ssize_t n = pread(fd, dst + done, len - done, (off_t)(offset + done));
        if (n < 0) {
            if (errno == EINTR) continue;
            return false;
        }
        if (n == 0) return false;
        done += (size_t)n;
    }
    return true;
}

int velo_parquet_inspect(const char *path, VeloParquetInfo *out_info) {
    if (!out_info) return -EINVAL;
    memset(out_info, 0, sizeof(*out_info));
    if (!path || !*path) return -EINVAL;

    int err = 0;
    uint64_t file_size = 0;
    uint32_t flags = 0;
    VeloFileKind kind = velo_stat_classify(path, &err, &file_size, &flags, NULL);
    if (kind == VELO_KIND_SYMLINK && !(flags & VELO_FLAG_BROKEN_LINK)) {
        struct stat tst;
        if (stat(path, &tst) != 0 || (tst.st_flags & SF_DATALESS) || !S_ISREG(tst.st_mode)) {
            return -EACCES;
        }
        file_size = (tst.st_size > 0) ? (uint64_t)tst.st_size : 0ULL;
    } else if (kind != VELO_KIND_REGULAR) {
        return -(err ? err : EACCES);
    }

    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) return -errno;

    struct stat fst;
    if (fstat(fd, &fst) != 0 || (fst.st_flags & SF_DATALESS) || !S_ISREG(fst.st_mode)) {
        close(fd);
        return -EACCES;
    }
    file_size = (fst.st_size > 0) ? (uint64_t)fst.st_size : 0ULL;

    if (file_size < 12ULL) {
        close(fd);
        return -EINVAL;
    }

    uint8_t head[4];
    uint8_t tail[8];
    if (!velo_pread_all(fd, head, 4u, 0) || !velo_pread_all(fd, tail, 8u, file_size - 8u)) {
        close(fd);
        return -EIO;
    }

    if (memcmp(head, "PAR1", 4) != 0 || memcmp(tail + 4, "PAR1", 4) != 0) {
        close(fd);
        return -EINVAL;
    }

    uint32_t meta_len = (uint32_t)tail[0] | ((uint32_t)tail[1] << 8) |
                        ((uint32_t)tail[2] << 16) | ((uint32_t)tail[3] << 24);
    if (meta_len == 0 || (uint64_t)meta_len > file_size - 12ULL || meta_len > VELO_PARQUET_MAX_META_BYTES) {
        close(fd);
        return -EINVAL;
    }

    uint8_t *meta = (uint8_t *)malloc(meta_len);
    if (!meta) {
        close(fd);
        return -ENOMEM;
    }
    if (!velo_pread_all(fd, meta, meta_len, file_size - 8ULL - (uint64_t)meta_len)) {
        free(meta);
        close(fd);
        return -EIO;
    }
    close(fd);

    VeloThriftReader r = { .buf = meta, .len = meta_len, .pos = 0 };
    VeloParquetRawSchema *raw_schema = NULL;
    size_t raw_schema_count = 0;
    int32_t *col_codecs = NULL;
    size_t col_codec_count = 0;
    uint32_t row_group_count = 0;
    int64_t num_rows = 0;

    int16_t last_id = 0;
    bool ok = true;
    while (ok) {
        uint8_t hdr = 0;
        if (!tr_read_u8(&r, &hdr)) { ok = false; break; }
        if (hdr == 0) break;

        uint8_t delta = (uint8_t)(hdr >> 4);
        uint8_t ctype = (uint8_t)(hdr & 0x0Fu);
        if (delta == 0) {
            int64_t fid = 0;
            if (!tr_read_zigzag(&r, &fid)) { ok = false; break; }
            last_id = (int16_t)fid;
        } else {
            last_id = (int16_t)(last_id + delta);
        }

        switch (last_id) {
            case 1: /* version */
                if (ctype != 5) { ok = false; break; }
                {
                    int64_t ver = 0;
                    if (!tr_read_zigzag(&r, &ver)) ok = false;
                }
                break;
            case 2: /* schema: list<SchemaElement> */
                if (ctype != 9 && ctype != 10) { ok = false; break; }
                {
                    uint8_t etype = 0;
                    uint64_t cnt = 0;
                    if (!tr_read_list_header(&r, &etype, &cnt) || etype != 12 || cnt > 100000ULL) {
                        ok = false;
                        break;
                    }
                    if (cnt > 0) {
                        raw_schema = (VeloParquetRawSchema *)calloc((size_t)cnt, sizeof(VeloParquetRawSchema));
                        if (!raw_schema) { ok = false; break; }
                        raw_schema_count = (size_t)cnt;
                        for (size_t i = 0; i < raw_schema_count; i++) {
                            if (!tr_parse_schema_element(&r, &raw_schema[i])) {
                                ok = false;
                                break;
                            }
                        }
                    }
                }
                break;
            case 3: /* num_rows */
                if (ctype != 6 || !tr_read_zigzag(&r, &num_rows)) ok = false;
                break;
            case 4: /* row_groups: list<RowGroup> */
                if (ctype != 9 && ctype != 10) { ok = false; break; }
                {
                    uint8_t etype = 0;
                    uint64_t cnt = 0;
                    if (!tr_read_list_header(&r, &etype, &cnt) || etype != 12 || cnt > 1000000ULL) {
                        ok = false;
                        break;
                    }
                    row_group_count = (uint32_t)cnt;
                    for (uint64_t i = 0; i < cnt; i++) {
                        if (!tr_parse_row_group(&r, (i == 0), &col_codecs, &col_codec_count)) {
                            ok = false;
                            break;
                        }
                    }
                }
                break;
            case 6: /* created_by */
                if (ctype != 8) { ok = false; break; }
                {
                    char *cb = NULL;
                    if (!tr_read_binary_alloc(&r, &cb)) { ok = false; break; }
                    snprintf(out_info->created_by, sizeof(out_info->created_by), "%s", cb);
                    free(cb);
                }
                break;
            default:
                if (!tr_skip_value(&r, ctype, 1)) ok = false;
                break;
        }
    }

    free(meta);
    if (!ok) {
        for (size_t i = 0; i < raw_schema_count; i++) free(raw_schema[i].name);
        free(raw_schema);
        free(col_codecs);
        velo_parquet_free(out_info);
        return -EINVAL;
    }

    /* Count leaf columns (elements with physical type or no children, skipping root) */
    size_t leaf_count = 0;
    for (size_t i = 0; i < raw_schema_count; i++) {
        if (i == 0 && raw_schema[i].num_children > 0) continue;
        if (raw_schema[i].has_type || raw_schema[i].num_children == 0) {
            leaf_count++;
        }
    }

    out_info->valid = true;
    out_info->num_rows = num_rows;
    out_info->num_row_groups = row_group_count;

    if (leaf_count > 0) {
        out_info->columns = (VeloParquetColumn *)calloc(leaf_count, sizeof(VeloParquetColumn));
        if (out_info->columns) {
            size_t idx = 0;
            for (size_t i = 0; i < raw_schema_count; i++) {
                if (i == 0 && raw_schema[i].num_children > 0) continue;
                if (!raw_schema[i].has_type && raw_schema[i].num_children > 0) continue;

                VeloParquetColumn *col = &out_info->columns[idx];
                col->name = raw_schema[i].name ? strdup(raw_schema[i].name) : strdup("(unnamed)");
                col->physical_type = strdup(raw_schema[i].has_type
                                            ? velo_parquet_physical_name(raw_schema[i].physical_type)
                                            : "GROUP");

                const char *ltype = "NONE";
                if (strcmp(raw_schema[i].logical_name, "NONE") != 0) {
                    ltype = raw_schema[i].logical_name;
                } else if (raw_schema[i].has_converted) {
                    ltype = velo_parquet_converted_name(raw_schema[i].converted_type);
                }
                col->logical_type = strdup(ltype);

                int32_t codec_val = (idx < col_codec_count) ? col_codecs[idx] : -1;
                col->codec = strdup(codec_val >= 0 ? velo_parquet_codec_name(codec_val) : "UNKNOWN");
                idx++;
            }
            out_info->column_count = idx;
        }
    }

    for (size_t i = 0; i < raw_schema_count; i++) free(raw_schema[i].name);
    free(raw_schema);
    free(col_codecs);
    return 0;
}

void velo_parquet_free(VeloParquetInfo *info) {
    if (!info) return;
    if (info->columns) {
        for (size_t i = 0; i < info->column_count; i++) {
            free(info->columns[i].name);
            free(info->columns[i].physical_type);
            free(info->columns[i].logical_type);
            free(info->columns[i].codec);
        }
        free(info->columns);
    }
    memset(info, 0, sizeof(*info));
}
