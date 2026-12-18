#include "../include/velocore_abi.h"
#include "velo_internal.h"

#include <bzlib.h>
#include <ctype.h>
#include <errno.h>
#include <fcntl.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>
#include <xar/xar.h>
#include <zlib.h>

#define VELO_ARCHIVE_MAX_ENTRIES           100000u
#define VELO_ARCHIVE_MAX_SINGLE_BYTES      (64ULL * 1024ULL * 1024ULL * 1024ULL)
#define VELO_ARCHIVE_MAX_RATIO             1000ULL
#define VELO_ARCHIVE_DMG_MAX_XML           (16u * 1024u * 1024u)
#define VELO_ARCHIVE_DEFAULT_EXTRACT_CAP   (64u * 1024u * 1024u)

static uint16_t velo_rd16_le(const uint8_t *p) {
    return (uint16_t)p[0] | ((uint16_t)p[1] << 8);
}

static uint32_t velo_rd32_le(const uint8_t *p) {
    return (uint32_t)p[0] | ((uint32_t)p[1] << 8) |
           ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24);
}

static uint64_t velo_rd64_le(const uint8_t *p) {
    return (uint64_t)velo_rd32_le(p) | ((uint64_t)velo_rd32_le(p + 4) << 32);
}

static uint64_t velo_rd64_be(const uint8_t *p) {
    return ((uint64_t)p[0] << 56) | ((uint64_t)p[1] << 48) |
           ((uint64_t)p[2] << 40) | ((uint64_t)p[3] << 32) |
           ((uint64_t)p[4] << 24) | ((uint64_t)p[5] << 16) |
           ((uint64_t)p[6] << 8)  | (uint64_t)p[7];
}

static bool velo_archive_is_unsafe_path(const char *path) {
    if (!path || !*path) return true;
    if (path[0] == '/') return true;
    if (strchr(path, '\\') != NULL) return true;

    const char *p = path;
    while (*p) {
        const char *slash = strchr(p, '/');
        size_t seg_len = slash ? (size_t)(slash - p) : strlen(p);
        if (seg_len == 2u && p[0] == '.' && p[1] == '.') {
            return true;
        }
        if (!slash) break;
        p = slash + 1;
    }
    return false;
}

static bool velo_archive_open_safe(const char *path, int *out_fd, uint64_t *out_size) {
    *out_fd = -1;
    *out_size = 0;

    int err = 0;
    uint64_t sz = 0;
    uint32_t flags = 0;
    VeloFileKind kind = velo_stat_classify(path, &err, &sz, &flags, NULL);
    if (kind == VELO_KIND_SYMLINK && !(flags & VELO_FLAG_BROKEN_LINK)) {
        struct stat tst;
        if (stat(path, &tst) != 0 || (tst.st_flags & SF_DATALESS) || !S_ISREG(tst.st_mode)) {
            return false;
        }
        sz = (tst.st_size > 0) ? (uint64_t)tst.st_size : 0ULL;
    } else if (kind != VELO_KIND_REGULAR) {
        return false;
    }

    int fd = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) return false;

    struct stat fst;
    if (fstat(fd, &fst) != 0 || (fst.st_flags & SF_DATALESS) || !S_ISREG(fst.st_mode)) {
        close(fd);
        return false;
    }
    *out_fd = fd;
    *out_size = (fst.st_size > 0) ? (uint64_t)fst.st_size : 0ULL;
    return true;
}

static bool velo_pread_exact(int fd, void *buf, size_t len, uint64_t offset) {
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

static bool velo_archive_push_entry(
    VeloArchiveTree *tree,
    size_t *io_cap,
    const char *path,
    uint64_t uncompressed,
    uint64_t compressed,
    bool is_dir,
    uint32_t method,
    uint64_t data_offset,
    bool check_ratio
) {
    if (tree->count >= VELO_ARCHIVE_MAX_ENTRIES) {
        tree->rejected_unsafe = true;
        snprintf(tree->safety_reason, sizeof(tree->safety_reason),
                 "Archive exceeds maximum entry limit (%u)", VELO_ARCHIVE_MAX_ENTRIES);
        return false;
    }
    if (velo_archive_is_unsafe_path(path)) {
        tree->rejected_unsafe = true;
        snprintf(tree->safety_reason, sizeof(tree->safety_reason),
                 "Unsafe path traversal detected: %.180s", path ? path : "");
        return false;
    }
    if (uncompressed > VELO_ARCHIVE_MAX_SINGLE_BYTES) {
        tree->rejected_unsafe = true;
        snprintf(tree->safety_reason, sizeof(tree->safety_reason),
                 "Entry uncompressed size exceeds 64 GB limit");
        return false;
    }
    if (check_ratio && !is_dir && uncompressed > 0) {
        if (compressed == 0) {
            if (method != 0 && uncompressed > (1024ULL * 1024ULL)) {
                tree->rejected_unsafe = true;
                snprintf(tree->safety_reason, sizeof(tree->safety_reason),
                         "Zip-bomb suspected: non-stored entry claims %llu bytes from 0 compressed bytes",
                         (unsigned long long)uncompressed);
                return false;
            }
        } else if (uncompressed > compressed * VELO_ARCHIVE_MAX_RATIO && uncompressed > (1024ULL * 1024ULL)) {
            tree->rejected_unsafe = true;
            snprintf(tree->safety_reason, sizeof(tree->safety_reason),
                     "Zip-bomb suspected: compression ratio exceeds %llux",
                     (unsigned long long)VELO_ARCHIVE_MAX_RATIO);
            return false;
        }
    }

    if (tree->count == *io_cap) {
        size_t ncap = (*io_cap == 0) ? 128u : (*io_cap * 2u);
        if (ncap > VELO_ARCHIVE_MAX_ENTRIES) ncap = VELO_ARCHIVE_MAX_ENTRIES;
        VeloArchiveEntry *grown = (VeloArchiveEntry *)realloc(
            tree->entries, ncap * sizeof(VeloArchiveEntry));
        if (!grown) return false;
        tree->entries = grown;
        *io_cap = ncap;
    }

    char *copy = strdup(path);
    if (!copy) return false;

    tree->entries[tree->count++] = (VeloArchiveEntry){
        .path = copy,
        .uncompressed_size = uncompressed,
        .compressed_size = compressed,
        .is_dir = is_dir,
        .method = method,
        .data_offset = data_offset
    };
    tree->total_uncompressed += uncompressed;
    tree->total_compressed += compressed;
    return true;
}

/* =========================================================================
 * ZIP / ZIP64 Central Directory Inspector
 * ========================================================================= */

typedef struct {
    uint64_t cd_offset;
    uint64_t cd_size;
    uint64_t total_entries;
    bool     is_zip64;
} VeloZipEOCD;

static bool velo_zip_find_eocd(int fd, uint64_t file_size, VeloZipEOCD *out_eocd) {
    if (file_size < 22u) return false;
    size_t tail_len = (file_size < 65557ULL) ? (size_t)file_size : 65557u;
    uint64_t tail_off = file_size - (uint64_t)tail_len;

    uint8_t *tail = (uint8_t *)malloc(tail_len);
    if (!tail) return false;
    if (!velo_pread_exact(fd, tail, tail_len, tail_off)) {
        free(tail);
        return false;
    }

    bool found = false;
    uint64_t eocd_abs_off = 0;
    uint16_t entries16 = 0;
    uint32_t cd_size32 = 0;
    uint32_t cd_off32 = 0;

    for (size_t i = tail_len - 22u;; i--) {
        if (tail[i] == 0x50 && tail[i + 1] == 0x4B && tail[i + 2] == 0x05 && tail[i + 3] == 0x06) {
            uint16_t comment_len = velo_rd16_le(tail + i + 20);
            if (i + 22u + comment_len == tail_len) {
                entries16 = velo_rd16_le(tail + i + 10);
                cd_size32 = velo_rd32_le(tail + i + 12);
                cd_off32 = velo_rd32_le(tail + i + 16);
                eocd_abs_off = tail_off + (uint64_t)i;
                found = true;
                break;
            }
        }
        if (i == 0) break;
    }
    free(tail);
    if (!found) return false;

    out_eocd->cd_offset = cd_off32;
    out_eocd->cd_size = cd_size32;
    out_eocd->total_entries = entries16;
    out_eocd->is_zip64 = false;

    if ((entries16 == 0xFFFFu || cd_size32 == 0xFFFFFFFFu || cd_off32 == 0xFFFFFFFFu) && eocd_abs_off >= 20u) {
        uint8_t loc[20];
        if (velo_pread_exact(fd, loc, sizeof(loc), eocd_abs_off - 20u) &&
            velo_rd32_le(loc) == 0x07064B50u) {
            uint64_t z64_off = velo_rd64_le(loc + 8);
            uint8_t z64[56];
            if (z64_off + 56ULL <= file_size &&
                velo_pread_exact(fd, z64, sizeof(z64), z64_off) &&
                velo_rd32_le(z64) == 0x06064B50u) {
                out_eocd->total_entries = velo_rd64_le(z64 + 32);
                out_eocd->cd_size = velo_rd64_le(z64 + 40);
                out_eocd->cd_offset = velo_rd64_le(z64 + 48);
                out_eocd->is_zip64 = true;
            }
        }
    }

    return out_eocd->cd_offset + out_eocd->cd_size <= file_size;
}

static int velo_inspect_zip(int fd, uint64_t file_size, const VeloZipEOCD *eocd, VeloArchiveTree *out_tree) {
    snprintf(out_tree->format, sizeof(out_tree->format), eocd->is_zip64 ? "ZIP64" : "ZIP");

    if (eocd->total_entries > VELO_ARCHIVE_MAX_ENTRIES) {
        out_tree->rejected_unsafe = true;
        snprintf(out_tree->safety_reason, sizeof(out_tree->safety_reason),
                 "ZIP declares %llu entries (max %u)",
                 (unsigned long long)eocd->total_entries, VELO_ARCHIVE_MAX_ENTRIES);
        return 0;
    }

    if (eocd->cd_size == 0 || eocd->cd_size > (256ULL * 1024ULL * 1024ULL)) {
        return eocd->cd_size == 0 ? 0 : -EFBIG;
    }

    uint8_t *cd = (uint8_t *)malloc((size_t)eocd->cd_size);
    if (!cd) return -ENOMEM;
    if (!velo_pread_exact(fd, cd, (size_t)eocd->cd_size, eocd->cd_offset)) {
        free(cd);
        return -EIO;
    }

    size_t cap = 0;
    size_t pos = 0;
    size_t cd_len = (size_t)eocd->cd_size;

    while (pos + 46u <= cd_len) {
        if (velo_rd32_le(cd + pos) != 0x02014B50u) break;

        uint16_t method = velo_rd16_le(cd + pos + 10);
        uint32_t comp32 = velo_rd32_le(cd + pos + 20);
        uint32_t uncomp32 = velo_rd32_le(cd + pos + 24);
        uint16_t name_len = velo_rd16_le(cd + pos + 28);
        uint16_t extra_len = velo_rd16_le(cd + pos + 30);
        uint16_t comment_len = velo_rd16_le(cd + pos + 32);
        uint32_t lhoff32 = velo_rd32_le(cd + pos + 42);

        size_t rec_total = 46u + (size_t)name_len + (size_t)extra_len + (size_t)comment_len;
        if (pos + rec_total > cd_len) break;

        char *name = (char *)malloc((size_t)name_len + 1u);
        if (!name) {
            free(cd);
            return -ENOMEM;
        }
        memcpy(name, cd + pos + 46u, name_len);
        name[name_len] = '\0';

        uint64_t comp = comp32;
        uint64_t uncomp = uncomp32;
        uint64_t lhoff = lhoff32;

        if (comp32 == 0xFFFFFFFFu || uncomp32 == 0xFFFFFFFFu || lhoff32 == 0xFFFFFFFFu) {
            const uint8_t *ex = cd + pos + 46u + name_len;
            size_t epos = 0;
            while (epos + 4u <= extra_len) {
                uint16_t tag = velo_rd16_le(ex + epos);
                uint16_t esz = velo_rd16_le(ex + epos + 2);
                epos += 4u;
                if (epos + esz > extra_len) break;
                if (tag == 0x0001u) {
                    size_t zpos = 0;
                    if (uncomp32 == 0xFFFFFFFFu && zpos + 8u <= esz) {
                        uncomp = velo_rd64_le(ex + epos + zpos);
                        zpos += 8u;
                    }
                    if (comp32 == 0xFFFFFFFFu && zpos + 8u <= esz) {
                        comp = velo_rd64_le(ex + epos + zpos);
                        zpos += 8u;
                    }
                    if (lhoff32 == 0xFFFFFFFFu && zpos + 8u <= esz) {
                        lhoff = velo_rd64_le(ex + epos + zpos);
                    }
                    break;
                }
                epos += esz;
            }
        }

        bool is_dir = (name_len > 0 && name[name_len - 1u] == '/');
        bool ok = velo_archive_push_entry(out_tree, &cap, name, uncomp, comp, is_dir, method, lhoff, true);
        free(name);
        if (!ok) {
            free(cd);
            return out_tree->rejected_unsafe ? 0 : -ENOMEM;
        }
        pos += rec_total;
    }

    (void)file_size;
    free(cd);
    return 0;
}

/* =========================================================================
 * TAR / TAR.GZ / TAR.BZ2 Streaming Inspector & Extractor
 * ========================================================================= */

typedef enum {
    VELO_STREAM_RAW   = 0,
    VELO_STREAM_GZIP  = 1,
    VELO_STREAM_BZIP2 = 2
} VeloTarCompression;

typedef struct {
    int fd;
    VeloTarCompression comp;
    z_stream zs;
    bz_stream bzs;
    bool z_init;
    bool bz_init;
    uint8_t in_buf[32768];
    size_t in_pos;
    size_t in_avail;
    bool eof_reached;
} VeloTarStream;

static bool velo_tar_stream_init(VeloTarStream *ts, int fd, VeloTarCompression comp) {
    memset(ts, 0, sizeof(*ts));
    ts->fd = fd;
    ts->comp = comp;
    if (lseek(fd, 0, SEEK_SET) < 0) return false;

    if (comp == VELO_STREAM_GZIP) {
        if (inflateInit2(&ts->zs, 16 + MAX_WBITS) != Z_OK) return false;
        ts->z_init = true;
    } else if (comp == VELO_STREAM_BZIP2) {
        if (BZ2_bzDecompressInit(&ts->bzs, 0, 0) != BZ_OK) return false;
        ts->bz_init = true;
    }
    return true;
}

static void velo_tar_stream_close(VeloTarStream *ts) {
    if (ts->z_init) inflateEnd(&ts->zs);
    if (ts->bz_init) BZ2_bzDecompressEnd(&ts->bzs);
}

static ssize_t velo_tar_stream_read(VeloTarStream *ts, uint8_t *out, size_t len) {
    size_t total = 0;
    while (total < len) {
        if (ts->comp == VELO_STREAM_RAW) {
            ssize_t n = read(ts->fd, out + total, len - total);
            if (n < 0) {
                if (errno == EINTR) continue;
                return -1;
            }
            if (n == 0) break;
            total += (size_t)n;
        } else if (ts->comp == VELO_STREAM_GZIP) {
            if (ts->zs.avail_in == 0 && !ts->eof_reached) {
                ssize_t n = read(ts->fd, ts->in_buf, sizeof(ts->in_buf));
                if (n < 0) {
                    if (errno == EINTR) continue;
                    return -1;
                }
                if (n == 0) ts->eof_reached = true;
                ts->zs.next_in = ts->in_buf;
                ts->zs.avail_in = (uInt)n;
            }
            ts->zs.next_out = out + total;
            ts->zs.avail_out = (uInt)(len - total);
            uInt before = ts->zs.avail_out;
            int rc = inflate(&ts->zs, Z_NO_FLUSH);
            total += (size_t)(before - ts->zs.avail_out);
            if (rc == Z_STREAM_END) break;
            if (rc != Z_OK && rc != Z_BUF_ERROR) return -1;
            if (ts->eof_reached && ts->zs.avail_in == 0 && before == ts->zs.avail_out) break;
        } else {
            if (ts->bzs.avail_in == 0 && !ts->eof_reached) {
                ssize_t n = read(ts->fd, ts->in_buf, sizeof(ts->in_buf));
                if (n < 0) {
                    if (errno == EINTR) continue;
                    return -1;
                }
                if (n == 0) ts->eof_reached = true;
                ts->bzs.next_in = (char *)ts->in_buf;
                ts->bzs.avail_in = (unsigned int)n;
            }
            ts->bzs.next_out = (char *)(out + total);
            ts->bzs.avail_out = (unsigned int)(len - total);
            unsigned int before = ts->bzs.avail_out;
            int rc = BZ2_bzDecompress(&ts->bzs);
            total += (size_t)(before - ts->bzs.avail_out);
            if (rc == BZ_STREAM_END) break;
            if (rc != BZ_OK) return -1;
            if (ts->eof_reached && ts->bzs.avail_in == 0 && before == ts->bzs.avail_out) break;
        }
    }
    return (ssize_t)total;
}

static bool velo_tar_stream_skip(VeloTarStream *ts, uint64_t bytes) {
    uint8_t scratch[16384];
    while (bytes > 0) {
        size_t chunk = (bytes > sizeof(scratch)) ? sizeof(scratch) : (size_t)bytes;
        ssize_t n = velo_tar_stream_read(ts, scratch, chunk);
        if (n <= 0) return false;
        bytes -= (uint64_t)n;
    }
    return true;
}

static bool velo_tar_parse_octal(const uint8_t *p, size_t len, uint64_t *out_val) {
    if (len >= 1 && (p[0] & 0x80) != 0) {
        /* GNU base-256 */
        uint64_t v = (uint64_t)(p[0] & 0x7F);
        for (size_t i = 1; i < len; i++) {
            v = (v << 8) | p[i];
        }
        *out_val = v;
        return true;
    }
    uint64_t v = 0;
    size_t i = 0;
    while (i < len && (p[i] == ' ' || p[i] == '\0')) i++;
    while (i < len && p[i] >= '0' && p[i] <= '7') {
        v = (v << 3) | (uint64_t)(p[i] - '0');
        i++;
    }
    *out_val = v;
    return true;
}

static bool velo_tar_header_valid(const uint8_t hdr[512]) {
    uint64_t stored = 0;
    velo_tar_parse_octal(hdr + 148, 8, &stored);
    uint64_t sum = 0;
    for (int i = 0; i < 512; i++) {
        sum += (i >= 148 && i < 156) ? (uint64_t)' ' : (uint64_t)hdr[i];
    }
    return sum == stored;
}

static int velo_inspect_tar(int fd, uint64_t file_size, VeloTarCompression comp, VeloArchiveTree *out_tree) {
    snprintf(out_tree->format, sizeof(out_tree->format),
             comp == VELO_STREAM_GZIP ? "TAR.GZ" :
             (comp == VELO_STREAM_BZIP2 ? "TAR.BZ2" : "TAR"));

    VeloTarStream ts;
    if (!velo_tar_stream_init(&ts, fd, comp)) return -EIO;

    size_t cap = 0;
    char *long_name = NULL;
    uint8_t hdr[512];

    while (true) {
        ssize_t n = velo_tar_stream_read(&ts, hdr, 512u);
        if (n < 512) break;

        bool all_zero = true;
        for (int i = 0; i < 512; i++) {
            if (hdr[i] != 0) {
                all_zero = false;
                break;
            }
        }
        if (all_zero) break;
        if (!velo_tar_header_valid(hdr)) break;

        uint64_t size = 0;
        velo_tar_parse_octal(hdr + 124, 12, &size);
        char typeflag = (char)hdr[156];

        if (size > VELO_ARCHIVE_MAX_SINGLE_BYTES) {
            out_tree->rejected_unsafe = true;
            snprintf(out_tree->safety_reason, sizeof(out_tree->safety_reason),
                     "TAR entry size exceeds 64 GB limit");
            break;
        }

        uint64_t padded = (size + 511ULL) & ~511ULL;

        if (typeflag == 'L') {
            free(long_name);
            long_name = NULL;
            if (size > 0 && size <= 65536u) {
                long_name = (char *)malloc((size_t)size + 1u);
                if (long_name) {
                    if (velo_tar_stream_read(&ts, (uint8_t *)long_name, (size_t)size) == (ssize_t)size) {
                        long_name[size] = '\0';
                        if (padded > size) (void)velo_tar_stream_skip(&ts, padded - size);
                        continue;
                    }
                    free(long_name);
                    long_name = NULL;
                }
            }
            (void)velo_tar_stream_skip(&ts, padded);
            continue;
        }

        if (typeflag == 'x' || typeflag == 'g') {
            (void)velo_tar_stream_skip(&ts, padded);
            continue;
        }

        char full_name[1024];
        if (long_name) {
            snprintf(full_name, sizeof(full_name), "%s", long_name);
            free(long_name);
            long_name = NULL;
        } else {
            char name_part[101];
            char prefix_part[156];
            memcpy(name_part, hdr, 100);
            name_part[100] = '\0';
            memcpy(prefix_part, hdr + 345, 155);
            prefix_part[155] = '\0';
            if (prefix_part[0] != '\0') {
                snprintf(full_name, sizeof(full_name), "%s/%s", prefix_part, name_part);
            } else {
                snprintf(full_name, sizeof(full_name), "%s", name_part);
            }
        }

        bool is_dir = (typeflag == '5') || (full_name[0] != '\0' && full_name[strlen(full_name) - 1u] == '/');
        if (full_name[0] != '\0') {
            /* Strip harmless leading "./" common in tar archives */
            const char *clean = full_name;
            while (clean[0] == '.' && clean[1] == '/') clean += 2;
            if (*clean == '\0') clean = ".";

            if (!velo_archive_push_entry(out_tree, &cap, clean, size, 0, is_dir, (uint32_t)comp, 0, false)) {
                break;
            }
            if (comp != VELO_STREAM_RAW && file_size > 0 &&
                out_tree->total_uncompressed > file_size * VELO_ARCHIVE_MAX_RATIO &&
                out_tree->total_uncompressed > (1024ULL * 1024ULL)) {
                out_tree->rejected_unsafe = true;
                snprintf(out_tree->safety_reason, sizeof(out_tree->safety_reason),
                         "Compressed TAR exceeds %llux expansion ratio",
                         (unsigned long long)VELO_ARCHIVE_MAX_RATIO);
                break;
            }
        }

        if (padded > 0 && !velo_tar_stream_skip(&ts, padded)) break;
    }

    free(long_name);
    if (out_tree->total_compressed == 0) {
        out_tree->total_compressed = file_size;
    }
    velo_tar_stream_close(&ts);
    return 0;
}

/* =========================================================================
 * .pkg (XAR) Inspector & Extractor
 * ========================================================================= */

static int velo_inspect_xar(const char *path, VeloArchiveTree *out_tree) {
    snprintf(out_tree->format, sizeof(out_tree->format), "PKG (XAR)");

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    xar_t x = xar_open(path, READ);
#pragma clang diagnostic pop
    if (!x) return -EINVAL;

    xar_iter_t iter = xar_iter_new();
    if (!iter) {
        xar_close(x);
        return -ENOMEM;
    }

    size_t cap = 0;
    for (xar_file_t f = xar_file_first(x, iter); f != NULL; f = xar_file_next(iter)) {
        char *spath = NULL;
        if (__builtin_available(macOS 12.0, *)) {
            spath = xar_get_safe_path(f);
        } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
            spath = xar_get_path(f);
#pragma clang diagnostic pop
        }
        if (!spath) continue;

        const char *type_val = NULL;
        const char *size_val = NULL;
        const char *len_val = NULL;
        (void)xar_prop_get(f, "type", &type_val);
        (void)xar_prop_get(f, "data/size", &size_val);
        (void)xar_prop_get(f, "data/length", &len_val);

        bool is_dir = (type_val && strcmp(type_val, "directory") == 0);
        uint64_t uncomp = size_val ? strtoull(size_val, NULL, 10) : 0ULL;
        uint64_t comp = len_val ? strtoull(len_val, NULL, 10) : 0ULL;

        bool ok = velo_archive_push_entry(out_tree, &cap, spath, uncomp, comp, is_dir, 0, 0, true);
        free(spath);
        if (!ok) break;
    }

    xar_iter_free(iter);
    xar_close(x);
    return 0;
}

/* =========================================================================
 * .dmg (UDIF koly + XML plist) Inspector
 * ========================================================================= */

static int velo_inspect_dmg(int fd, uint64_t file_size, VeloArchiveTree *out_tree) {
    if (file_size < 512u) return -EINVAL;
    uint8_t koly[512];
    if (!velo_pread_exact(fd, koly, 512u, file_size - 512u)) return -EIO;
    if (memcmp(koly, "koly", 4) != 0) return -EINVAL;

    snprintf(out_tree->format, sizeof(out_tree->format), "DMG (UDIF)");
    uint64_t xml_offset = velo_rd64_be(koly + 216);
    uint64_t xml_length = velo_rd64_be(koly + 224);
    uint64_t sector_count = velo_rd64_be(koly + 492);

    if (xml_length == 0 || xml_length > VELO_ARCHIVE_DMG_MAX_XML ||
        xml_offset + xml_length > file_size - 512u) {
        size_t cap = 0;
        (void)velo_archive_push_entry(out_tree, &cap, "UDIF_Image.dmg", sector_count * 512ULL, file_size, false, 0, 0, false);
        return 0;
    }

    char *xml = (char *)malloc((size_t)xml_length + 1u);
    if (!xml) return -ENOMEM;
    if (!velo_pread_exact(fd, xml, (size_t)xml_length, xml_offset)) {
        free(xml);
        return -EIO;
    }
    xml[xml_length] = '\0';

    /* Parse partition <key>Name</key><string>...</string> entries inside XML plist */
    size_t cap = 0;
    const char *cursor = xml;
    while ((cursor = strstr(cursor, "<key>Name</key>")) != NULL) {
        cursor += 15;
        const char *s_open = strstr(cursor, "<string>");
        const char *s_close = s_open ? strstr(s_open + 8, "</string>") : NULL;
        if (!s_open || !s_close) break;

        size_t nlen = (size_t)(s_close - (s_open + 8));
        if (nlen > 0 && nlen < 512u) {
            char part_name[512];
            memcpy(part_name, s_open + 8, nlen);
            part_name[nlen] = '\0';
            if (!velo_archive_is_unsafe_path(part_name)) {
                if (!velo_archive_push_entry(out_tree, &cap, part_name, 0, 0, false, 0, 0, false)) {
                    break;
                }
            }
        }
        cursor = s_close + 9;
    }

    if (out_tree->count == 0) {
        (void)velo_archive_push_entry(out_tree, &cap, "UDIF_Partition", sector_count * 512ULL, file_size, false, 0, 0, false);
    }
    out_tree->total_compressed = file_size;
    free(xml);
    return 0;
}

/* =========================================================================
 * Public API
 * ========================================================================= */

int velo_archive_inspect(const char *path, VeloArchiveTree *out_tree) {
    if (!out_tree) return -EINVAL;
    memset(out_tree, 0, sizeof(*out_tree));
    if (!path || !*path) return -EINVAL;

    int fd = -1;
    uint64_t file_size = 0;
    if (!velo_archive_open_safe(path, &fd, &file_size)) {
        return -EACCES;
    }

    uint8_t head[512];
    size_t head_read = (file_size < sizeof(head)) ? (size_t)file_size : sizeof(head);
    if (head_read > 0 && !velo_pread_exact(fd, head, head_read, 0)) {
        close(fd);
        return -EIO;
    }

    int rc = -EINVAL;

    /* 1. XAR / .pkg */
    if (head_read >= 4 && memcmp(head, "xar!", 4) == 0) {
        close(fd);
        return velo_inspect_xar(path, out_tree);
    }

    /* 2. DMG (koly trailer in last 512 bytes) */
    if (file_size >= 512u) {
        uint8_t koly_sig[4];
        if (velo_pread_exact(fd, koly_sig, 4u, file_size - 512u) && memcmp(koly_sig, "koly", 4) == 0) {
            rc = velo_inspect_dmg(fd, file_size, out_tree);
            close(fd);
            return rc;
        }
    }

    /* 3. ZIP / ZIP64 / WHL / JAR / APK / IPA */
    VeloZipEOCD eocd;
    if (velo_zip_find_eocd(fd, file_size, &eocd)) {
        rc = velo_inspect_zip(fd, file_size, &eocd, out_tree);
        close(fd);
        return rc;
    }

    /* 4. TAR.GZ / TAR.BZ2 / raw TAR */
    if (head_read >= 2 && head[0] == 0x1F && head[1] == 0x8B) {
        rc = velo_inspect_tar(fd, file_size, VELO_STREAM_GZIP, out_tree);
        close(fd);
        return rc;
    }
    if (head_read >= 3 && memcmp(head, "BZh", 3) == 0) {
        rc = velo_inspect_tar(fd, file_size, VELO_STREAM_BZIP2, out_tree);
        close(fd);
        return rc;
    }
    if (head_read >= 512u && (memcmp(head + 257, "ustar", 5) == 0 || velo_tar_header_valid(head))) {
        rc = velo_inspect_tar(fd, file_size, VELO_STREAM_RAW, out_tree);
        close(fd);
        return rc;
    }

    close(fd);
    snprintf(out_tree->format, sizeof(out_tree->format), "Unknown");
    return -EFTYPE;
}

static int velo_zip_extract_entry_fd(
    int fd,
    uint64_t file_size,
    const VeloZipEOCD *eocd,
    const char *entry_path,
    uint64_t max_bytes,
    uint8_t **out_data,
    size_t *out_len
) {
    if (eocd->cd_size == 0 || eocd->cd_size > (256ULL * 1024ULL * 1024ULL)) return -EINVAL;
    uint8_t *cd = (uint8_t *)malloc((size_t)eocd->cd_size);
    if (!cd) return -ENOMEM;
    if (!velo_pread_exact(fd, cd, (size_t)eocd->cd_size, eocd->cd_offset)) {
        free(cd);
        return -EIO;
    }

    size_t pos = 0;
    size_t cd_len = (size_t)eocd->cd_size;
    int rc = -ENOENT;

    while (pos + 46u <= cd_len) {
        if (velo_rd32_le(cd + pos) != 0x02014B50u) break;

        uint16_t method = velo_rd16_le(cd + pos + 10);
        uint32_t comp32 = velo_rd32_le(cd + pos + 20);
        uint32_t uncomp32 = velo_rd32_le(cd + pos + 24);
        uint16_t name_len = velo_rd16_le(cd + pos + 28);
        uint16_t extra_len = velo_rd16_le(cd + pos + 30);
        uint16_t comment_len = velo_rd16_le(cd + pos + 32);
        uint32_t lhoff32 = velo_rd32_le(cd + pos + 42);
        size_t rec_total = 46u + (size_t)name_len + (size_t)extra_len + (size_t)comment_len;
        if (pos + rec_total > cd_len) break;

        if (strlen(entry_path) == name_len && memcmp(cd + pos + 46u, entry_path, name_len) == 0) {
            uint64_t comp = comp32;
            uint64_t uncomp = uncomp32;
            uint64_t lhoff = lhoff32;

            if (comp32 == 0xFFFFFFFFu || uncomp32 == 0xFFFFFFFFu || lhoff32 == 0xFFFFFFFFu) {
                const uint8_t *ex = cd + pos + 46u + name_len;
                size_t epos = 0;
                while (epos + 4u <= extra_len) {
                    uint16_t tag = velo_rd16_le(ex + epos);
                    uint16_t esz = velo_rd16_le(ex + epos + 2);
                    epos += 4u;
                    if (epos + esz > extra_len) break;
                    if (tag == 0x0001u) {
                        size_t zpos = 0;
                        if (uncomp32 == 0xFFFFFFFFu && zpos + 8u <= esz) {
                            uncomp = velo_rd64_le(ex + epos + zpos);
                            zpos += 8u;
                        }
                        if (comp32 == 0xFFFFFFFFu && zpos + 8u <= esz) {
                            comp = velo_rd64_le(ex + epos + zpos);
                            zpos += 8u;
                        }
                        if (lhoff32 == 0xFFFFFFFFu && zpos + 8u <= esz) {
                            lhoff = velo_rd64_le(ex + epos + zpos);
                        }
                        break;
                    }
                    epos += esz;
                }
            }

            if (uncomp > max_bytes || (comp > 0 && uncomp > comp * VELO_ARCHIVE_MAX_RATIO && uncomp > (1024ULL * 1024ULL))) {
                rc = -EFBIG;
                break;
            }
            if (method != 0 && method != 8) {
                rc = -ENOTSUP;
                break;
            }

            uint8_t lfh[30];
            if (lhoff + 30ULL > file_size || !velo_pread_exact(fd, lfh, 30u, lhoff) ||
                velo_rd32_le(lfh) != 0x04034B50u) {
                rc = -EIO;
                break;
            }
            uint16_t l_nlen = velo_rd16_le(lfh + 26);
            uint16_t l_elen = velo_rd16_le(lfh + 28);
            uint64_t data_off = lhoff + 30ULL + l_nlen + l_elen;
            if (data_off + comp > file_size) {
                rc = -EIO;
                break;
            }

            if (uncomp == 0) {
                uint8_t *empty = (uint8_t *)malloc(1u);
                if (!empty) { rc = -ENOMEM; break; }
                empty[0] = 0;
                *out_data = empty;
                *out_len = 0;
                rc = 0;
                break;
            }

            uint8_t *comp_buf = (uint8_t *)malloc((size_t)(comp > 0 ? comp : 1u));
            uint8_t *out_buf = (uint8_t *)malloc((size_t)uncomp + 1u);
            if (!comp_buf || !out_buf) {
                free(comp_buf);
                free(out_buf);
                rc = -ENOMEM;
                break;
            }

            if (comp > 0 && !velo_pread_exact(fd, comp_buf, (size_t)comp, data_off)) {
                free(comp_buf);
                free(out_buf);
                rc = -EIO;
                break;
            }

            if (method == 0) {
                size_t copy_len = (comp < uncomp) ? (size_t)comp : (size_t)uncomp;
                memcpy(out_buf, comp_buf, copy_len);
                out_buf[copy_len] = 0;
                *out_data = out_buf;
                *out_len = copy_len;
                free(comp_buf);
                rc = 0;
                break;
            }

            /* Deflate (method 8) with strict max_bytes output guard */
            z_stream zs;
            memset(&zs, 0, sizeof(zs));
            if (inflateInit2(&zs, -MAX_WBITS) != Z_OK) {
                free(comp_buf);
                free(out_buf);
                rc = -EIO;
                break;
            }
            zs.next_in = comp_buf;
            zs.avail_in = (uInt)comp;
            zs.next_out = out_buf;
            zs.avail_out = (uInt)uncomp;

            int zrc = inflate(&zs, Z_FINISH);
            size_t produced = (size_t)zs.total_out;
            inflateEnd(&zs);
            free(comp_buf);

            if ((zrc == Z_STREAM_END || zrc == Z_OK) && produced <= max_bytes) {
                out_buf[produced] = 0;
                *out_data = out_buf;
                *out_len = produced;
                rc = 0;
            } else {
                free(out_buf);
                rc = -EIO;
            }
            break;
        }
        pos += rec_total;
    }

    free(cd);
    return rc;
}

static int velo_tar_extract_entry_fd(
    int fd,
    VeloTarCompression comp,
    const char *entry_path,
    uint64_t max_bytes,
    uint8_t **out_data,
    size_t *out_len
) {
    VeloTarStream ts;
    if (!velo_tar_stream_init(&ts, fd, comp)) return -EIO;

    char *long_name = NULL;
    uint8_t hdr[512];
    int rc = -ENOENT;

    while (velo_tar_stream_read(&ts, hdr, 512u) == 512) {
        bool all_zero = true;
        for (int i = 0; i < 512; i++) {
            if (hdr[i] != 0) { all_zero = false; break; }
        }
        if (all_zero || !velo_tar_header_valid(hdr)) break;

        uint64_t size = 0;
        velo_tar_parse_octal(hdr + 124, 12, &size);
        char typeflag = (char)hdr[156];
        uint64_t padded = (size + 511ULL) & ~511ULL;

        if (typeflag == 'L') {
            free(long_name);
            long_name = NULL;
            if (size > 0 && size <= 65536u) {
                long_name = (char *)malloc((size_t)size + 1u);
                if (long_name && velo_tar_stream_read(&ts, (uint8_t *)long_name, (size_t)size) == (ssize_t)size) {
                    long_name[size] = '\0';
                    if (padded > size) (void)velo_tar_stream_skip(&ts, padded - size);
                    continue;
                }
                free(long_name);
                long_name = NULL;
            }
            (void)velo_tar_stream_skip(&ts, padded);
            continue;
        }
        if (typeflag == 'x' || typeflag == 'g') {
            (void)velo_tar_stream_skip(&ts, padded);
            continue;
        }

        char full_name[1024];
        if (long_name) {
            snprintf(full_name, sizeof(full_name), "%s", long_name);
            free(long_name);
            long_name = NULL;
        } else {
            char name_part[101];
            char prefix_part[156];
            memcpy(name_part, hdr, 100);
            name_part[100] = '\0';
            memcpy(prefix_part, hdr + 345, 155);
            prefix_part[155] = '\0';
            if (prefix_part[0] != '\0') snprintf(full_name, sizeof(full_name), "%s/%s", prefix_part, name_part);
            else snprintf(full_name, sizeof(full_name), "%s", name_part);
        }

        const char *clean = full_name;
        while (clean[0] == '.' && clean[1] == '/') clean += 2;
        if (*clean == '\0') clean = ".";

        if (strcmp(clean, entry_path) == 0 || strcmp(full_name, entry_path) == 0) {
            if (size > max_bytes) {
                rc = -EFBIG;
                break;
            }
            uint8_t *buf = (uint8_t *)malloc((size_t)size + 1u);
            if (!buf) { rc = -ENOMEM; break; }
            if (size > 0 && velo_tar_stream_read(&ts, buf, (size_t)size) != (ssize_t)size) {
                free(buf);
                rc = -EIO;
                break;
            }
            buf[size] = 0;
            *out_data = buf;
            *out_len = (size_t)size;
            rc = 0;
            break;
        }

        if (padded > 0 && !velo_tar_stream_skip(&ts, padded)) break;
    }

    free(long_name);
    velo_tar_stream_close(&ts);
    return rc;
}

int velo_archive_extract_entry_mem(
    const char *archive_path,
    const char *entry_path,
    uint64_t max_bytes,
    uint8_t **out_data,
    size_t *out_len
) {
    if (out_data) *out_data = NULL;
    if (out_len) *out_len = 0;
    if (!archive_path || !entry_path || !out_data || !out_len) return -EINVAL;
    if (velo_archive_is_unsafe_path(entry_path)) return -EACCES;

    if (max_bytes == 0) max_bytes = VELO_ARCHIVE_DEFAULT_EXTRACT_CAP;
    if (max_bytes > VELO_ARCHIVE_MAX_SINGLE_BYTES) max_bytes = VELO_ARCHIVE_MAX_SINGLE_BYTES;

    int fd = -1;
    uint64_t file_size = 0;
    if (!velo_archive_open_safe(archive_path, &fd, &file_size)) {
        return -EACCES;
    }

    uint8_t head[512];
    size_t head_read = (file_size < sizeof(head)) ? (size_t)file_size : sizeof(head);
    if (head_read > 0 && !velo_pread_exact(fd, head, head_read, 0)) {
        close(fd);
        return -EIO;
    }

    if (head_read >= 4 && memcmp(head, "xar!", 4) == 0) {
        close(fd);
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
        xar_t x = xar_open(archive_path, READ);
#pragma clang diagnostic pop
        if (!x) return -EINVAL;
        xar_iter_t iter = xar_iter_new();
        int rc = -ENOENT;
        for (xar_file_t f = xar_file_first(x, iter); f != NULL; f = xar_file_next(iter)) {
            char *spath = NULL;
            if (__builtin_available(macOS 12.0, *)) spath = xar_get_safe_path(f);
            else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
                spath = xar_get_path(f);
#pragma clang diagnostic pop
            }
            if (!spath) continue;
            bool match = (strcmp(spath, entry_path) == 0);
            free(spath);
            if (match) {
                const char *size_val = NULL;
                (void)xar_prop_get(f, "data/size", &size_val);
                uint64_t sz = size_val ? strtoull(size_val, NULL, 10) : 0ULL;
                if (sz > max_bytes) { rc = -EFBIG; break; }
                char *buf = NULL;
                size_t bufsz = 0;
                if (xar_extract_tobuffersz(x, f, &buf, &bufsz) == 0 && buf) {
                    if (bufsz > max_bytes) {
                        free(buf);
                        rc = -EFBIG;
                    } else {
                        *out_data = (uint8_t *)buf;
                        *out_len = bufsz;
                        rc = 0;
                    }
                } else {
                    rc = -EIO;
                }
                break;
            }
        }
        xar_iter_free(iter);
        xar_close(x);
        return rc;
    }

    VeloZipEOCD eocd;
    if (velo_zip_find_eocd(fd, file_size, &eocd)) {
        int rc = velo_zip_extract_entry_fd(fd, file_size, &eocd, entry_path, max_bytes, out_data, out_len);
        close(fd);
        return rc;
    }

    int rc = -ENOTSUP;
    if (head_read >= 2 && head[0] == 0x1F && head[1] == 0x8B) {
        rc = velo_tar_extract_entry_fd(fd, VELO_STREAM_GZIP, entry_path, max_bytes, out_data, out_len);
    } else if (head_read >= 3 && memcmp(head, "BZh", 3) == 0) {
        rc = velo_tar_extract_entry_fd(fd, VELO_STREAM_BZIP2, entry_path, max_bytes, out_data, out_len);
    } else if (head_read >= 512u && (memcmp(head + 257, "ustar", 5) == 0 || velo_tar_header_valid(head))) {
        rc = velo_tar_extract_entry_fd(fd, VELO_STREAM_RAW, entry_path, max_bytes, out_data, out_len);
    }

    close(fd);
    return rc;
}

void velo_archive_free(VeloArchiveTree *tree) {
    if (!tree) return;
    if (tree->entries) {
        for (size_t i = 0; i < tree->count; i++) {
            free(tree->entries[i].path);
        }
        free(tree->entries);
    }
    memset(tree, 0, sizeof(*tree));
}
