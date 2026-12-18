#include "velo_internal.h"

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/attr.h>
#include <sys/mount.h>
#include <sys/param.h>
#include <sys/stat.h>
#include <sys/vnode.h>
#include <time.h>
#include <unistd.h>

/* =========================================================================
 * 1. Non-Blocking Classification, Firmlink Normalization & Mount Check
 * ========================================================================= */

static const char *velo_basename_ptr(const char *path, size_t *out_len) {
    if (!path || !*path) {
        if (out_len) *out_len = 0;
        return "";
    }
    size_t len = strlen(path);
    while (len > 1u && path[len - 1u] == '/') len--;
    if (len == 1u && path[0] == '/') {
        if (out_len) *out_len = 1u;
        return path;
    }
    size_t start = len;
    while (start > 0u && path[start - 1u] != '/') {
        start--;
    }
    if (out_len) *out_len = len - start;
    return path + start;
}

static bool velo_ends_with_app(const char *name, size_t len) {
    return len > 4u && memcmp(name + len - 4u, ".app", 4u) == 0;
}

VeloFileKind velo_stat_classify(
    const char *path,
    int *out_errno,
    uint64_t *out_size,
    uint32_t *out_flags,
    mode_t *out_mode
) {
    if (out_errno) *out_errno = 0;
    if (out_size) *out_size = 0;
    if (out_flags) *out_flags = VELO_FLAG_NONE;
    if (out_mode) *out_mode = 0;

    if (!path || !*path) {
        if (out_errno) *out_errno = EINVAL;
        return VELO_KIND_NOT_FOUND;
    }

    struct stat st;
    if (lstat(path, &st) != 0) {
        int err = errno;
        if (out_errno) *out_errno = err;
        if (err == EACCES || err == EPERM) return VELO_KIND_PERMISSION_DENIED;
        if (err == ENOENT || err == ENOTDIR) return VELO_KIND_NOT_FOUND;
        return VELO_KIND_UNKNOWN;
    }

    if (out_mode) *out_mode = st.st_mode;
    if (out_size) *out_size = (st.st_size > 0) ? (uint64_t)st.st_size : 0ULL;

    uint32_t flags = VELO_FLAG_NONE;
    size_t blen = 0;
    const char *base = velo_basename_ptr(path, &blen);
    if ((blen > 0 && base[0] == '.' && !(blen == 1u && base[0] == '/')) ||
        (st.st_flags & UF_HIDDEN)) {
        flags |= VELO_FLAG_HIDDEN;
    }
    if (st.st_flags & SF_DATALESS) {
        flags |= VELO_FLAG_DATALESS;
    }
    if (st.st_mode & (S_IXUSR | S_IXGRP | S_IXOTH)) {
        flags |= VELO_FLAG_EXECUTABLE;
    }

    VeloFileKind kind = VELO_KIND_UNKNOWN;

    if (S_ISFIFO(st.st_mode) || S_ISCHR(st.st_mode) ||
        S_ISBLK(st.st_mode) || S_ISSOCK(st.st_mode)) {
        flags |= VELO_FLAG_SPECIAL;
        kind = VELO_KIND_SPECIAL_DEVICE;
    } else if (S_ISLNK(st.st_mode)) {
        flags |= VELO_FLAG_SYMLINK;
        struct stat target_st;
        if (stat(path, &target_st) != 0) {
            flags |= VELO_FLAG_BROKEN_LINK;
        }
        kind = VELO_KIND_SYMLINK;
    } else if (S_ISDIR(st.st_mode)) {
        flags |= VELO_FLAG_DIR;
        if (velo_ends_with_app(base, blen)) {
            flags |= VELO_FLAG_APP_BUNDLE;
        }
        kind = VELO_KIND_DIRECTORY;
    } else if (S_ISREG(st.st_mode)) {
        flags |= VELO_FLAG_FILE;
        kind = VELO_KIND_REGULAR;
    }

    if (st.st_flags & SF_DATALESS) {
        kind = VELO_KIND_CLOUD_DATALESS;
    }

    if (out_flags) *out_flags = flags;
    return kind;
}

static bool velo_has_firmlink_prefix(const char *suffix) {
    static const char *const k_firmlinks[] = {
        "/AppleInternal",
        "/Applications",
        "/Library",
        "/System/Library/Caches",
        "/System/Library/Assets",
        "/System/Library/PreinstalledAssets",
        "/System/Library/AssetsV2",
        "/System/Library/PreinstalledAssetsV2",
        "/System/Library/Speech",
        "/Users",
        "/Volumes",
        "/cores",
        "/opt",
        "/pkg",
        "/private",
        "/usr/local",
        "/usr/libexec/cups",
        "/usr/share/snmp"
    };
    size_t count = sizeof(k_firmlinks) / sizeof(k_firmlinks[0]);
    for (size_t i = 0; i < count; i++) {
        size_t flen = strlen(k_firmlinks[i]);
        if (strncmp(suffix, k_firmlinks[i], flen) == 0 &&
            (suffix[flen] == '\0' || suffix[flen] == '/')) {
            return true;
        }
    }
    return false;
}

bool velo_normalize_firmlink(const char *in_path, char *out_path, size_t out_cap) {
    if (!in_path || !*in_path || !out_path || out_cap == 0) return false;

    /* Collapse duplicate slashes and strip trailing slash (except "/") */
    char clean[PATH_MAX];
    size_t w = 0;
    bool prev_slash = false;
    for (size_t i = 0; in_path[i] != '\0'; i++) {
        char c = in_path[i];
        if (c == '/') {
            if (prev_slash) continue;
            prev_slash = true;
        } else {
            prev_slash = false;
        }
        if (w + 1u >= sizeof(clean)) return false;
        clean[w++] = c;
    }
    while (w > 1u && clean[w - 1u] == '/') w--;
    clean[w] = '\0';

    static const char k_data_prefix[] = "/System/Volumes/Data";
    const size_t data_len = sizeof(k_data_prefix) - 1u;
    const char *final_path = clean;

    if (strncmp(clean, k_data_prefix, data_len) == 0 && clean[data_len] == '/') {
        const char *candidate = clean + data_len; /* begins with '/' */
        bool should_strip = false;

        struct stat st_orig, st_cand;
        if (lstat(clean, &st_orig) == 0 && lstat(candidate, &st_cand) == 0) {
            if (st_orig.st_dev == st_cand.st_dev && st_orig.st_ino == st_cand.st_ino) {
                should_strip = true;
            }
        } else if (velo_has_firmlink_prefix(candidate)) {
            should_strip = true;
        }

        if (should_strip) {
            final_path = candidate;
        }
    }

    size_t flen = strlen(final_path);
    if (flen + 1u > out_cap) return false;
    memcpy(out_path, final_path, flen + 1u);
    return true;
}

bool velo_is_local_mount(const char *path, int *out_errno) {
    if (out_errno) *out_errno = 0;
    if (!path || !*path) {
        if (out_errno) *out_errno = EINVAL;
        return false;
    }
    struct statfs sfs;
    if (statfs(path, &sfs) != 0) {
        if (out_errno) *out_errno = errno;
        return false;
    }
    return (sfs.f_flags & MNT_LOCAL) != 0;
}

/* =========================================================================
 * 2. getattrlistbulk(2) High-Throughput Directory Loader
 * ========================================================================= */

#define VELO_BULK_BUF_SIZE 524288u

static int velo_listing_append_entry(
    VeloDirListing *listing,
    size_t *pool_cap,
    const char *name,
    uint16_t name_len,
    const VeloDirEntry *tmpl
) {
    if (listing->count >= listing->capacity) {
        size_t new_cap = listing->capacity ? listing->capacity * 2u : 1024u;
        VeloDirEntry *ne = (VeloDirEntry *)realloc(listing->entries, new_cap * sizeof(VeloDirEntry));
        if (!ne) return -1;
        listing->entries = ne;
        listing->capacity = new_cap;
    }

    size_t needed = listing->string_pool_used + (size_t)name_len + 1u;
    if (!listing->string_pool || needed > *pool_cap) {
        size_t alloc_sz = *pool_cap ? *pool_cap : 32768u;
        while (alloc_sz < needed) {
            alloc_sz *= 2u;
        }
        char *old_pool = listing->string_pool;
        char *np = (char *)realloc(old_pool, alloc_sz);
        if (!np) return -1;
        if (old_pool && np != old_pool) {
            for (size_t i = 0; i < listing->count; i++) {
                size_t off = (size_t)(listing->entries[i].name - old_pool);
                listing->entries[i].name = np + off;
            }
        }
        listing->string_pool = np;
        *pool_cap = alloc_sz;
    }

    size_t name_off = listing->string_pool_used;
    if (name_len > 0) {
        memcpy(listing->string_pool + name_off, name, name_len);
    }
    listing->string_pool[name_off + name_len] = '\0';
    listing->string_pool_used += (size_t)name_len + 1u;

    VeloDirEntry *dst = &listing->entries[listing->count++];
    *dst = *tmpl;
    dst->name = listing->string_pool + name_off;
    dst->name_len = name_len;
    return 0;
}

static int velo_list_dir_bulk_sync(const char *dir_path, bool include_hidden, VeloDirListing *out_listing) {
    int fd = open(dir_path, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (fd < 0) {
        int err = errno;
        out_listing->error_code = err;
        out_listing->permission_denied = (err == EACCES || err == EPERM);
        return -1;
    }

    uint8_t *buf = (uint8_t *)aligned_alloc(64u, VELO_BULK_BUF_SIZE);
    if (!buf) {
        out_listing->error_code = ENOMEM;
        close(fd);
        return -1;
    }

    size_t pool_cap = 32768u;
    out_listing->entries = (VeloDirEntry *)malloc(1024u * sizeof(VeloDirEntry));
    out_listing->string_pool = (char *)malloc(pool_cap);
    if (!out_listing->entries || !out_listing->string_pool) {
        free(out_listing->entries);
        free(out_listing->string_pool);
        out_listing->entries = NULL;
        out_listing->string_pool = NULL;
        out_listing->error_code = ENOMEM;
        free(buf);
        close(fd);
        return -1;
    }
    out_listing->capacity = 1024u;

    struct attrlist attrList;
    memset(&attrList, 0, sizeof(attrList));
    attrList.bitmapcount = ATTR_BIT_MAP_COUNT;
    attrList.commonattr =
        ATTR_CMN_RETURNED_ATTRS |
        ATTR_CMN_NAME |
        ATTR_CMN_ERROR |
        ATTR_CMN_DEVID |
        ATTR_CMN_OBJTYPE |
        ATTR_CMN_CRTIME |
        ATTR_CMN_MODTIME |
        ATTR_CMN_OWNERID |
        ATTR_CMN_GRPID |
        ATTR_CMN_ACCESSMASK |
        ATTR_CMN_FLAGS |
        ATTR_CMN_FILEID;
    attrList.dirattr = ATTR_DIR_LINKCOUNT;
    attrList.fileattr =
        ATTR_FILE_LINKCOUNT |
        ATTR_FILE_ALLOCSIZE |
        ATTR_FILE_DATALENGTH;

    int result = 0;

    for (;;) {
        int retcount = getattrlistbulk(fd, &attrList, buf, VELO_BULK_BUF_SIZE, FSOPT_NOFOLLOW);
        if (retcount < 0) {
            int err = errno;
            out_listing->error_code = err;
            out_listing->permission_denied = (err == EACCES || err == EPERM);
            result = -1;
            break;
        }
        if (retcount == 0) {
            break;
        }

        uint8_t *entry_ptr = buf;
        for (int idx = 0; idx < retcount; idx++) {
            uint32_t entry_len = 0;
            memcpy(&entry_len, entry_ptr, sizeof(entry_len));
            if (entry_len < sizeof(uint32_t) + sizeof(attribute_set_t)) {
                break;
            }
            uint8_t *next_entry = entry_ptr + entry_len;
            uint8_t *field = entry_ptr + sizeof(uint32_t);

            attribute_set_t ret_attrs;
            memcpy(&ret_attrs, field, sizeof(ret_attrs));
            field += sizeof(attribute_set_t);

            /* ATTR_CMN_ERROR immediately follows ATTR_CMN_RETURNED_ATTRS */
            uint32_t entry_err = 0;
            if (ret_attrs.commonattr & ATTR_CMN_ERROR) {
                memcpy(&entry_err, field, sizeof(entry_err));
                field += sizeof(entry_err);
            }

            /* Remaining commonattr in exact ascending bit order */
            const char *name_ptr = NULL;
            uint16_t name_len = 0;
            if (ret_attrs.commonattr & ATTR_CMN_NAME) {
                attrreference_t name_ref;
                memcpy(&name_ref, field, sizeof(name_ref));
                uint8_t *ref_base = field;
                field += sizeof(attrreference_t);
                if (name_ref.attr_dataoffset >= 0 &&
                    ref_base + name_ref.attr_dataoffset + name_ref.attr_length <= next_entry) {
                    name_ptr = (const char *)(ref_base + name_ref.attr_dataoffset);
                    name_len = (uint16_t)strnlen(name_ptr, name_ref.attr_length);
                }
            }

            if (entry_err != 0 || !name_ptr || name_len == 0) {
                entry_ptr = next_entry;
                continue;
            }

            if ((name_len == 1u && name_ptr[0] == '.') ||
                (name_len == 2u && name_ptr[0] == '.' && name_ptr[1] == '.')) {
                entry_ptr = next_entry;
                continue;
            }

            dev_t dev = 0;
            if (ret_attrs.commonattr & ATTR_CMN_DEVID) {
                memcpy(&dev, field, sizeof(dev));
                field += sizeof(dev);
            }

            fsobj_type_t obj_type = VNON;
            if (ret_attrs.commonattr & ATTR_CMN_OBJTYPE) {
                memcpy(&obj_type, field, sizeof(obj_type));
                field += sizeof(obj_type);
            }

            struct timespec crtime = {0, 0};
            if (ret_attrs.commonattr & ATTR_CMN_CRTIME) {
                memcpy(&crtime, field, sizeof(crtime));
                field += sizeof(crtime);
            }

            struct timespec modtime = {0, 0};
            if (ret_attrs.commonattr & ATTR_CMN_MODTIME) {
                memcpy(&modtime, field, sizeof(modtime));
                field += sizeof(modtime);
            }

            uid_t uid = 0;
            if (ret_attrs.commonattr & ATTR_CMN_OWNERID) {
                memcpy(&uid, field, sizeof(uid));
                field += sizeof(uid);
            }

            gid_t gid = 0;
            if (ret_attrs.commonattr & ATTR_CMN_GRPID) {
                memcpy(&gid, field, sizeof(gid));
                field += sizeof(gid);
            }

            uint32_t accessmask = 0;
            if (ret_attrs.commonattr & ATTR_CMN_ACCESSMASK) {
                memcpy(&accessmask, field, sizeof(accessmask));
                field += sizeof(accessmask);
            }

            uint32_t bsd_flags = 0;
            if (ret_attrs.commonattr & ATTR_CMN_FLAGS) {
                memcpy(&bsd_flags, field, sizeof(bsd_flags));
                field += sizeof(bsd_flags);
            }

            uint64_t fileid = 0;
            if (ret_attrs.commonattr & ATTR_CMN_FILEID) {
                memcpy(&fileid, field, sizeof(fileid));
                field += sizeof(fileid);
            }

            /* dirattr in ascending bit order */
            uint32_t dir_nlink = 0;
            if (ret_attrs.dirattr & ATTR_DIR_LINKCOUNT) {
                memcpy(&dir_nlink, field, sizeof(dir_nlink));
                field += sizeof(dir_nlink);
            }

            /* fileattr in ascending bit order */
            uint32_t file_nlink = 0;
            if (ret_attrs.fileattr & ATTR_FILE_LINKCOUNT) {
                memcpy(&file_nlink, field, sizeof(file_nlink));
                field += sizeof(file_nlink);
            }

            off_t alloc_size = 0;
            if (ret_attrs.fileattr & ATTR_FILE_ALLOCSIZE) {
                memcpy(&alloc_size, field, sizeof(alloc_size));
                field += sizeof(alloc_size);
            }

            off_t data_length = 0;
            if (ret_attrs.fileattr & ATTR_FILE_DATALENGTH) {
                memcpy(&data_length, field, sizeof(data_length));
                field += sizeof(data_length);
            }

            bool is_hidden = (name_ptr[0] == '.') || ((bsd_flags & UF_HIDDEN) != 0);
            if (!include_hidden && is_hidden) {
                entry_ptr = next_entry;
                continue;
            }

            uint32_t flags = VELO_FLAG_NONE;
            uint32_t nlink = 1u;

            if (obj_type == VDIR) {
                flags |= VELO_FLAG_DIR;
                nlink = dir_nlink ? dir_nlink : 1u;
                if (velo_ends_with_app(name_ptr, name_len)) {
                    flags |= VELO_FLAG_APP_BUNDLE;
                }
            } else if (obj_type == VREG) {
                flags |= VELO_FLAG_FILE;
                nlink = file_nlink ? file_nlink : 1u;
            } else if (obj_type == VLNK) {
                flags |= VELO_FLAG_SYMLINK;
                nlink = file_nlink ? file_nlink : 1u;
                char link_name[NAME_MAX + 1];
                if (name_len <= NAME_MAX) {
                    memcpy(link_name, name_ptr, name_len);
                    link_name[name_len] = '\0';
                    struct stat target_st;
                    if (fstatat(fd, link_name, &target_st, 0) != 0) {
                        flags |= VELO_FLAG_BROKEN_LINK;
                    }
                }
            } else if (obj_type == VBLK || obj_type == VCHR ||
                       obj_type == VSOCK || obj_type == VFIFO) {
                flags |= VELO_FLAG_SPECIAL;
                nlink = file_nlink ? file_nlink : 1u;
            }

            if (is_hidden) flags |= VELO_FLAG_HIDDEN;
            if (bsd_flags & SF_DATALESS) flags |= VELO_FLAG_DATALESS;
            if (accessmask & (S_IXUSR | S_IXGRP | S_IXOTH)) flags |= VELO_FLAG_EXECUTABLE;

            uint64_t logical = (data_length > 0) ? (uint64_t)data_length : 0ULL;
            uint64_t physical = (alloc_size > 0) ? (uint64_t)alloc_size : 0ULL;

            VeloDirEntry tmpl = {
                .name = NULL,
                .name_len = name_len,
                .flags = flags,
                .logical_bytes = logical,
                .physical_bytes = physical,
                .mtime_sec = (int64_t)modtime.tv_sec,
                .mtime_nsec = (int64_t)modtime.tv_nsec,
                .birthtime_sec = (int64_t)crtime.tv_sec,
                .ino = fileid,
                .dev = (int32_t)dev,
                .mode = (uint16_t)(accessmask & 0xFFFFu),
                .uid = (uint32_t)uid,
                .gid = (uint32_t)gid,
                .bsd_flags = bsd_flags,
                .nlink = nlink
            };

            if (velo_listing_append_entry(out_listing, &pool_cap, name_ptr, name_len, &tmpl) != 0) {
                out_listing->error_code = ENOMEM;
                result = -1;
                break;
            }

            entry_ptr = next_entry;
        }
        if (result != 0) break;
    }

    free(buf);
    close(fd);
    return result;
}

typedef struct {
    char           *dir_path;
    bool            include_hidden;
    VeloDirListing  listing;
    int             rc;
    pthread_mutex_t mu;
    pthread_cond_t  cv;
    bool            done;
    bool            abandoned;
} VeloRemoteListJob;

static void *velo_remote_list_worker(void *arg) {
    VeloRemoteListJob *job = (VeloRemoteListJob *)arg;
    int rc = velo_list_dir_bulk_sync(job->dir_path, job->include_hidden, &job->listing);

    pthread_mutex_lock(&job->mu);
    job->rc = rc;
    job->done = true;
    bool abandoned = job->abandoned;
    pthread_cond_signal(&job->cv);
    pthread_mutex_unlock(&job->mu);

    if (abandoned) {
        velo_dir_listing_free(&job->listing);
        free(job->dir_path);
        pthread_mutex_destroy(&job->mu);
        pthread_cond_destroy(&job->cv);
        free(job);
    }
    return NULL;
}

int velo_list_dir_bulk(const char *dir_path, bool include_hidden, VeloDirListing *out_listing) {
    if (!out_listing) return -1;
    memset(out_listing, 0, sizeof(*out_listing));

    if (!dir_path || !*dir_path) {
        out_listing->error_code = EINVAL;
        return -1;
    }

    int statfs_err = 0;
    bool is_local = velo_is_local_mount(dir_path, &statfs_err);
    if (statfs_err != 0) {
        out_listing->error_code = statfs_err;
        out_listing->permission_denied = (statfs_err == EACCES || statfs_err == EPERM);
        return -1;
    }
    out_listing->is_local_volume = is_local;

    if (is_local) {
        return velo_list_dir_bulk_sync(dir_path, include_hidden, out_listing);
    }

    /* Non-local / SMB mount: run under bounded 3-second timeout guard */
    VeloRemoteListJob *job = (VeloRemoteListJob *)calloc(1, sizeof(VeloRemoteListJob));
    if (!job) {
        out_listing->error_code = ENOMEM;
        return -1;
    }
    job->dir_path = strdup(dir_path);
    job->include_hidden = include_hidden;
    job->listing.is_local_volume = false;
    pthread_mutex_init(&job->mu, NULL);
    pthread_cond_init(&job->cv, NULL);

    pthread_t th;
    if (pthread_create(&th, NULL, velo_remote_list_worker, job) != 0) {
        free(job->dir_path);
        pthread_mutex_destroy(&job->mu);
        pthread_cond_destroy(&job->cv);
        free(job);
        out_listing->error_code = EAGAIN;
        return -1;
    }
    pthread_detach(th);

    struct timespec deadline;
    clock_gettime(CLOCK_REALTIME, &deadline);
    deadline.tv_sec += 3;

    pthread_mutex_lock(&job->mu);
    while (!job->done) {
        int wr = pthread_cond_timedwait(&job->cv, &job->mu, &deadline);
        if (wr == ETIMEDOUT) break;
    }

    if (!job->done) {
        job->abandoned = true;
        pthread_mutex_unlock(&job->mu);
        out_listing->error_code = ETIMEDOUT;
        return -1;
    }

    int rc = job->rc;
    *out_listing = job->listing;
    memset(&job->listing, 0, sizeof(job->listing));
    pthread_mutex_unlock(&job->mu);

    free(job->dir_path);
    pthread_mutex_destroy(&job->mu);
    pthread_cond_destroy(&job->cv);
    free(job);
    return rc;
}

void velo_dir_listing_free(VeloDirListing *listing) {
    if (!listing) return;
    free(listing->entries);
    free(listing->string_pool);
    memset(listing, 0, sizeof(*listing));
}

/* =========================================================================
 * 3. Multi-Threaded Work-Stealing Directory Crawler (velo_crawl_tree)
 * ========================================================================= */

typedef struct {
    int32_t  dev;
    uint64_t ino;
} VeloDevInoKey;

typedef struct {
    VeloDevInoKey *keys;
    bool          *used;
    size_t         cap;
    size_t         count;
    pthread_mutex_t mu;
} VeloVisitedSet;

static uint64_t velo_mix_dev_ino(int32_t dev, uint64_t ino) {
    uint64_t h = ((uint64_t)(uint32_t)dev * 0x9E3779B97F4A7C15ULL) ^
                 (ino * 0xBF58476D1CE4E5B9ULL);
    h ^= h >> 30;
    h *= 0xBF58476D1CE4E5B9ULL;
    h ^= h >> 27;
    return h;
}

static int velo_visited_init(VeloVisitedSet *set, size_t initial_cap) {
    size_t cap = 4096u;
    while (cap < initial_cap) cap <<= 1;
    set->keys = (VeloDevInoKey *)calloc(cap, sizeof(VeloDevInoKey));
    set->used = (bool *)calloc(cap, sizeof(bool));
    if (!set->keys || !set->used) {
        free(set->keys);
        free(set->used);
        return -1;
    }
    set->cap = cap;
    set->count = 0;
    pthread_mutex_init(&set->mu, NULL);
    return 0;
}

static void velo_visited_destroy(VeloVisitedSet *set) {
    free(set->keys);
    free(set->used);
    pthread_mutex_destroy(&set->mu);
}

static bool velo_visited_insert(VeloVisitedSet *set, int32_t dev, uint64_t ino) {
    pthread_mutex_lock(&set->mu);

    if ((set->count + 1u) * 4u >= set->cap * 3u) {
        size_t new_cap = set->cap * 2u;
        VeloDevInoKey *nk = (VeloDevInoKey *)calloc(new_cap, sizeof(VeloDevInoKey));
        bool *nu = (bool *)calloc(new_cap, sizeof(bool));
        if (nk && nu) {
            size_t mask = new_cap - 1u;
            for (size_t i = 0; i < set->cap; i++) {
                if (!set->used[i]) continue;
                size_t idx = (size_t)(velo_mix_dev_ino(set->keys[i].dev, set->keys[i].ino) & mask);
                while (nu[idx]) idx = (idx + 1u) & mask;
                nu[idx] = true;
                nk[idx] = set->keys[i];
            }
            free(set->keys);
            free(set->used);
            set->keys = nk;
            set->used = nu;
            set->cap = new_cap;
        } else {
            free(nk);
            free(nu);
        }
    }

    size_t mask = set->cap - 1u;
    size_t idx = (size_t)(velo_mix_dev_ino(dev, ino) & mask);
    while (set->used[idx]) {
        if (set->keys[idx].dev == dev && set->keys[idx].ino == ino) {
            pthread_mutex_unlock(&set->mu);
            return false; /* already visited */
        }
        idx = (idx + 1u) & mask;
    }

    set->used[idx] = true;
    set->keys[idx].dev = dev;
    set->keys[idx].ino = ino;
    set->count++;
    pthread_mutex_unlock(&set->mu);
    return true;
}

typedef struct {
    char      *path;
    VeloNodeID parent_id;
    uint32_t   depth;
} VeloCrawlTask;

typedef struct {
    VeloArena         *arena;
    VeloCrawlOptionsEx opts;
    VeloVisitedSet     visited;
    dev_t              root_dev;

    VeloCrawlTask     *queue;
    size_t             q_head;
    size_t             q_tail;
    size_t             q_cap;
    size_t             q_count;
    size_t             active_workers;
    bool               shutdown;

    pthread_mutex_t    q_mu;
    pthread_cond_t     q_cv;
    atomic_uint_fast32_t added_count;
    atomic_uint_fast32_t dirs_visited;
    atomic_uint_fast32_t last_progress_reported;
    atomic_bool        cancelled;
} VeloCrawlPool;

static inline bool velo_pool_should_stop(VeloCrawlPool *pool) {
    if (atomic_load_explicit(&pool->cancelled, memory_order_relaxed)) return true;
    if (pool->opts.cancel_flag && *pool->opts.cancel_flag != 0) {
        atomic_store_explicit(&pool->cancelled, true, memory_order_relaxed);
        return true;
    }
    if (pool->opts.max_nodes > 0u &&
        atomic_load_explicit(&pool->added_count, memory_order_relaxed) >= pool->opts.max_nodes) {
        return true;
    }
    return false;
}

static int velo_pool_push(VeloCrawlPool *pool, const char *path, VeloNodeID parent_id, uint32_t depth) {
    char *dup = strdup(path);
    if (!dup) return -1;

    pthread_mutex_lock(&pool->q_mu);
    if (pool->q_count >= pool->q_cap) {
        size_t new_cap = pool->q_cap ? pool->q_cap * 2u : 1024u;
        VeloCrawlTask *nq = (VeloCrawlTask *)malloc(new_cap * sizeof(VeloCrawlTask));
        if (!nq) {
            pthread_mutex_unlock(&pool->q_mu);
            free(dup);
            return -1;
        }
        for (size_t i = 0; i < pool->q_count; i++) {
            nq[i] = pool->queue[(pool->q_head + i) % pool->q_cap];
        }
        free(pool->queue);
        pool->queue = nq;
        pool->q_head = 0;
        pool->q_tail = pool->q_count;
        pool->q_cap = new_cap;
    }

    pool->queue[pool->q_tail].path = dup;
    pool->queue[pool->q_tail].parent_id = parent_id;
    pool->queue[pool->q_tail].depth = depth;
    pool->q_tail = (pool->q_tail + 1u) % pool->q_cap;
    pool->q_count++;
    pthread_cond_signal(&pool->q_cv);
    pthread_mutex_unlock(&pool->q_mu);
    return 0;
}

static bool velo_pool_pop(VeloCrawlPool *pool, VeloCrawlTask *out_task) {
    pthread_mutex_lock(&pool->q_mu);
    for (;;) {
        if (velo_pool_should_stop(pool)) {
            pool->shutdown = true;
            pthread_cond_broadcast(&pool->q_cv);
            pthread_mutex_unlock(&pool->q_mu);
            return false;
        }
        if (pool->q_count > 0) break;
        if (pool->active_workers == 0 || pool->shutdown) {
            pool->shutdown = true;
            pthread_cond_broadcast(&pool->q_cv);
            pthread_mutex_unlock(&pool->q_mu);
            return false;
        }
        pthread_cond_wait(&pool->q_cv, &pool->q_mu);
    }
    *out_task = pool->queue[pool->q_head];
    pool->q_head = (pool->q_head + 1u) % pool->q_cap;
    pool->q_count--;
    pool->active_workers++;
    pthread_mutex_unlock(&pool->q_mu);
    return true;
}

static void velo_pool_task_done(VeloCrawlPool *pool) {
    pthread_mutex_lock(&pool->q_mu);
    pool->active_workers--;
    if ((pool->q_count == 0 && pool->active_workers == 0) || velo_pool_should_stop(pool)) {
        pool->shutdown = true;
        pthread_cond_broadcast(&pool->q_cv);
    }
    pthread_mutex_unlock(&pool->q_mu);
}

static bool velo_should_skip_slow_dir(const char *parent_path, const char *name, uint16_t name_len) {
    /* Fast skip of build caches / dependency black holes / virtual cloud mounts during broad crawls (~ or /) */
    static const char *const kAlwaysSkipNames[] = {
        "node_modules", ".git", ".build", ".swiftpm", "DerivedData", "CoreSimulator",
        "__pycache__", ".venv", "venv", ".pytest_cache", ".mypy_cache", ".ruff_cache",
        ".gradle", ".cargo", ".rustup", ".npm", ".pnpm-store", ".yarn", ".Trash",
        ".cache", ".m2", ".ivy2", ".pub-cache", ".ollama", ".huggingface", "Pods",
        "site-packages", "CloudStorage", "Mobile Documents"
    };
    for (size_t i = 0; i < sizeof(kAlwaysSkipNames) / sizeof(kAlwaysSkipNames[0]); i++) {
        size_t kl = strlen(kAlwaysSkipNames[i]);
        if (kl == name_len && memcmp(name, kAlwaysSkipNames[i], kl) == 0) {
            return true;
        }
    }
    /* Skip giant macOS ~/Library system subtrees unless user explicitly navigated inside ~/Library */
    if (parent_path && strstr(parent_path, "/Library") != NULL) {
        static const char *const kLibSkip[] = {
            "Caches", "Containers", "Group Containers", "Application Support",
            "Developer", "Metadata", "Saved Application State", "WebKit",
            "Logs", "Mail", "Messages", "Photos", "Biome", "Trial",
            "Suggestions", "CoreData", "Daemon Containers", "HTTPStorages",
            "Cookies", "Preferences", "Calendars", "Accounts", "Assistant"
        };
        for (size_t i = 0; i < sizeof(kLibSkip) / sizeof(kLibSkip[0]); i++) {
            size_t kl = strlen(kLibSkip[i]);
            if (kl == name_len && memcmp(name, kLibSkip[i], kl) == 0) {
                return true;
            }
        }
    }
    return false;
}

static void *velo_crawl_worker(void *arg) {
    VeloCrawlPool *pool = (VeloCrawlPool *)arg;
    VeloCrawlTask task;

    while (velo_pool_pop(pool, &task)) {
        if (velo_pool_should_stop(pool)) {
            free(task.path);
            velo_pool_task_done(pool);
            continue;
        }

        uint32_t dirs = atomic_fetch_add(&pool->dirs_visited, 1u) + 1u;

        VeloDirListing listing;
        if (velo_list_dir_bulk(task.path, pool->opts.include_hidden, &listing) == 0) {
            size_t parent_len = strlen(task.path);
            bool parent_is_root = (parent_len == 1u && task.path[0] == '/');

            for (size_t i = 0; i < listing.count; i++) {
                if ((i & 63u) == 0u && velo_pool_should_stop(pool)) {
                    break;
                }
                const VeloDirEntry *e = &listing.entries[i];
                VeloNodeID nid = velo_arena_add_node(
                    pool->arena,
                    task.parent_id,
                    e->name,
                    e->name_len,
                    e->flags,
                    e->logical_bytes,
                    e->physical_bytes,
                    e->mtime_sec,
                    e->birthtime_sec,
                    e->ino,
                    e->dev,
                    VELO_GIT_NONE,
                    0u
                );
                uint32_t cur_added = 0u;
                if (nid != VELO_NODE_INVALID) {
                    cur_added = atomic_fetch_add(&pool->added_count, 1u) + 1u;
                    if (pool->opts.progress_cb && pool->opts.progress_interval_nodes > 0u) {
                        uint32_t prev = atomic_load_explicit(&pool->last_progress_reported, memory_order_relaxed);
                        if (cur_added >= prev + pool->opts.progress_interval_nodes &&
                            atomic_compare_exchange_strong(&pool->last_progress_reported, &prev, cur_added)) {
                            pool->opts.progress_cb(pool->opts.progress_ctx, cur_added, dirs);
                        }
                    }
                } else {
                    continue;
                }

                if ((e->flags & VELO_FLAG_DIR) &&
                    task.depth < pool->opts.max_depth &&
                    !(pool->opts.skip_dataless_contents && (e->flags & VELO_FLAG_DATALESS)) &&
                    !(pool->opts.skip_slow_virtual_dirs && velo_should_skip_slow_dir(task.path, e->name, e->name_len)) &&
                    !velo_pool_should_stop(pool)) {
                    if (velo_visited_insert(&pool->visited, e->dev, e->ino)) {
                        size_t child_cap = parent_len + 1u + (size_t)e->name_len + 1u;
                        char stack_child[PATH_MAX];
                        char *heap_child = NULL;
                        char *child_path = stack_child;
                        if (child_cap > sizeof(stack_child)) {
                            heap_child = (char *)malloc(child_cap);
                            if (!heap_child) continue;
                            child_path = heap_child;
                        }
                        if (parent_is_root) {
                            snprintf(child_path, child_cap, "/%s", e->name);
                        } else {
                            snprintf(child_path, child_cap, "%s/%s", task.path, e->name);
                        }
                        if (pool->opts.local_mounts_only && e->dev != pool->root_dev &&
                            !velo_is_local_mount(child_path, NULL)) {
                            free(heap_child);
                            continue;
                        }
                        (void)velo_pool_push(pool, child_path, nid, task.depth + 1u);
                        free(heap_child);
                    }
                }
            }
        }
        velo_dir_listing_free(&listing);
        free(task.path);
        velo_pool_task_done(pool);
    }

    return NULL;
}

int velo_crawl_tree_ex(
    VeloArena *arena,
    const char *root_path,
    const VeloCrawlOptionsEx *opts,
    VeloNodeID *out_root_id,
    uint32_t *out_added,
    bool *out_cancelled
) {
    if (out_root_id) *out_root_id = VELO_NODE_INVALID;
    if (out_added) *out_added = 0;
    if (out_cancelled) *out_cancelled = false;
    if (!arena || !root_path || !*root_path) return -1;

    char clean_root[PATH_MAX];
    if (!velo_normalize_firmlink(root_path, clean_root, sizeof(clean_root))) {
        return -1;
    }

    struct stat st;
    if (lstat(clean_root, &st) != 0) {
        return -1;
    }

    VeloCrawlOptionsEx eff;
    memset(&eff, 0, sizeof(eff));
    eff.max_threads = 4u;
    eff.max_depth = UINT32_MAX;
    eff.max_nodes = 0u;
    eff.include_hidden = false;
    eff.skip_dataless_contents = true;
    eff.local_mounts_only = true;
    eff.progress_interval_nodes = 4096u;
    if (opts) eff = *opts;
    if (eff.max_threads == 0u) eff.max_threads = 4u;
    if (eff.max_threads > 16u) eff.max_threads = 16u;

    if (eff.cancel_flag && *eff.cancel_flag != 0) {
        if (out_cancelled) *out_cancelled = true;
        return 0;
    }

    uint32_t root_flags = VELO_FLAG_NONE;
    if (S_ISDIR(st.st_mode)) {
        root_flags |= VELO_FLAG_DIR;
        size_t rlen = strlen(clean_root);
        if (velo_ends_with_app(clean_root, rlen)) root_flags |= VELO_FLAG_APP_BUNDLE;
    } else if (S_ISLNK(st.st_mode)) {
        root_flags |= VELO_FLAG_SYMLINK;
    } else if (S_ISREG(st.st_mode)) {
        root_flags |= VELO_FLAG_FILE;
    } else {
        root_flags |= VELO_FLAG_SPECIAL;
    }
    if (st.st_flags & SF_DATALESS) root_flags |= VELO_FLAG_DATALESS;
    if (st.st_flags & UF_HIDDEN) root_flags |= VELO_FLAG_HIDDEN;

    uint16_t root_len = (uint16_t)strlen(clean_root);
    VeloNodeID root_id = velo_arena_add_node(
        arena,
        VELO_NODE_INVALID,
        clean_root,
        root_len,
        root_flags,
        (uint64_t)(st.st_size > 0 ? st.st_size : 0),
        (uint64_t)(st.st_blocks > 0 ? st.st_blocks * 512LL : 0),
        (int64_t)st.st_mtimespec.tv_sec,
        (int64_t)st.st_birthtimespec.tv_sec,
        (uint64_t)st.st_ino,
        (int32_t)st.st_dev,
        VELO_GIT_NONE,
        0u
    );
    if (root_id == VELO_NODE_INVALID) return -1;
    if (out_root_id) *out_root_id = root_id;

    if (!S_ISDIR(st.st_mode) || eff.max_depth == 0u ||
        (eff.skip_dataless_contents && (root_flags & VELO_FLAG_DATALESS)) ||
        (eff.local_mounts_only && !velo_is_local_mount(clean_root, NULL))) {
        if (out_added) *out_added = 1u;
        return 0;
    }

    VeloCrawlPool pool;
    memset(&pool, 0, sizeof(pool));
    pool.arena = arena;
    pool.opts = eff;
    pool.root_dev = st.st_dev;
    atomic_init(&pool.added_count, 1u);
    atomic_init(&pool.dirs_visited, 0u);
    atomic_init(&pool.last_progress_reported, 0u);
    atomic_init(&pool.cancelled, false);

    if (velo_visited_init(&pool.visited, 4096u) != 0) {
        return -1;
    }
    pthread_mutex_init(&pool.q_mu, NULL);
    pthread_cond_init(&pool.q_cv, NULL);

    velo_visited_insert(&pool.visited, (int32_t)st.st_dev, (uint64_t)st.st_ino);
    if (velo_pool_push(&pool, clean_root, root_id, 1u) != 0) {
        velo_visited_destroy(&pool.visited);
        pthread_mutex_destroy(&pool.q_mu);
        pthread_cond_destroy(&pool.q_cv);
        free(pool.queue);
        return -1;
    }

    pthread_t threads[16];
    uint32_t started = 0;
    for (uint32_t t = 0; t < eff.max_threads; t++) {
        if (pthread_create(&threads[t], NULL, velo_crawl_worker, &pool) == 0) {
            started++;
        }
    }
    if (started == 0) {
        velo_crawl_worker(&pool);
    }
    for (uint32_t t = 0; t < started; t++) {
        pthread_join(threads[t], NULL);
    }

    /* Drain any unpopped queued tasks on early cancellation / node-cap stop */
    for (size_t i = 0; i < pool.q_count; i++) {
        free(pool.queue[(pool.q_head + i) % pool.q_cap].path);
    }

    uint32_t final_added = atomic_load(&pool.added_count);
    uint32_t final_dirs = atomic_load(&pool.dirs_visited);
    bool was_cancelled = atomic_load(&pool.cancelled);
    if (out_added) *out_added = final_added;
    if (out_cancelled) *out_cancelled = was_cancelled;
    if (eff.progress_cb && !was_cancelled) {
        eff.progress_cb(eff.progress_ctx, final_added, final_dirs);
    }

    velo_visited_destroy(&pool.visited);
    pthread_mutex_destroy(&pool.q_mu);
    pthread_cond_destroy(&pool.q_cv);
    free(pool.queue);
    return 0;
}

int velo_crawl_tree(
    VeloArena *arena,
    const char *root_path,
    const VeloCrawlOptions *opts,
    uint32_t *out_added
) {
    VeloCrawlOptionsEx ex;
    memset(&ex, 0, sizeof(ex));
    ex.max_threads = opts ? opts->max_threads : 4u;
    ex.max_depth = opts ? opts->max_depth : UINT32_MAX;
    ex.max_nodes = 0u;
    ex.include_hidden = opts ? opts->include_hidden : false;
    ex.skip_dataless_contents = opts ? opts->skip_dataless_contents : true;
    ex.local_mounts_only = opts ? opts->local_mounts_only : true;
    return velo_crawl_tree_ex(arena, root_path, &ex, NULL, out_added, NULL);
}
