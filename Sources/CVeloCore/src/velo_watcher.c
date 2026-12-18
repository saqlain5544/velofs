#include "velo_internal.h"

#include <CoreFoundation/CoreFoundation.h>
#include <CoreServices/CoreServices.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdlib.h>
#include <string.h>
#include <sys/event.h>
#include <sys/stat.h>
#include <sys/time.h>
#include <unistd.h>

typedef struct {
    int   fd;
    char *path;
} VeloKqueueDir;

struct VeloWatcher {
    VeloArena          *arena;
    VeloWatcherCallback cb;
    void               *ctx;

    /* kqueue active-directory (<1ms) watcher */
    int                 kq_fd;
    int                 wake_pipe[2];
    pthread_t           kq_thread;
    bool                kq_running;
    atomic_bool         stop_requested;
    pthread_mutex_t     lock;
    VeloKqueueDir     **dirs;
    size_t              dir_count;
    size_t              dir_cap;

    /* FSEvents volume-delta watcher */
    FSEventStreamRef    fs_stream;
    dispatch_queue_t    fs_queue;
    atomic_uint_fast64_t latest_event_id;
};

static void velo_noop_dispatch_fn(void *ctx) {
    (void)ctx;
}

static void *velo_kq_thread_main(void *arg) {
    VeloWatcher *w = (VeloWatcher *)arg;
    struct kevent events[32];

    while (!atomic_load(&w->stop_requested)) {
        int nev = kevent(w->kq_fd, NULL, 0, events, 32, NULL);
        if (nev < 0) {
            if (errno == EINTR) continue;
            break;
        }
        for (int i = 0; i < nev; i++) {
            struct kevent *ev = &events[i];
            if ((int)ev->ident == w->wake_pipe[0]) {
                char drain[64];
                while (read(w->wake_pipe[0], drain, sizeof(drain)) > 0) {}
                continue;
            }
            if (ev->filter == EVFILT_VNODE && ev->udata != NULL) {
                VeloKqueueDir *d = (VeloKqueueDir *)ev->udata;
                uint32_t vflags = 0u;
                if (ev->fflags & (NOTE_WRITE | NOTE_EXTEND)) vflags |= VELO_WATCH_WRITE;
                if (ev->fflags & NOTE_RENAME)                vflags |= VELO_WATCH_RENAME;
                if (ev->fflags & NOTE_DELETE)                vflags |= VELO_WATCH_DELETE;
                if (ev->fflags & NOTE_ATTRIB)                vflags |= VELO_WATCH_ATTRIB;
                if (vflags == 0u)                            vflags = VELO_WATCH_WRITE;

                if (w->cb && d->path) {
                    w->cb(w->ctx, d->path, vflags);
                }
            }
        }
    }
    return NULL;
}

static void velo_watcher_sync_arena_path(VeloWatcher *w, const char *raw_path, FSEventStreamEventFlags fs_flags) {
    if (!w->arena || !raw_path || !*raw_path) return;

    char norm[PATH_MAX];
    if (!velo_normalize_firmlink(raw_path, norm, sizeof(norm))) {
        return;
    }

    struct stat st;
    if ((fs_flags & kFSEventStreamEventFlagItemRemoved) || lstat(norm, &st) != 0) {
        VeloNodeID nid = velo_arena_find_by_path(w->arena, norm);
        if (nid != VELO_NODE_INVALID) {
            velo_arena_mark_tombstone(w->arena, nid);
        }
        return;
    }

    if (velo_arena_find_by_path(w->arena, norm) != VELO_NODE_INVALID) {
        return;
    }

    /* Find parent directory in arena and add new node */
    size_t len = strlen(norm);
    while (len > 1u && norm[len - 1u] == '/') len--;
    if (len <= 1u) return;

    const char *slash = NULL;
    for (size_t i = len; i > 0; i--) {
        if (norm[i - 1u] == '/') {
            slash = norm + i - 1u;
            break;
        }
    }
    if (!slash) return;

    char parent_path[PATH_MAX];
    size_t plen = (size_t)(slash - norm);
    if (plen == 0u) {
        parent_path[0] = '/';
        parent_path[1] = '\0';
    } else {
        memcpy(parent_path, norm, plen);
        parent_path[plen] = '\0';
    }

    VeloNodeID parent_id = velo_arena_find_by_path(w->arena, parent_path);
    if (parent_id == VELO_NODE_INVALID) return;

    const char *base = slash + 1;
    uint16_t base_len = (uint16_t)(len - (size_t)(base - norm));
    uint32_t flags = VELO_FLAG_NONE;
    if (S_ISDIR(st.st_mode)) {
        flags |= VELO_FLAG_DIR;
        if (base_len > 4u && memcmp(base + base_len - 4u, ".app", 4u) == 0) {
            flags |= VELO_FLAG_APP_BUNDLE;
        }
    } else if (S_ISREG(st.st_mode)) {
        flags |= VELO_FLAG_FILE;
    } else if (S_ISLNK(st.st_mode)) {
        flags |= VELO_FLAG_SYMLINK;
    } else {
        flags |= VELO_FLAG_SPECIAL;
    }
    if (base[0] == '.' || (st.st_flags & UF_HIDDEN)) flags |= VELO_FLAG_HIDDEN;
    if (st.st_flags & SF_DATALESS) flags |= VELO_FLAG_DATALESS;
    if (st.st_mode & (S_IXUSR | S_IXGRP | S_IXOTH)) flags |= VELO_FLAG_EXECUTABLE;

    (void)velo_arena_add_node(
        w->arena,
        parent_id,
        base,
        base_len,
        flags,
        (uint64_t)(st.st_size > 0 ? st.st_size : 0),
        (uint64_t)(st.st_blocks > 0 ? st.st_blocks * 512LL : 0),
        (int64_t)st.st_mtimespec.tv_sec,
        (int64_t)st.st_birthtimespec.tv_sec,
        (uint64_t)st.st_ino,
        (int32_t)st.st_dev,
        VELO_GIT_NONE,
        0u
    );
}

static void velo_fsevents_cb(
    ConstFSEventStreamRef streamRef,
    void *clientCallBackInfo,
    size_t numEvents,
    void *eventPaths,
    const FSEventStreamEventFlags eventFlags[],
    const FSEventStreamEventId eventIds[]
) {
    (void)streamRef;
    VeloWatcher *w = (VeloWatcher *)clientCallBackInfo;
    if (!w) return;

    const char *const *paths = (const char *const *)eventPaths;
    uint64_t max_id = atomic_load(&w->latest_event_id);

    for (size_t i = 0; i < numEvents; i++) {
        uint64_t eid = (uint64_t)eventIds[i];
        if (eid > max_id) max_id = eid;

        FSEventStreamEventFlags ff = eventFlags[i];
        uint32_t vflags = 0u;
        if (ff & (kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemModified)) {
            vflags |= VELO_WATCH_WRITE;
        }
        if (ff & kFSEventStreamEventFlagItemRenamed) {
            vflags |= VELO_WATCH_RENAME;
        }
        if (ff & kFSEventStreamEventFlagItemRemoved) {
            vflags |= VELO_WATCH_DELETE;
        }
        if (ff & (kFSEventStreamEventFlagItemInodeMetaMod |
                  kFSEventStreamEventFlagItemChangeOwner |
                  kFSEventStreamEventFlagItemFinderInfoMod |
                  kFSEventStreamEventFlagItemXattrMod)) {
            vflags |= VELO_WATCH_ATTRIB;
        }
        if (ff & (kFSEventStreamEventFlagMustScanSubDirs |
                  kFSEventStreamEventFlagRootChanged |
                  kFSEventStreamEventFlagHistoryDone)) {
            vflags |= VELO_WATCH_RESCAN;
        }
        if (vflags == 0u) vflags = VELO_WATCH_WRITE;

        if (paths && paths[i]) {
            velo_watcher_sync_arena_path(w, paths[i], ff);
            if (w->cb) {
                w->cb(w->ctx, paths[i], vflags);
            }
        }
    }

    atomic_store(&w->latest_event_id, max_id);
}

VeloWatcher *velo_watcher_create(VeloArena *arena, VeloWatcherCallback cb, void *ctx) {
    VeloWatcher *w = (VeloWatcher *)calloc(1, sizeof(VeloWatcher));
    if (!w) return NULL;

    w->arena = arena;
    w->cb = cb;
    w->ctx = ctx;
    w->kq_fd = kqueue();
    w->wake_pipe[0] = -1;
    w->wake_pipe[1] = -1;
    atomic_init(&w->stop_requested, false);
    atomic_init(&w->latest_event_id, 0ULL);
    pthread_mutex_init(&w->lock, NULL);

    if (w->kq_fd < 0 || pipe(w->wake_pipe) != 0) {
        velo_watcher_destroy(w);
        return NULL;
    }

    fcntl(w->wake_pipe[0], F_SETFD, FD_CLOEXEC);
    fcntl(w->wake_pipe[1], F_SETFD, FD_CLOEXEC);
    fcntl(w->wake_pipe[0], F_SETFL, O_NONBLOCK);

    struct kevent wake_kev;
    EV_SET(&wake_kev, (uintptr_t)w->wake_pipe[0], EVFILT_READ, EV_ADD | EV_CLEAR, 0, 0, NULL);
    if (kevent(w->kq_fd, &wake_kev, 1, NULL, 0, NULL) != 0) {
        velo_watcher_destroy(w);
        return NULL;
    }

    if (pthread_create(&w->kq_thread, NULL, velo_kq_thread_main, w) == 0) {
        w->kq_running = true;
    } else {
        velo_watcher_destroy(w);
        return NULL;
    }

    return w;
}

int velo_watcher_watch_dir(VeloWatcher *watcher, const char *dir_path) {
    if (!watcher || !dir_path || !*dir_path) return -1;

    int dir_fd = open(dir_path, O_EVTONLY | O_CLOEXEC);
    if (dir_fd < 0) return -1;

    char *dup_path = strdup(dir_path);
    if (!dup_path) {
        close(dir_fd);
        return -1;
    }

    VeloKqueueDir *slot = (VeloKqueueDir *)malloc(sizeof(VeloKqueueDir));
    if (!slot) {
        free(dup_path);
        close(dir_fd);
        return -1;
    }
    slot->fd = dir_fd;
    slot->path = dup_path;

    pthread_mutex_lock(&watcher->lock);
    if (watcher->dir_count >= watcher->dir_cap) {
        size_t new_cap = watcher->dir_cap ? watcher->dir_cap * 2u : 16u;
        VeloKqueueDir **nd = (VeloKqueueDir **)realloc(watcher->dirs, new_cap * sizeof(VeloKqueueDir *));
        if (!nd) {
            pthread_mutex_unlock(&watcher->lock);
            free(dup_path);
            free(slot);
            close(dir_fd);
            return -1;
        }
        watcher->dirs = nd;
        watcher->dir_cap = new_cap;
    }

    watcher->dirs[watcher->dir_count++] = slot;
    pthread_mutex_unlock(&watcher->lock);

    struct kevent kev;
    EV_SET(
        &kev,
        (uintptr_t)dir_fd,
        EVFILT_VNODE,
        EV_ADD | EV_CLEAR,
        NOTE_WRITE | NOTE_RENAME | NOTE_DELETE | NOTE_ATTRIB | NOTE_EXTEND,
        0,
        slot
    );
    if (kevent(watcher->kq_fd, &kev, 1, NULL, 0, NULL) != 0) {
        return -1;
    }

    return 0;
}

int velo_watcher_start_fsevents(VeloWatcher *watcher, const char *root_path, uint64_t since_event_id) {
    if (!watcher || !root_path || !*root_path) return -1;

    pthread_mutex_lock(&watcher->lock);
    if (watcher->fs_stream != NULL) {
        FSEventStreamStop(watcher->fs_stream);
        FSEventStreamInvalidate(watcher->fs_stream);
        FSEventStreamRelease(watcher->fs_stream);
        watcher->fs_stream = NULL;
    }
    if (!watcher->fs_queue) {
        watcher->fs_queue = dispatch_queue_create("com.velofs.fsevents", DISPATCH_QUEUE_SERIAL);
        if (!watcher->fs_queue) {
            pthread_mutex_unlock(&watcher->lock);
            return -1;
        }
    }

    CFStringRef cf_path = CFStringCreateWithCString(kCFAllocatorDefault, root_path, kCFStringEncodingUTF8);
    if (!cf_path) {
        pthread_mutex_unlock(&watcher->lock);
        return -1;
    }
    CFArrayRef paths = CFArrayCreate(kCFAllocatorDefault, (const void **)&cf_path, 1, &kCFTypeArrayCallBacks);
    CFRelease(cf_path);
    if (!paths) {
        pthread_mutex_unlock(&watcher->lock);
        return -1;
    }

    FSEventStreamContext fs_ctx = {
        .version = 0,
        .info = watcher,
        .retain = NULL,
        .release = NULL,
        .copyDescription = NULL
    };

    FSEventStreamEventId since = (since_event_id == 0ULL)
        ? kFSEventStreamEventIdSinceNow
        : (FSEventStreamEventId)since_event_id;

    FSEventStreamRef stream = FSEventStreamCreate(
        kCFAllocatorDefault,
        velo_fsevents_cb,
        &fs_ctx,
        paths,
        since,
        0.05,
        kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer
    );
    CFRelease(paths);

    if (!stream) {
        pthread_mutex_unlock(&watcher->lock);
        return -1;
    }

    FSEventStreamSetDispatchQueue(stream, watcher->fs_queue);
    if (!FSEventStreamStart(stream)) {
        FSEventStreamInvalidate(stream);
        FSEventStreamRelease(stream);
        pthread_mutex_unlock(&watcher->lock);
        return -1;
    }

    watcher->fs_stream = stream;
    if (since_event_id != 0ULL) {
        atomic_store(&watcher->latest_event_id, since_event_id);
    } else {
        atomic_store(&watcher->latest_event_id, (uint64_t)FSEventsGetCurrentEventId());
    }
    pthread_mutex_unlock(&watcher->lock);
    return 0;
}

uint64_t velo_watcher_latest_event_id(const VeloWatcher *watcher) {
    if (!watcher) return 0ULL;
    return atomic_load(&watcher->latest_event_id);
}

void velo_watcher_destroy(VeloWatcher *watcher) {
    if (!watcher) return;

    pthread_mutex_lock(&watcher->lock);
    if (watcher->fs_stream) {
        FSEventStreamStop(watcher->fs_stream);
        FSEventStreamInvalidate(watcher->fs_stream);
        FSEventStreamRelease(watcher->fs_stream);
        watcher->fs_stream = NULL;
    }
    dispatch_queue_t q = watcher->fs_queue;
    watcher->fs_queue = NULL;
    pthread_mutex_unlock(&watcher->lock);

    if (q) {
        dispatch_sync_f(q, NULL, velo_noop_dispatch_fn);
        dispatch_release(q);
    }

    atomic_store(&watcher->stop_requested, true);
    if (watcher->wake_pipe[1] >= 0) {
        char b = 1;
        ssize_t ignored = write(watcher->wake_pipe[1], &b, 1);
        (void)ignored;
    }
    if (watcher->kq_running) {
        pthread_join(watcher->kq_thread, NULL);
        watcher->kq_running = false;
    }

    for (size_t i = 0; i < watcher->dir_count; i++) {
        if (watcher->dirs[i]) {
            if (watcher->dirs[i]->fd >= 0) close(watcher->dirs[i]->fd);
            free(watcher->dirs[i]->path);
            free(watcher->dirs[i]);
        }
    }
    free(watcher->dirs);

    if (watcher->kq_fd >= 0) close(watcher->kq_fd);
    if (watcher->wake_pipe[0] >= 0) close(watcher->wake_pipe[0]);
    if (watcher->wake_pipe[1] >= 0) close(watcher->wake_pipe[1]);

    pthread_mutex_destroy(&watcher->lock);
    free(watcher);
}
