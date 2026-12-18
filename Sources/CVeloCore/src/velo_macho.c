#include "velo_internal.h"

#include <CoreFoundation/CoreFoundation.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <mach-o/fat.h>
#include <mach-o/loader.h>
#include <mach/machine.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

/* =========================================================================
 * 1. Bounds-Checked Endianness & Safety Helpers
 * ========================================================================= */

#define VELO_CSMAGIC_CODEDIRECTORY         0xFADE0C02u
#define VELO_CSMAGIC_EMBEDDED_SIGNATURE    0xFADE0CC0u
#define VELO_CSMAGIC_EMBEDDED_SIG_OLD      0xFADE0B02u
#define VELO_CSMAGIC_EMBEDDED_ENTITLEMENTS 0xFADE7171u

static inline bool bounds_ok(size_t off, size_t len, size_t limit) {
    return off <= limit && len <= limit - off;
}

static inline uint32_t read_u32(const uint8_t *p, bool swap) {
    uint32_t v;
    memcpy(&v, p, sizeof(v));
    return swap ? __builtin_bswap32(v) : v;
}

static inline uint32_t read_be32(const uint8_t *p) {
    return ((uint32_t)p[0] << 24) | ((uint32_t)p[1] << 16) |
           ((uint32_t)p[2] << 8)  | (uint32_t)p[3];
}

static inline uint64_t read_be64(const uint8_t *p) {
    return ((uint64_t)read_be32(p) << 32) | (uint64_t)read_be32(p + 4);
}

static bool is_thin_macho_magic(uint32_t magic, bool *out_is64, bool *out_swap) {
    switch (magic) {
        case MH_MAGIC_64: *out_is64 = true;  *out_swap = false; return true;
        case MH_CIGAM_64: *out_is64 = true;  *out_swap = true;  return true;
        case MH_MAGIC:    *out_is64 = false; *out_swap = false; return true;
        case MH_CIGAM:    *out_is64 = false; *out_swap = true;  return true;
        default: return false;
    }
}

static void format_cpu_arch(cpu_type_t cputype, cpu_subtype_t cpusubtype, char out[32]) {
    cpu_subtype_t sub = cpusubtype & ~CPU_SUBTYPE_MASK;
    switch (cputype) {
        case CPU_TYPE_ARM64:
            if (sub == CPU_SUBTYPE_ARM64E) snprintf(out, 32u, "arm64e");
            else snprintf(out, 32u, "arm64");
            break;
        case CPU_TYPE_ARM64_32:
            snprintf(out, 32u, "arm64_32");
            break;
        case CPU_TYPE_X86_64:
            snprintf(out, 32u, "x86_64");
            break;
        case CPU_TYPE_X86:
            snprintf(out, 32u, "i386");
            break;
        case CPU_TYPE_ARM:
            snprintf(out, 32u, "arm");
            break;
        case CPU_TYPE_POWERPC:
            snprintf(out, 32u, "ppc");
            break;
        case CPU_TYPE_POWERPC64:
            snprintf(out, 32u, "ppc64");
            break;
        default:
            snprintf(out, 32u, "cpu_%d", (int)cputype);
            break;
    }
}

static void format_packed_version(uint32_t v, char *out, size_t cap) {
    uint32_t maj = (v >> 16) & 0xFFFFu;
    uint32_t min = (v >> 8) & 0xFFu;
    uint32_t pat = v & 0xFFu;
    if (pat != 0u) {
        snprintf(out, cap, "%u.%u.%u", maj, min, pat);
    } else {
        snprintf(out, cap, "%u.%u", maj, min);
    }
}

static const char *platform_name(uint32_t platform) {
    switch (platform) {
        case PLATFORM_MACOS:             return "macOS";
        case PLATFORM_IOS:               return "iOS";
        case PLATFORM_TVOS:              return "tvOS";
        case PLATFORM_WATCHOS:           return "watchOS";
        case PLATFORM_BRIDGEOS:          return "bridgeOS";
        case PLATFORM_MACCATALYST:       return "MacCatalyst";
        case PLATFORM_IOSSIMULATOR:      return "iOSSim";
        case PLATFORM_TVOSSIMULATOR:     return "tvOSSim";
        case PLATFORM_WATCHOSSIMULATOR:  return "watchOSSim";
        case PLATFORM_DRIVERKIT:         return "DriverKit";
#ifdef PLATFORM_VISIONOS
        case PLATFORM_VISIONOS:          return "visionOS";
#endif
#ifdef PLATFORM_VISIONOSSIMULATOR
        case PLATFORM_VISIONOSSIMULATOR: return "visionOSSim";
#endif
        default:                         return "OS";
    }
}

static void add_unique_dylib(VeloMachOInfo *info, const char *name) {
    if (!name || !*name) return;
    for (size_t i = 0; i < info->dylib_count; i++) {
        if (strcmp(info->dylibs[i], name) == 0) return;
    }
    if (info->dylib_count >= 4096u) return;

    char **grown = realloc(info->dylibs, (info->dylib_count + 1u) * sizeof(char *));
    if (!grown) return;
    info->dylibs = grown;
    info->dylibs[info->dylib_count] = strdup(name);
    if (info->dylibs[info->dylib_count]) {
        info->dylib_count++;
    }
}

/* =========================================================================
 * 2. Code Signature SuperBlob Parser
 * ========================================================================= */

static void parse_code_signature(
    const uint8_t *sig,
    size_t sig_size,
    VeloMachOSlice *slice,
    VeloMachOInfo *info
) {
    if (sig_size < 12u) return;

    uint32_t magic = read_be32(sig);
    uint32_t length = read_be32(sig + 4);
    uint32_t count = read_be32(sig + 8);

    if (magic != VELO_CSMAGIC_EMBEDDED_SIGNATURE && magic != VELO_CSMAGIC_EMBEDDED_SIG_OLD) {
        return;
    }
    if (length < 12u || length > sig_size) {
        length = (uint32_t)sig_size;
    }
    if (count > 64u || !bounds_ok(12u, (size_t)count * 8u, length)) {
        return;
    }

    slice->has_code_signature = true;

    for (uint32_t i = 0; i < count; i++) {
        size_t idx_off = 12u + (size_t)i * 8u;
        uint32_t blob_off = read_be32(sig + idx_off + 4u);
        if (!bounds_ok(blob_off, 8u, length)) continue;

        const uint8_t *blob = sig + blob_off;
        uint32_t b_magic = read_be32(blob);
        uint32_t b_len = read_be32(blob + 4u);
        if (b_len < 8u || !bounds_ok(blob_off, b_len, length)) continue;

        if (b_magic == VELO_CSMAGIC_CODEDIRECTORY && b_len >= 44u) {
            uint32_t cd_ver = read_be32(blob + 8u);
            uint32_t ident_off = read_be32(blob + 20u);
            if (ident_off > 0u && ident_off < b_len) {
                const char *id_ptr = (const char *)(blob + ident_off);
                size_t id_len = strnlen(id_ptr, b_len - ident_off);
                size_t cpy = (id_len < sizeof(slice->signing_id) - 1u) ? id_len : (sizeof(slice->signing_id) - 1u);
                memcpy(slice->signing_id, id_ptr, cpy);
                slice->signing_id[cpy] = '\0';
            }

            if (cd_ver >= 0x20200u && b_len >= 52u) {
                uint32_t team_off = read_be32(blob + 48u);
                if (team_off > 0u && team_off < b_len) {
                    const char *t_ptr = (const char *)(blob + team_off);
                    size_t t_len = strnlen(t_ptr, b_len - team_off);
                    size_t cpy = (t_len < sizeof(slice->team_id) - 1u) ? t_len : (sizeof(slice->team_id) - 1u);
                    memcpy(slice->team_id, t_ptr, cpy);
                    slice->team_id[cpy] = '\0';
                }
            }
        } else if (b_magic == VELO_CSMAGIC_EMBEDDED_ENTITLEMENTS && !info->entitlements_xml) {
            size_t xml_len = b_len - 8u;
            if (xml_len > 0u && xml_len <= 4u * 1024u * 1024u) {
                char *xml = malloc(xml_len + 1u);
                if (xml) {
                    memcpy(xml, blob + 8u, xml_len);
                    xml[xml_len] = '\0';
                    info->entitlements_xml = xml;
                }
            }
        }
    }
}

/* =========================================================================
 * 3. Thin Mach-O Slice Parser
 * ========================================================================= */

static bool parse_macho_slice(
    const uint8_t *file_base,
    size_t file_size,
    uint64_t slice_off,
    uint64_t slice_sz,
    VeloMachOSlice *out_slice,
    VeloMachOInfo *out_info,
    bool collect_dylibs
) {
    if (!bounds_ok((size_t)slice_off, (size_t)slice_sz, file_size) || slice_sz < sizeof(struct mach_header)) {
        return false;
    }

    const uint8_t *base = file_base + slice_off;
    size_t limit = (size_t)slice_sz;

    uint32_t raw_magic = 0u;
    memcpy(&raw_magic, base, sizeof(raw_magic));
    bool is64 = false, swap = false;
    if (!is_thin_macho_magic(raw_magic, &is64, &swap)) {
        return false;
    }

    size_t hdr_size = is64 ? sizeof(struct mach_header_64) : sizeof(struct mach_header);
    if (limit < hdr_size) return false;

    cpu_type_t cputype = (cpu_type_t)read_u32(base + 4u, swap);
    cpu_subtype_t cpusubtype = (cpu_subtype_t)read_u32(base + 8u, swap);
    uint32_t ncmds = read_u32(base + 16u, swap);
    uint32_t sizeofcmds = read_u32(base + 20u, swap);
    uint32_t mh_flags = read_u32(base + 24u, swap);

    memset(out_slice, 0, sizeof(*out_slice));
    format_cpu_arch(cputype, cpusubtype, out_slice->arch);
    out_slice->offset = slice_off;
    out_slice->size = slice_sz;
    out_slice->is_pie = (mh_flags & MH_PIE) != 0u;

    if (!bounds_ok(hdr_size, sizeofcmds, limit)) {
        return true; /* Header was valid Mach-O, truncate malformed commands safely */
    }
    if (ncmds > 8192u) ncmds = 8192u;

    size_t cmd_off = hdr_size;
    size_t cmds_end = hdr_size + sizeofcmds;

    for (uint32_t i = 0; i < ncmds; i++) {
        if (!bounds_ok(cmd_off, sizeof(struct load_command), cmds_end)) break;

        const uint8_t *cp = base + cmd_off;
        uint32_t cmd = read_u32(cp, swap);
        uint32_t cmdsize = read_u32(cp + 4u, swap);

        if (cmdsize < sizeof(struct load_command) || !bounds_ok(cmd_off, cmdsize, cmds_end)) {
            break;
        }

        if (cmd == LC_BUILD_VERSION && cmdsize >= sizeof(struct build_version_command)) {
            uint32_t platform = read_u32(cp + 8u, swap);
            uint32_t minos = read_u32(cp + 12u, swap);
            uint32_t sdk = read_u32(cp + 16u, swap);
            char min_ver[20];
            format_packed_version(minos, min_ver, sizeof(min_ver));
            snprintf(out_slice->min_os, sizeof(out_slice->min_os), "%s %s", platform_name(platform), min_ver);
            format_packed_version(sdk, out_slice->sdk_version, sizeof(out_slice->sdk_version));
        } else if ((cmd == LC_VERSION_MIN_MACOSX || cmd == LC_VERSION_MIN_IPHONEOS ||
                    cmd == LC_VERSION_MIN_WATCHOS || cmd == LC_VERSION_MIN_TVOS) &&
                   cmdsize >= sizeof(struct version_min_command)) {
            uint32_t ver = read_u32(cp + 8u, swap);
            uint32_t sdk = read_u32(cp + 12u, swap);
            char min_ver[20];
            format_packed_version(ver, min_ver, sizeof(min_ver));
            const char *pname = "macOS";
            if (cmd == LC_VERSION_MIN_IPHONEOS) pname = "iOS";
            else if (cmd == LC_VERSION_MIN_WATCHOS) pname = "watchOS";
            else if (cmd == LC_VERSION_MIN_TVOS) pname = "tvOS";
            snprintf(out_slice->min_os, sizeof(out_slice->min_os), "%s %s", pname, min_ver);
            format_packed_version(sdk, out_slice->sdk_version, sizeof(out_slice->sdk_version));
        } else if (collect_dylibs &&
                   (cmd == LC_LOAD_DYLIB || cmd == LC_LOAD_WEAK_DYLIB ||
                    cmd == LC_REEXPORT_DYLIB || cmd == LC_LAZY_LOAD_DYLIB) &&
                   cmdsize >= sizeof(struct dylib_command)) {
            uint32_t name_off = read_u32(cp + 8u, swap);
            if (name_off >= sizeof(struct dylib_command) && name_off < cmdsize) {
                const char *dname = (const char *)(cp + name_off);
                size_t dlen = strnlen(dname, cmdsize - name_off);
                char *tmp = malloc(dlen + 1u);
                if (tmp) {
                    memcpy(tmp, dname, dlen);
                    tmp[dlen] = '\0';
                    add_unique_dylib(out_info, tmp);
                    free(tmp);
                }
            }
        } else if (cmd == LC_CODE_SIGNATURE && cmdsize >= sizeof(struct linkedit_data_command)) {
            uint32_t dataoff = read_u32(cp + 8u, swap);
            uint32_t datasize = read_u32(cp + 12u, swap);
            if (bounds_ok(dataoff, datasize, limit)) {
                parse_code_signature(base + dataoff, datasize, out_slice, out_info);
            }
        }

        cmd_off += cmdsize;
    }

    return true;
}

/* =========================================================================
 * 4. .app Bundle Executable Resolver
 * ========================================================================= */

static bool resolve_app_bundle_executable(const char *app_path, char *out_exec, size_t cap) {
    char plist_path[PATH_MAX];
    snprintf(plist_path, sizeof(plist_path), "%s/Contents/Info.plist", app_path);

    struct stat pst;
    if (lstat(plist_path, &pst) == 0 && S_ISREG(pst.st_mode) && !(pst.st_flags & SF_DATALESS) &&
        pst.st_size > 0 && pst.st_size <= (off_t)(4u * 1024u * 1024u)) {
        int fd = open(plist_path, O_RDONLY | O_NOFOLLOW);
        if (fd >= 0) {
            size_t sz = (size_t)pst.st_size;
            uint8_t *buf = malloc(sz);
            if (buf) {
                ssize_t nr = read(fd, buf, sz);
                if (nr == (ssize_t)sz) {
                    CFDataRef data = CFDataCreateWithBytesNoCopy(kCFAllocatorDefault, buf, (CFIndex)sz, kCFAllocatorNull);
                    if (data) {
                        CFPropertyListRef plist = CFPropertyListCreateWithData(
                            kCFAllocatorDefault, data, kCFPropertyListImmutable, NULL, NULL
                        );
                        CFRelease(data);
                        if (plist && CFGetTypeID(plist) == CFDictionaryGetTypeID()) {
                            CFTypeRef exec_val = CFDictionaryGetValue((CFDictionaryRef)plist, CFSTR("CFBundleExecutable"));
                            if (exec_val && CFGetTypeID(exec_val) == CFStringGetTypeID()) {
                                char exec_name[256];
                                if (CFStringGetCString((CFStringRef)exec_val, exec_name, (CFIndex)sizeof(exec_name), kCFStringEncodingUTF8) &&
                                    exec_name[0] != '\0' && strchr(exec_name, '/') == NULL &&
                                    strcmp(exec_name, ".") != 0 && strcmp(exec_name, "..") != 0) {
                                    snprintf(out_exec, cap, "%s/Contents/MacOS/%s", app_path, exec_name);
                                    CFRelease(plist);
                                    free(buf);
                                    close(fd);
                                    return true;
                                }
                            }
                        }
                        if (plist) CFRelease(plist);
                    }
                }
                free(buf);
            }
            close(fd);
        }
    }

    /* Fallback: <app>/Contents/MacOS/<bundle_stem> */
    const char *base = strrchr(app_path, '/');
    base = base ? (base + 1) : app_path;
    size_t blen = strlen(base);
    if (blen > 4u && strcmp(base + blen - 4u, ".app") == 0) {
        snprintf(out_exec, cap, "%s/Contents/MacOS/%.*s", app_path, (int)(blen - 4u), base);
        return true;
    }
    return false;
}

/* =========================================================================
 * 5. Public Mach-O Inspection API
 * ========================================================================= */

int velo_macho_inspect(const char *path, VeloMachOInfo *out_info) {
    if (!out_info) {
        errno = EINVAL;
        return -1;
    }
    memset(out_info, 0, sizeof(*out_info));

    if (!path || !*path) {
        errno = EINVAL;
        return -1;
    }

    char target_path[PATH_MAX];
    snprintf(target_path, sizeof(target_path), "%s", path);

    struct stat st;
    if (lstat(target_path, &st) != 0) {
        return -1;
    }

    if (S_ISDIR(st.st_mode)) {
        char exec_path[PATH_MAX];
        if (!resolve_app_bundle_executable(target_path, exec_path, sizeof(exec_path))) {
            return 0;
        }
        snprintf(target_path, sizeof(target_path), "%s", exec_path);
        if (lstat(target_path, &st) != 0) {
            return 0;
        }
    }

    if ((st.st_flags & SF_DATALESS) || !S_ISREG(st.st_mode) || st.st_size < 4 ||
        st.st_size > (off_t)(2ULL * 1024ULL * 1024ULL * 1024ULL)) {
        return 0;
    }

    int fd = open(target_path, O_RDONLY | O_NOFOLLOW);
    if (fd < 0) {
        return -1;
    }

    struct stat fst;
    if (fstat(fd, &fst) != 0 || (fst.st_flags & SF_DATALESS) || !S_ISREG(fst.st_mode) || fst.st_size < 4) {
        close(fd);
        return 0;
    }

    size_t file_size = (size_t)fst.st_size;
    void *mapped = mmap(NULL, file_size, PROT_READ, MAP_PRIVATE, fd, 0);
    close(fd);
    if (mapped == MAP_FAILED) {
        return -1;
    }

    const uint8_t *base = (const uint8_t *)mapped;
    uint32_t magic = 0u;
    memcpy(&magic, base, sizeof(magic));

    bool is_fat32 = (magic == FAT_MAGIC || magic == FAT_CIGAM);
    bool is_fat64 = (magic == FAT_MAGIC_64 || magic == FAT_CIGAM_64);

    if ((is_fat32 || is_fat64) && file_size >= sizeof(struct fat_header)) {
        uint32_t nfat = read_be32(base + 4u);
        size_t arch_stride = is_fat64 ? sizeof(struct fat_arch_64) : sizeof(struct fat_arch);
        if (nfat > 0u && nfat <= 32u && bounds_ok(sizeof(struct fat_header), (size_t)nfat * arch_stride, file_size)) {
            VeloMachOSlice *slices = calloc(nfat, sizeof(VeloMachOSlice));
            if (slices) {
                size_t valid_count = 0u;
                for (uint32_t i = 0; i < nfat; i++) {
                    size_t aoff = sizeof(struct fat_header) + (size_t)i * arch_stride;
                    uint64_t sl_off = 0ULL;
                    uint64_t sl_sz = 0ULL;
                    if (is_fat64) {
                        sl_off = read_be64(base + aoff + 8u);
                        sl_sz  = read_be64(base + aoff + 16u);
                    } else {
                        sl_off = (uint64_t)read_be32(base + aoff + 8u);
                        sl_sz  = (uint64_t)read_be32(base + aoff + 12u);
                    }
                    if (parse_macho_slice(base, file_size, sl_off, sl_sz, &slices[valid_count], out_info, valid_count == 0u)) {
                        valid_count++;
                    }
                }
                if (valid_count > 0u) {
                    out_info->is_macho = true;
                    out_info->is_fat = true;
                    out_info->slices = slices;
                    out_info->slice_count = valid_count;
                } else {
                    free(slices);
                }
            }
        }
    } else {
        bool is64 = false, swap = false;
        if (is_thin_macho_magic(magic, &is64, &swap)) {
            VeloMachOSlice *slice = calloc(1u, sizeof(VeloMachOSlice));
            if (slice) {
                if (parse_macho_slice(base, file_size, 0ULL, (uint64_t)file_size, slice, out_info, true)) {
                    out_info->is_macho = true;
                    out_info->is_fat = false;
                    out_info->slices = slice;
                    out_info->slice_count = 1u;
                } else {
                    free(slice);
                }
            }
        }
    }

    munmap(mapped, file_size);
    return 0;
}

void velo_macho_free(VeloMachOInfo *info) {
    if (!info) return;
    free(info->slices);
    if (info->dylibs) {
        for (size_t i = 0; i < info->dylib_count; i++) {
            free(info->dylibs[i]);
        }
        free(info->dylibs);
    }
    free(info->entitlements_xml);
    memset(info, 0, sizeof(*info));
}
