#include "velo_internal.h"

#include <CoreFoundation/CoreFoundation.h>
#include <errno.h>
#include <fcntl.h>
#include <grp.h>
#include <libproc.h>
#include <limits.h>
#include <pwd.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/acl.h>
#include <sys/attr.h>
#include <sys/proc_info.h>
#include <sys/stat.h>
#include <sys/vnode.h>
#include <sys/xattr.h>
#include <time.h>
#include <unistd.h>

/* =========================================================================
 * 1. Permission, BSD Flags & ACL Formatters
 * ========================================================================= */

static void format_perm_symbolic(mode_t mode, char out[16]) {
    char type = '-';
    if (S_ISDIR(mode)) type = 'd';
    else if (S_ISLNK(mode)) type = 'l';
    else if (S_ISCHR(mode)) type = 'c';
    else if (S_ISBLK(mode)) type = 'b';
    else if (S_ISFIFO(mode)) type = 'p';
    else if (S_ISSOCK(mode)) type = 's';

    out[0] = type;
    out[1] = (mode & S_IRUSR) ? 'r' : '-';
    out[2] = (mode & S_IWUSR) ? 'w' : '-';
    out[3] = (mode & S_ISUID) ? ((mode & S_IXUSR) ? 's' : 'S') : ((mode & S_IXUSR) ? 'x' : '-');
    out[4] = (mode & S_IRGRP) ? 'r' : '-';
    out[5] = (mode & S_IWGRP) ? 'w' : '-';
    out[6] = (mode & S_ISGID) ? ((mode & S_IXGRP) ? 's' : 'S') : ((mode & S_IXGRP) ? 'x' : '-');
    out[7] = (mode & S_IROTH) ? 'r' : '-';
    out[8] = (mode & S_IWOTH) ? 'w' : '-';
    out[9] = (mode & S_ISVTX) ? ((mode & S_IXOTH) ? 't' : 'T') : ((mode & S_IXOTH) ? 'x' : '-');
    out[10] = '\0';
}

static void append_flag_token(char *buf, size_t cap, size_t *pos, const char *tok) {
    size_t tlen = strlen(tok);
    if (*pos > 0u) {
        if (*pos + 1u >= cap) return;
        buf[(*pos)++] = ',';
    }
    if (*pos + tlen >= cap) {
        tlen = (cap > *pos + 1u) ? (cap - *pos - 1u) : 0u;
    }
    if (tlen > 0u) {
        memcpy(buf + *pos, tok, tlen);
        *pos += tlen;
    }
    buf[*pos] = '\0';
}

static void format_bsd_flags(uint32_t flags, char *out, size_t cap) {
    if (cap == 0u) return;
    out[0] = '\0';
    size_t pos = 0u;

    static const struct {
        uint32_t    bit;
        const char *name;
    } FLAG_NAMES[] = {
        { UF_NODUMP,     "nodump" },
        { UF_IMMUTABLE,  "uchg" },
        { UF_APPEND,     "uappnd" },
        { UF_OPAQUE,     "opaque" },
        { UF_COMPRESSED, "compressed" },
        { UF_TRACKED,    "tracked" },
        { UF_DATAVAULT,  "datavault" },
        { UF_HIDDEN,     "hidden" },
        { SF_ARCHIVED,   "arch" },
        { SF_IMMUTABLE,  "schg" },
        { SF_APPEND,     "sappnd" },
        { SF_RESTRICTED, "restricted" },
        { SF_NOUNLINK,   "sunlink" },
        { SF_FIRMLINK,   "firmlink" },
        { SF_DATALESS,   "dataless" }
    };

    for (size_t i = 0; i < sizeof(FLAG_NAMES) / sizeof(FLAG_NAMES[0]); i++) {
        if (flags & FLAG_NAMES[i].bit) {
            append_flag_token(out, cap, &pos, FLAG_NAMES[i].name);
        }
    }

    if (pos == 0u) {
        snprintf(out, cap, "none");
    }
}

static void inspect_acl_summary(const char *path, char *out, size_t cap) {
    if (cap == 0u) return;
    snprintf(out, cap, "None");

    acl_t acl = acl_get_link_np(path, ACL_TYPE_EXTENDED);
    if (!acl) {
        return;
    }

    ssize_t txt_len = 0;
    char *txt = acl_to_text(acl, &txt_len);
    if (txt && txt_len > 0) {
        /* Count rule lines (skip first header line "!#acl 1" if present) */
        size_t rule_count = 0u;
        char first_rule[160] = {0};
        const char *p = txt;
        const char *end = txt + txt_len;
        while (p < end) {
            const char *nl = memchr(p, '\n', (size_t)(end - p));
            size_t line_len = nl ? (size_t)(nl - p) : (size_t)(end - p);
            if (line_len > 0u && !(line_len >= 2u && p[0] == '!' && p[1] == '#')) {
                if (rule_count == 0u) {
                    size_t cpy = (line_len < sizeof(first_rule) - 1u) ? line_len : (sizeof(first_rule) - 1u);
                    memcpy(first_rule, p, cpy);
                    first_rule[cpy] = '\0';
                }
                rule_count++;
            }
            if (!nl) break;
            p = nl + 1;
        }
        if (rule_count > 0u) {
            snprintf(out, cap, "%zu rule%s (%s)", rule_count, rule_count == 1u ? "" : "s", first_rule);
        }
        acl_free(txt);
    }
    acl_free(acl);
}

/* =========================================================================
 * 2. Extended Attribute & Binary Plist / Quarantine Decoders
 * ========================================================================= */

static void append_str(char *dst, size_t cap, size_t *pos, const char *src) {
    if (!src || !*src || *pos + 1u >= cap) return;
    size_t n = strlen(src);
    size_t avail = cap - 1u - *pos;
    if (n > avail) n = avail;
    memcpy(dst + *pos, src, n);
    *pos += n;
    dst[*pos] = '\0';
}

static void format_cf_type(CFTypeRef obj, char *out, size_t cap, size_t *pos, int depth) {
    if (!obj || depth > 4 || *pos + 4u >= cap) return;
    CFTypeID tid = CFGetTypeID(obj);

    if (tid == CFStringGetTypeID()) {
        char buf[512];
        if (CFStringGetCString((CFStringRef)obj, buf, (CFIndex)sizeof(buf), kCFStringEncodingUTF8)) {
            append_str(out, cap, pos, buf);
        }
    } else if (tid == CFNumberGetTypeID()) {
        CFNumberRef num = (CFNumberRef)obj;
        if (CFNumberIsFloatType(num)) {
            double d = 0.0;
            CFNumberGetValue(num, kCFNumberDoubleType, &d);
            char buf[64];
            snprintf(buf, sizeof(buf), "%.4g", d);
            append_str(out, cap, pos, buf);
        } else {
            long long ll = 0;
            CFNumberGetValue(num, kCFNumberLongLongType, &ll);
            char buf[64];
            snprintf(buf, sizeof(buf), "%lld", ll);
            append_str(out, cap, pos, buf);
        }
    } else if (tid == CFBooleanGetTypeID()) {
        append_str(out, cap, pos, CFBooleanGetValue((CFBooleanRef)obj) ? "true" : "false");
    } else if (tid == CFDateGetTypeID()) {
        CFAbsoluteTime abs_t = CFDateGetAbsoluteTime((CFDateRef)obj);
        time_t unix_t = (time_t)(abs_t + kCFAbsoluteTimeIntervalSince1970);
        struct tm tm_utc;
        gmtime_r(&unix_t, &tm_utc);
        char buf[64];
        strftime(buf, sizeof(buf), "%Y-%m-%d %H:%M:%S UTC", &tm_utc);
        append_str(out, cap, pos, buf);
    } else if (tid == CFArrayGetTypeID()) {
        CFArrayRef arr = (CFArrayRef)obj;
        CFIndex cnt = CFArrayGetCount(arr);
        append_str(out, cap, pos, "[");
        for (CFIndex i = 0; i < cnt && i < 16; i++) {
            if (i > 0) append_str(out, cap, pos, ", ");
            format_cf_type(CFArrayGetValueAtIndex(arr, i), out, cap, pos, depth + 1);
        }
        if (cnt > 16) append_str(out, cap, pos, ", ...");
        append_str(out, cap, pos, "]");
    } else if (tid == CFDictionaryGetTypeID()) {
        CFDictionaryRef dict = (CFDictionaryRef)obj;
        CFIndex cnt = CFDictionaryGetCount(dict);
        if (cnt <= 0) {
            append_str(out, cap, pos, "{}");
            return;
        }
        CFIndex take = (cnt > 12) ? 12 : cnt;
        const void **keys = calloc((size_t)cnt, sizeof(void *));
        const void **vals = calloc((size_t)cnt, sizeof(void *));
        if (keys && vals) {
            CFDictionaryGetKeysAndValues(dict, keys, vals);
            append_str(out, cap, pos, "{");
            for (CFIndex i = 0; i < take; i++) {
                if (i > 0) append_str(out, cap, pos, ", ");
                format_cf_type((CFTypeRef)keys[i], out, cap, pos, depth + 1);
                append_str(out, cap, pos, ": ");
                format_cf_type((CFTypeRef)vals[i], out, cap, pos, depth + 1);
            }
            if (cnt > take) append_str(out, cap, pos, ", ...");
            append_str(out, cap, pos, "}");
        }
        free(keys);
        free(vals);
    } else if (tid == CFDataGetTypeID()) {
        CFIndex len = CFDataGetLength((CFDataRef)obj);
        char buf[48];
        snprintf(buf, sizeof(buf), "<%ld bytes>", (long)len);
        append_str(out, cap, pos, buf);
    }
}

static char *decode_bplist_preview(const uint8_t *data, size_t size) {
    CFDataRef cf_data = CFDataCreateWithBytesNoCopy(
        kCFAllocatorDefault, data, (CFIndex)size, kCFAllocatorNull
    );
    if (!cf_data) return NULL;

    CFPropertyListRef plist = CFPropertyListCreateWithData(
        kCFAllocatorDefault, cf_data, kCFPropertyListImmutable, NULL, NULL
    );
    CFRelease(cf_data);
    if (!plist) return NULL;

    char buf[1024];
    buf[0] = '\0';
    size_t pos = 0u;
    format_cf_type(plist, buf, sizeof(buf), &pos, 0);
    CFRelease(plist);

    return (pos > 0u) ? strdup(buf) : NULL;
}

static void decode_where_froms(const uint8_t *data, size_t size, char *out, size_t cap) {
    CFDataRef cf_data = CFDataCreateWithBytesNoCopy(
        kCFAllocatorDefault, data, (CFIndex)size, kCFAllocatorNull
    );
    if (!cf_data) return;

    CFPropertyListRef plist = CFPropertyListCreateWithData(
        kCFAllocatorDefault, cf_data, kCFPropertyListImmutable, NULL, NULL
    );
    CFRelease(cf_data);
    if (!plist) return;

    size_t pos = 0u;
    out[0] = '\0';
    if (CFGetTypeID(plist) == CFArrayGetTypeID()) {
        CFArrayRef arr = (CFArrayRef)plist;
        CFIndex cnt = CFArrayGetCount(arr);
        for (CFIndex i = 0; i < cnt; i++) {
            CFTypeRef elem = CFArrayGetValueAtIndex(arr, i);
            if (elem && CFGetTypeID(elem) == CFStringGetTypeID()) {
                char ubuf[512];
                if (CFStringGetCString((CFStringRef)elem, ubuf, (CFIndex)sizeof(ubuf), kCFStringEncodingUTF8) && ubuf[0] != '\0') {
                    if (pos > 0u) append_str(out, cap, &pos, ", ");
                    append_str(out, cap, &pos, ubuf);
                }
            }
        }
    } else {
        format_cf_type(plist, out, cap, &pos, 0);
    }
    CFRelease(plist);
}

static void decode_quarantine_string(const uint8_t *data, size_t size, char *out, size_t cap) {
    if (!data || size == 0u || cap == 0u) return;
    char raw[512];
    size_t cpy = (size < sizeof(raw) - 1u) ? size : (sizeof(raw) - 1u);
    memcpy(raw, data, cpy);
    raw[cpy] = '\0';
    while (cpy > 0u && (raw[cpy - 1u] == '\n' || raw[cpy - 1u] == '\r' || raw[cpy - 1u] == '\0')) {
        raw[--cpy] = '\0';
    }

    char *save = NULL;
    char *flags_s = strtok_r(raw, ";", &save);
    char *time_s  = strtok_r(NULL, ";", &save);
    char *agent_s = strtok_r(NULL, ";", &save);
    char *uuid_s  = strtok_r(NULL, ";", &save);

    char time_fmt[64] = "unknown";
    if (time_s && *time_s) {
        unsigned long long ts = strtoull(time_s, NULL, 16);
        if (ts > 0ULL) {
            time_t t = (time_t)ts;
            struct tm tm_utc;
            gmtime_r(&t, &tm_utc);
            strftime(time_fmt, sizeof(time_fmt), "%Y-%m-%d %H:%M:%S UTC", &tm_utc);
        }
    }

    snprintf(
        out, cap,
        "Agent: %s | Time: %s | Flags: 0x%s%s%s",
        (agent_s && *agent_s) ? agent_s : "unknown",
        time_fmt,
        (flags_s && *flags_s) ? flags_s : "0",
        (uuid_s && *uuid_s) ? " | UUID: " : "",
        (uuid_s && *uuid_s) ? uuid_s : ""
    );
}

static bool is_printable_utf8_text(const uint8_t *data, size_t size) {
    if (size == 0u) return false;
    size_t check_len = (size > 512u) ? 512u : size;
    for (size_t i = 0; i < check_len; i++) {
        uint8_t c = data[i];
        if (c == 0u) {
            /* Allow trailing single NUL */
            return (i == size - 1u && i > 0u);
        }
        if (c < 0x20u && c != '\n' && c != '\r' && c != '\t') {
            return false;
        }
    }
    return true;
}

static char *decode_xattr_entry(
    const char *name,
    const uint8_t *val,
    size_t size,
    VeloForensicsInfo *info
) {
    if (!val || size == 0u) {
        return strdup("<empty>");
    }

    if (strcmp(name, "com.apple.quarantine") == 0) {
        decode_quarantine_string(val, size, info->quarantine_summary, sizeof(info->quarantine_summary));
        return strdup(info->quarantine_summary);
    }

    if (strcmp(name, "com.apple.metadata:kMDItemWhereFroms") == 0) {
        decode_where_froms(val, size, info->where_froms, sizeof(info->where_froms));
        if (info->where_froms[0] != '\0') {
            return strdup(info->where_froms);
        }
    }

    if (size >= 8u && memcmp(val, "bplist00", 8u) == 0) {
        char *decoded = decode_bplist_preview(val, size);
        if (decoded) return decoded;
    }

    if (strcmp(name, "com.apple.provenance") == 0) {
        char buf[256];
        size_t pos = 0u;
        uint8_t ver = val[0];
        uint32_t flags = 0u;
        if (size >= 5u) memcpy(&flags, val + 1u, 4u);
        snprintf(buf, sizeof(buf), "v%u flags=0x%x (%zu B) hex=", (unsigned)ver, flags, size);
        pos = strlen(buf);
        size_t hex_n = (size > 24u) ? 24u : size;
        for (size_t i = 0; i < hex_n && pos + 3u < sizeof(buf); i++) {
            snprintf(buf + pos, sizeof(buf) - pos, "%02x", val[i]);
            pos += 2u;
        }
        return strdup(buf);
    }

    if (is_printable_utf8_text(val, size)) {
        size_t cap = (size > 256u) ? 256u : size;
        char *s = malloc(cap + 4u);
        if (!s) return NULL;
        memcpy(s, val, cap);
        s[cap] = '\0';
        if (size > 256u) strcpy(s + cap, "...");
        return s;
    }

    size_t hex_bytes = (size > 32u) ? 32u : size;
    char *hex = malloc(hex_bytes * 3u + 32u);
    if (!hex) return NULL;
    size_t pos = (size_t)snprintf(hex, 32u, "hex: ");
    for (size_t i = 0; i < hex_bytes; i++) {
        snprintf(hex + pos, 4u, "%02x ", val[i]);
        pos += 3u;
    }
    if (size > 32u) strcpy(hex + pos, "...");
    return hex;
}

static void inspect_xattrs(const char *path, VeloForensicsInfo *info) {
    ssize_t list_sz = listxattr(path, NULL, 0, XATTR_NOFOLLOW);
    if (list_sz <= 0) {
        return;
    }

    char *list_buf = malloc((size_t)list_sz + 1u);
    if (!list_buf) return;

    ssize_t actual_sz = listxattr(path, list_buf, (size_t)list_sz, XATTR_NOFOLLOW);
    if (actual_sz <= 0) {
        free(list_buf);
        return;
    }

    size_t count = 0u;
    for (ssize_t i = 0; i < actual_sz;) {
        size_t nlen = strnlen(list_buf + i, (size_t)(actual_sz - i));
        if (nlen == 0u) break;
        count++;
        i += (ssize_t)nlen + 1;
    }

    if (count == 0u) {
        free(list_buf);
        return;
    }

    VeloXattrEntry *entries = calloc(count, sizeof(VeloXattrEntry));
    if (!entries) {
        free(list_buf);
        return;
    }

    size_t out_idx = 0u;
    for (ssize_t i = 0; i < actual_sz && out_idx < count;) {
        const char *name = list_buf + i;
        size_t nlen = strnlen(name, (size_t)(actual_sz - i));
        if (nlen == 0u) break;
        i += (ssize_t)nlen + 1;

        ssize_t vsz = getxattr(path, name, NULL, 0, 0, XATTR_NOFOLLOW);
        if (vsz < 0) continue;

        uint8_t *vbuf = malloc((size_t)vsz + 1u);
        if (!vbuf) continue;
        ssize_t got = 0;
        if (vsz > 0) {
            got = getxattr(path, name, vbuf, (size_t)vsz, 0, XATTR_NOFOLLOW);
            if (got < 0) {
                free(vbuf);
                continue;
            }
        }
        vbuf[got] = 0u;

        entries[out_idx].name = strdup(name);
        entries[out_idx].value = vbuf;
        entries[out_idx].size = (size_t)got;
        entries[out_idx].decoded_preview = decode_xattr_entry(name, vbuf, (size_t)got, info);
        out_idx++;
    }

    free(list_buf);
    info->xattrs = entries;
    info->xattr_count = out_idx;
}

/* =========================================================================
 * 3. Magic Signature Detection (Regular, Non-Dataless Files Only)
 * ========================================================================= */

static bool looks_like_utf8_text(const uint8_t *buf, size_t n) {
    if (n == 0u) return false;
    size_t i = 0u;
    while (i < n) {
        uint8_t b = buf[i];
        if (b == 0u) return false;
        if (b < 0x80u) {
            if (b < 0x20u && b != '\n' && b != '\r' && b != '\t' && b != '\f') {
                return false;
            }
            i++;
        } else if ((b & 0xE0u) == 0xC0u) {
            if (i + 1u >= n) break;
            if ((buf[i + 1u] & 0xC0u) != 0x80u) return false;
            i += 2u;
        } else if ((b & 0xF0u) == 0xE0u) {
            if (i + 2u >= n) break;
            if ((buf[i + 1u] & 0xC0u) != 0x80u || (buf[i + 2u] & 0xC0u) != 0x80u) return false;
            i += 3u;
        } else if ((b & 0xF8u) == 0xF0u) {
            if (i + 3u >= n) break;
            if ((buf[i + 1u] & 0xC0u) != 0x80u || (buf[i + 2u] & 0xC0u) != 0x80u ||
                (buf[i + 3u] & 0xC0u) != 0x80u) return false;
            i += 4u;
        } else {
            return false;
        }
    }
    return true;
}

static void detect_magic_description(const char *path, uint64_t logical_bytes, char *out, size_t cap) {
    if (logical_bytes == 0ULL) {
        snprintf(out, cap, "Empty file (0 bytes)");
        return;
    }

    int fd = open(path, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) {
        snprintf(out, cap, "Unreadable regular file");
        return;
    }

    struct stat fst;
    if (fstat(fd, &fst) != 0 || (fst.st_flags & SF_DATALESS) || !S_ISREG(fst.st_mode)) {
        close(fd);
        snprintf(out, cap, "Cloud dataless placeholder");
        return;
    }

    uint8_t buf[4096];
    ssize_t nr = read(fd, buf, sizeof(buf));
    close(fd);

    if (nr <= 0) {
        snprintf(out, cap, "Empty or unreadable file");
        return;
    }
    size_t n = (size_t)nr;

    uint32_t m4 = 0u;
    if (n >= 4u) memcpy(&m4, buf, 4u);

    if (n >= 4u && (m4 == 0xFEEDFACFu || m4 == 0xCFFAEDFEu)) {
        snprintf(out, cap, "Mach-O 64-bit executable / library");
    } else if (n >= 4u && (m4 == 0xFEEDFACEu || m4 == 0xCEFAEDFEu)) {
        snprintf(out, cap, "Mach-O 32-bit executable / library");
    } else if (n >= 8u && (m4 == 0xBEBAFECA || m4 == 0xCAFEBABE || m4 == 0xBFBAFECA || m4 == 0xCAFEBABF)) {
        uint32_t nfat = ((uint32_t)buf[4] << 24) | ((uint32_t)buf[5] << 16) | ((uint32_t)buf[6] << 8) | buf[7];
        if (nfat > 0u && nfat <= 32u) {
            snprintf(out, cap, "Mach-O Universal (Fat) binary");
        } else {
            snprintf(out, cap, "Java class bytecode");
        }
    } else if (n >= 4u && memcmp(buf, "\x7f" "ELF", 4u) == 0) {
        snprintf(out, cap, "ELF binary");
    } else if (n >= 8u && memcmp(buf, "\x89PNG\r\n\x1a\n", 8u) == 0) {
        snprintf(out, cap, "PNG image");
    } else if (n >= 3u && buf[0] == 0xFFu && buf[1] == 0xD8u && buf[2] == 0xFFu) {
        snprintf(out, cap, "JPEG image");
    } else if (n >= 6u && (memcmp(buf, "GIF87a", 6u) == 0 || memcmp(buf, "GIF89a", 6u) == 0)) {
        snprintf(out, cap, "GIF image");
    } else if (n >= 12u && memcmp(buf, "RIFF", 4u) == 0 && memcmp(buf + 8, "WEBP", 4u) == 0) {
        snprintf(out, cap, "WebP image");
    } else if (n >= 12u && memcmp(buf, "RIFF", 4u) == 0 && memcmp(buf + 8, "WAVE", 4u) == 0) {
        snprintf(out, cap, "WAV audio");
    } else if (n >= 5u && memcmp(buf, "%PDF-", 5u) == 0) {
        snprintf(out, cap, "PDF document (%.8s)", (const char *)buf);
    } else if (n >= 16u && memcmp(buf, "SQLite format 3\0", 16u) == 0) {
        snprintf(out, cap, "SQLite 3.x database");
    } else if (n >= 4u && memcmp(buf, "PAR1", 4u) == 0) {
        snprintf(out, cap, "Apache Parquet columnar data");
    } else if (n >= 4u && memcmp(buf, "PK\x03\x04", 4u) == 0) {
        snprintf(out, cap, "ZIP archive / container");
    } else if (n >= 4u && buf[0] == 0x28u && buf[1] == 0xB5u && buf[2] == 0x2Fu && buf[3] == 0xFDu) {
        snprintf(out, cap, "Zstandard compressed data");
    } else if (n >= 2u && buf[0] == 0x1Fu && buf[1] == 0x8Bu) {
        snprintf(out, cap, "Gzip compressed data");
    } else if (n >= 3u && memcmp(buf, "BZh", 3u) == 0) {
        snprintf(out, cap, "Bzip2 compressed data");
    } else if (n >= 6u && memcmp(buf, "\xFD" "7zXZ\x00", 6u) == 0) {
        snprintf(out, cap, "XZ compressed data");
    } else if (n >= 262u && memcmp(buf + 257, "ustar", 5u) == 0) {
        snprintf(out, cap, "POSIX TAR archive");
    } else if (n >= 8u && memcmp(buf, "bplist00", 8u) == 0) {
        snprintf(out, cap, "Apple Binary Property List");
    } else if (n >= 12u && memcmp(buf + 4, "ftyp", 4u) == 0) {
        snprintf(out, cap, "ISO Base Media / MP4 / MOV (%.4s)", (const char *)(buf + 8));
    } else if (n >= 4u && memcmp(buf, "fLaC", 4u) == 0) {
        snprintf(out, cap, "FLAC lossless audio");
    } else if (n >= 4u && memcmp(buf, "OggS", 4u) == 0) {
        snprintf(out, cap, "Ogg container");
    } else if (n >= 3u && memcmp(buf, "ID3", 3u) == 0) {
        snprintf(out, cap, "MP3 audio (ID3)");
    } else if (n >= 2u && memcmp(buf, "#!", 2u) == 0) {
        snprintf(out, cap, "Executable script (shebang)");
    } else if (n >= 5u && memcmp(buf, "<?xml", 5u) == 0) {
        snprintf(out, cap, "XML document");
    } else if (looks_like_utf8_text(buf, n)) {
        snprintf(out, cap, "UTF-8 text");
    } else {
        snprintf(out, cap, "Binary data");
    }
}

/* =========================================================================
 * 4. getattrlist APFS / Extended Security / Allocation Size Extraction
 * ========================================================================= */

static void inspect_getattrlist(const char *path, bool is_reg, VeloForensicsInfo *info) {
    uint8_t buf[512];
    struct attrlist al;
    memset(&al, 0, sizeof(al));
    al.bitmapcount = ATTR_BIT_MAP_COUNT;
    al.commonattr = ATTR_CMN_RETURNED_ATTRS | ATTR_CMN_CRTIME | ATTR_CMN_FLAGS | ATTR_CMN_EXTENDED_SECURITY;
    al.fileattr = is_reg ? (ATTR_FILE_ALLOCSIZE | ATTR_FILE_DATALENGTH) : 0u;
    al.forkattr = ATTR_CMNEXT_EXT_FLAGS;

    int rc = getattrlist(path, &al, buf, sizeof(buf), FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED);
    if (rc != 0) {
        al.forkattr = 0u;
        rc = getattrlist(path, &al, buf, sizeof(buf), FSOPT_NOFOLLOW);
        if (rc != 0) {
            return;
        }
    }

    uint32_t total_len = 0u;
    memcpy(&total_len, buf, sizeof(total_len));
    if (total_len < sizeof(uint32_t) + sizeof(attribute_set_t) || total_len > sizeof(buf)) {
        return;
    }

    const uint8_t *end = buf + total_len;
    const uint8_t *p = buf + sizeof(uint32_t);

    attribute_set_t ret;
    memcpy(&ret, p, sizeof(ret));
    p += sizeof(ret);

    if ((ret.commonattr & ATTR_CMN_CRTIME) && p + sizeof(struct timespec) <= end) {
        struct timespec cr;
        memcpy(&cr, p, sizeof(cr));
        p += sizeof(cr);
        info->birthtime_sec = (int64_t)cr.tv_sec;
    }

    if ((ret.commonattr & ATTR_CMN_FLAGS) && p + sizeof(uint32_t) <= end) {
        uint32_t fl = 0u;
        memcpy(&fl, p, sizeof(fl));
        p += sizeof(fl);
        info->bsd_flags = fl;
    }

    if ((ret.commonattr & ATTR_CMN_EXTENDED_SECURITY) && p + sizeof(attrreference_t) <= end) {
        p += sizeof(attrreference_t);
    }

    if ((ret.fileattr & ATTR_FILE_ALLOCSIZE) && p + sizeof(off_t) <= end) {
        off_t alloc_sz = 0;
        memcpy(&alloc_sz, p, sizeof(alloc_sz));
        p += sizeof(alloc_sz);
        if (alloc_sz >= 0) {
            info->physical_bytes = (uint64_t)alloc_sz;
        }
    }

    if ((ret.fileattr & ATTR_FILE_DATALENGTH) && p + sizeof(off_t) <= end) {
        off_t data_len = 0;
        memcpy(&data_len, p, sizeof(data_len));
        p += sizeof(data_len);
        if (data_len >= 0) {
            info->logical_bytes = (uint64_t)data_len;
        }
    }

    if ((ret.forkattr & ATTR_CMNEXT_EXT_FLAGS) && p + sizeof(uint64_t) <= end) {
        uint64_t ext_flags = 0ULL;
        memcpy(&ext_flags, p, sizeof(ext_flags));
        p += sizeof(ext_flags);
        if (ext_flags & EF_MAY_SHARE_BLOCKS) {
            info->is_apfs_clone = true;
        }
    }
}

/* =========================================================================
 * 5. Public Forensics & xattr APIs
 * ========================================================================= */

int velo_forensics_inspect(const char *path, VeloForensicsInfo *out_info) {
    if (!out_info) {
        errno = EINVAL;
        return -1;
    }
    memset(out_info, 0, sizeof(*out_info));

    if (!path || !*path) {
        out_info->error_code = EINVAL;
        out_info->kind = VELO_KIND_NOT_FOUND;
        errno = EINVAL;
        return -1;
    }

    struct stat st;
    if (lstat(path, &st) != 0) {
        int err = errno;
        out_info->error_code = err;
        if (err == EACCES || err == EPERM) out_info->kind = VELO_KIND_PERMISSION_DENIED;
        else if (err == ENOENT || err == ENOTDIR) out_info->kind = VELO_KIND_NOT_FOUND;
        else out_info->kind = VELO_KIND_UNKNOWN;
        errno = err;
        return -1;
    }

    out_info->ino = (uint64_t)st.st_ino;
    out_info->dev = (int32_t)st.st_dev;
    out_info->nlink = (uint32_t)st.st_nlink;
    out_info->mode = (uint16_t)st.st_mode;
    out_info->uid = (uint32_t)st.st_uid;
    out_info->gid = (uint32_t)st.st_gid;
    out_info->bsd_flags = (uint32_t)st.st_flags;
    out_info->is_dataless = (st.st_flags & SF_DATALESS) != 0;

    out_info->mtime_sec = (int64_t)st.st_mtimespec.tv_sec;
    out_info->mtime_nsec = (int64_t)st.st_mtimespec.tv_nsec;
    out_info->atime_sec = (int64_t)st.st_atimespec.tv_sec;
    out_info->ctime_sec = (int64_t)st.st_ctimespec.tv_sec;
    out_info->birthtime_sec = (int64_t)st.st_birthtimespec.tv_sec;

    out_info->logical_bytes = (st.st_size > 0) ? (uint64_t)st.st_size : 0ULL;
    out_info->physical_bytes = (st.st_blocks > 0) ? (uint64_t)st.st_blocks * 512ULL : 0ULL;

    if (S_ISFIFO(st.st_mode) || S_ISCHR(st.st_mode) || S_ISBLK(st.st_mode) || S_ISSOCK(st.st_mode)) {
        out_info->kind = VELO_KIND_SPECIAL_DEVICE;
    } else if (S_ISLNK(st.st_mode)) {
        out_info->kind = VELO_KIND_SYMLINK;
    } else if (S_ISDIR(st.st_mode)) {
        out_info->kind = VELO_KIND_DIRECTORY;
    } else if (S_ISREG(st.st_mode)) {
        out_info->kind = VELO_KIND_REGULAR;
    } else {
        out_info->kind = VELO_KIND_UNKNOWN;
    }

    if (out_info->is_dataless) {
        out_info->kind = VELO_KIND_CLOUD_DATALESS;
    }

    inspect_getattrlist(path, S_ISREG(st.st_mode), out_info);

    if (out_info->logical_bytes > 0ULL && out_info->physical_bytes < out_info->logical_bytes) {
        out_info->sparse_percent =
            100.0 * (1.0 - (double)out_info->physical_bytes / (double)out_info->logical_bytes);
    } else {
        out_info->sparse_percent = 0.0;
    }

    /* UID / GID resolution */
    struct passwd pwd_storage;
    struct passwd *pwd_res = NULL;
    char pwd_buf[1024];
    if (getpwuid_r(st.st_uid, &pwd_storage, pwd_buf, sizeof(pwd_buf), &pwd_res) == 0 && pwd_res && pwd_res->pw_name) {
        snprintf(out_info->user_name, sizeof(out_info->user_name), "%s", pwd_res->pw_name);
    } else {
        snprintf(out_info->user_name, sizeof(out_info->user_name), "%u", (unsigned)st.st_uid);
    }

    struct group grp_storage;
    struct group *grp_res = NULL;
    char grp_buf[1024];
    if (getgrgid_r(st.st_gid, &grp_storage, grp_buf, sizeof(grp_buf), &grp_res) == 0 && grp_res && grp_res->gr_name) {
        snprintf(out_info->group_name, sizeof(out_info->group_name), "%s", grp_res->gr_name);
    } else {
        snprintf(out_info->group_name, sizeof(out_info->group_name), "%u", (unsigned)st.st_gid);
    }

    format_perm_symbolic(st.st_mode, out_info->perm_symbolic);
    snprintf(out_info->perm_octal, sizeof(out_info->perm_octal), "%04o", (unsigned)(st.st_mode & 07777u));
    format_bsd_flags(out_info->bsd_flags, out_info->bsd_flags_str, sizeof(out_info->bsd_flags_str));
    inspect_acl_summary(path, out_info->acl_summary, sizeof(out_info->acl_summary));

    if (S_ISLNK(st.st_mode)) {
        ssize_t rlen = readlink(path, out_info->symlink_target, sizeof(out_info->symlink_target) - 1u);
        if (rlen >= 0) {
            out_info->symlink_target[rlen] = '\0';
        }
        struct stat target_st;
        out_info->symlink_broken = (stat(path, &target_st) != 0);
    }

    inspect_xattrs(path, out_info);

    if (S_ISREG(st.st_mode) && !out_info->is_dataless) {
        detect_magic_description(path, out_info->logical_bytes, out_info->magic_description, sizeof(out_info->magic_description));
    } else if (out_info->is_dataless) {
        snprintf(out_info->magic_description, sizeof(out_info->magic_description), "Cloud dataless placeholder (not materialized)");
    } else if (S_ISDIR(st.st_mode)) {
        snprintf(out_info->magic_description, sizeof(out_info->magic_description), "Directory");
    } else if (S_ISLNK(st.st_mode)) {
        snprintf(out_info->magic_description, sizeof(out_info->magic_description),
                 out_info->symlink_broken ? "Broken symbolic link" : "Symbolic link");
    } else {
        snprintf(out_info->magic_description, sizeof(out_info->magic_description), "Special device / socket / FIFO");
    }

    return 0;
}

void velo_forensics_free(VeloForensicsInfo *info) {
    if (!info) return;
    if (info->xattrs) {
        for (size_t i = 0; i < info->xattr_count; i++) {
            free(info->xattrs[i].name);
            free(info->xattrs[i].value);
            free(info->xattrs[i].decoded_preview);
        }
        free(info->xattrs);
    }
    memset(info, 0, sizeof(*info));
}

int velo_xattr_set(const char *path, const char *name, const uint8_t *data, size_t len) {
    if (!path || !*path || !name || !*name) {
        errno = EINVAL;
        return -1;
    }
    const void *ptr = data ? (const void *)data : (const void *)"";
    return setxattr(path, name, ptr, len, 0u, XATTR_NOFOLLOW);
}

int velo_xattr_remove(const char *path, const char *name) {
    if (!path || !*path || !name || !*name) {
        errno = EINVAL;
        return -1;
    }
    return removexattr(path, name, XATTR_NOFOLLOW);
}

/* =========================================================================
 * 6. Live Open-FD Process Enumeration via libproc
 * ========================================================================= */

int velo_open_fds_for_path(const char *path, VeloOpenFDInfo **out_fds, size_t *out_count) {
    if (!path || !*path || !out_fds || !out_count) {
        errno = EINVAL;
        return -1;
    }
    *out_fds = NULL;
    *out_count = 0u;

    struct stat target_st;
    bool have_stat = (lstat(path, &target_st) == 0);

    char resolved_path[PATH_MAX];
    bool have_resolved = (realpath(path, resolved_path) != NULL);

    if (!have_stat && !have_resolved) {
        return -1;
    }

    int pid_bytes = proc_listpids(PROC_ALL_PIDS, 0u, NULL, 0);
    if (pid_bytes <= 0) {
        return 0;
    }

    size_t pid_cap = (size_t)pid_bytes / sizeof(pid_t) + 64u;
    pid_t *pids = calloc(pid_cap, sizeof(pid_t));
    if (!pids) {
        errno = ENOMEM;
        return -1;
    }

    int actual_bytes = proc_listpids(PROC_ALL_PIDS, 0u, pids, (int)(pid_cap * sizeof(pid_t)));
    if (actual_bytes <= 0) {
        free(pids);
        return 0;
    }

    size_t npids = (size_t)actual_bytes / sizeof(pid_t);
    size_t cap = 16u;
    size_t count = 0u;
    VeloOpenFDInfo *results = calloc(cap, sizeof(VeloOpenFDInfo));
    if (!results) {
        free(pids);
        errno = ENOMEM;
        return -1;
    }

    for (size_t i = 0; i < npids; i++) {
        pid_t pid = pids[i];
        if (pid <= 0) continue;

        int fd_bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0ULL, NULL, 0);
        if (fd_bytes <= 0) continue;

        size_t fd_cap = (size_t)fd_bytes + 8u * sizeof(struct proc_fdinfo);
        struct proc_fdinfo *fd_list = malloc(fd_cap);
        if (!fd_list) continue;

        int got_bytes = proc_pidinfo(pid, PROC_PIDLISTFDS, 0ULL, fd_list, (int)fd_cap);
        if (got_bytes <= 0) {
            free(fd_list);
            continue;
        }

        size_t n_fds = (size_t)got_bytes / sizeof(struct proc_fdinfo);
        char pname[256];
        pname[0] = '\0';

        for (size_t j = 0; j < n_fds; j++) {
            if (fd_list[j].proc_fdtype != PROX_FDTYPE_VNODE) {
                continue;
            }

            struct vnode_fdinfowithpath vfi;
            int vret = proc_pidfdinfo(
                pid,
                fd_list[j].proc_fd,
                PROC_PIDFDVNODEPATHINFO,
                &vfi,
                (int)sizeof(vfi)
            );
            if (vret < (int)sizeof(vfi)) {
                continue;
            }

            bool matched = false;
            if (have_stat && vfi.pvip.vip_vi.vi_stat.vst_ino != 0ULL) {
                if (vfi.pvip.vip_vi.vi_stat.vst_ino == (uint64_t)target_st.st_ino &&
                    vfi.pvip.vip_vi.vi_stat.vst_dev == (uint32_t)target_st.st_dev) {
                    matched = true;
                }
            }
            if (!matched && have_resolved && vfi.pvip.vip_path[0] != '\0') {
                if (strcmp(vfi.pvip.vip_path, resolved_path) == 0) {
                    matched = true;
                }
            }

            if (!matched) {
                continue;
            }

            if (pname[0] == '\0') {
                if (proc_name(pid, pname, (uint32_t)sizeof(pname)) <= 0) {
                    snprintf(pname, sizeof(pname), "pid:%d", (int)pid);
                }
            }

            if (count == cap) {
                size_t new_cap = cap * 2u;
                VeloOpenFDInfo *grown = realloc(results, new_cap * sizeof(VeloOpenFDInfo));
                if (!grown) {
                    free(fd_list);
                    free(pids);
                    *out_fds = results;
                    *out_count = count;
                    return 0;
                }
                results = grown;
                cap = new_cap;
            }

            VeloOpenFDInfo *item = &results[count++];
            memset(item, 0, sizeof(*item));
            item->pid = (int32_t)pid;
            snprintf(item->proc_name, sizeof(item->proc_name), "%s", pname);
            item->fd = (int32_t)fd_list[j].proc_fd;
            item->open_flags = vfi.pfi.fi_openflags;
        }

        free(fd_list);
    }

    free(pids);
    if (count == 0u) {
        free(results);
        results = NULL;
    }
    *out_fds = results;
    *out_count = count;
    return 0;
}

void velo_open_fds_free(VeloOpenFDInfo *fds) {
    free(fds);
}
