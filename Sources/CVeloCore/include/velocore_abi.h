#ifndef VELOCORE_ABI_H
#define VELOCORE_ABI_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

/* =========================================================================
 * VeloFS Core ABI v1 (C17 / ARM64 NEON / Darwin APFS)
 * ========================================================================= */

#define VELO_ABI_VERSION 1u
#define VELO_NODE_INVALID UINT32_MAX
#define VELO_CACHELINE 64

typedef uint32_t VeloNodeID;

typedef enum {
    VELO_FLAG_NONE        = 0u,
    VELO_FLAG_DIR         = 1u << 0,
    VELO_FLAG_FILE        = 1u << 1,
    VELO_FLAG_SYMLINK     = 1u << 2,
    VELO_FLAG_HIDDEN      = 1u << 3,
    VELO_FLAG_DATALESS    = 1u << 4,
    VELO_FLAG_APP_BUNDLE  = 1u << 5,
    VELO_FLAG_EXECUTABLE  = 1u << 6,
    VELO_FLAG_BROKEN_LINK = 1u << 7,
    VELO_FLAG_SPECIAL     = 1u << 8,
    VELO_FLAG_CLONE       = 1u << 9,
    VELO_FLAG_TOMBSTONE   = 1u << 10
} VeloNodeFlags;

typedef enum {
    VELO_GIT_NONE       = 0,
    VELO_GIT_CLEAN      = 1,
    VELO_GIT_MODIFIED   = 2,
    VELO_GIT_STAGED     = 3,
    VELO_GIT_UNTRACKED  = 4,
    VELO_GIT_IGNORED    = 5,
    VELO_GIT_CONFLICTED = 6
} VeloGitStatus;

typedef enum {
    VELO_KIND_UNKNOWN          = 0,
    VELO_KIND_REGULAR          = 1,
    VELO_KIND_DIRECTORY        = 2,
    VELO_KIND_SYMLINK          = 3,
    VELO_KIND_CLOUD_DATALESS   = 4,
    VELO_KIND_SPECIAL_DEVICE   = 5, /* FIFO, CHR, BLK, SOCK */
    VELO_KIND_PERMISSION_DENIED = 6,
    VELO_KIND_NOT_FOUND        = 7
} VeloFileKind;

typedef struct {
    VeloNodeID node_id;
    VeloNodeID parent_id;
    uint32_t   flags;
    uint64_t   logical_bytes;
    uint64_t   physical_bytes;
    int64_t    mtime_sec;
    int64_t    birthtime_sec;
    uint64_t   ino;
    int32_t    dev;
    uint16_t   ext_id;
    uint8_t    git_status;
    uint8_t    tag_mask;
    float      frecency;
    const char *name;
    uint16_t   name_len;
} VeloNodeView;

/* =========================================================================
 * 1. mmap SoA Arena & Warm-Start Cache (velo_arena.c)
 * ========================================================================= */

typedef struct VeloArena VeloArena;

VeloArena *velo_arena_create(uint32_t initial_capacity);
void       velo_arena_destroy(VeloArena *arena);

VeloNodeID velo_arena_add_node(
    VeloArena *arena,
    VeloNodeID parent_id,
    const char *raw_name,
    uint16_t name_len,
    uint32_t flags,
    uint64_t logical_bytes,
    uint64_t physical_bytes,
    int64_t mtime_sec,
    int64_t birthtime_sec,
    uint64_t ino,
    int32_t dev,
    uint8_t git_status,
    uint8_t tag_mask
);

void velo_arena_mark_tombstone(VeloArena *arena, VeloNodeID node_id);
bool velo_arena_get_node(const VeloArena *arena, VeloNodeID node_id, VeloNodeView *out_view);
size_t velo_arena_get_path(const VeloArena *arena, VeloNodeID node_id, char *out_buf, size_t buf_cap);
VeloNodeID velo_arena_find_by_path(const VeloArena *arena, const char *path);
uint32_t velo_arena_node_count(const VeloArena *arena);
size_t   velo_arena_ram_bytes(const VeloArena *arena);
void     velo_arena_touch_frecency(VeloArena *arena, VeloNodeID node_id, float delta);
void     velo_arena_set_git_status(VeloArena *arena, VeloNodeID node_id, uint8_t git_status);

/* Hardlink sibling lookup via (dev, ino) hash table */
size_t velo_arena_find_hardlinks(
    const VeloArena *arena,
    int32_t dev,
    uint64_t ino,
    VeloNodeID *out_nodes,
    size_t max_nodes
);

/* Warm-start compressed cache (~/Library/Caches/VeloFS/index.velocache) */
int velo_arena_save_cache(const VeloArena *arena, const char *cache_path, uint64_t fsevents_id);
VeloArena *velo_arena_load_cache(const char *cache_path, uint64_t *out_fsevents_id);

/* NFD -> NFC lowercase folding & 64-bit bloom hash */
size_t   velo_fold_nfc_utf8(const char *in_utf8, size_t in_len, char *out_utf8, size_t out_cap);
uint64_t velo_bloom64(const char *folded_utf8, size_t len);

/* =========================================================================
 * 2. VFS Directory Loader, Crawler & Dual-Tier Watchers (velo_vfs.c, velo_watcher.c)
 * ========================================================================= */

typedef struct {
    char     *name;
    uint16_t  name_len;
    uint32_t  flags;
    uint64_t  logical_bytes;
    uint64_t  physical_bytes;
    int64_t   mtime_sec;
    int64_t   mtime_nsec;
    int64_t   birthtime_sec;
    uint64_t  ino;
    int32_t   dev;
    uint16_t  mode;
    uint32_t  uid;
    uint32_t  gid;
    uint32_t  bsd_flags;
    uint32_t  nlink;
} VeloDirEntry;

typedef struct {
    VeloDirEntry *entries;
    size_t        count;
    size_t        capacity;
    char         *string_pool;
    size_t        string_pool_used;
    int           error_code;
    bool          is_local_volume;
    bool          permission_denied;
} VeloDirListing;

int  velo_list_dir_bulk(const char *dir_path, bool include_hidden, VeloDirListing *out_listing);
void velo_dir_listing_free(VeloDirListing *listing);

/* Recursive work-stealing tree indexer into VeloArena */
typedef struct {
    uint32_t max_threads;
    uint32_t max_depth;
    bool     include_hidden;
    bool     skip_dataless_contents;
    bool     local_mounts_only;
} VeloCrawlOptions;

int velo_crawl_tree(VeloArena *arena, const char *root_path, const VeloCrawlOptions *opts, uint32_t *out_added);

/* Streaming cancellable recursive crawler with progress callback & node cap */
typedef void (*VeloCrawlProgressCallback)(
    void *ctx,
    uint32_t nodes_indexed,
    uint32_t dirs_visited
);

typedef struct {
    uint32_t max_threads;
    uint32_t max_depth;
    uint32_t max_nodes;               /* 0 = unlimited */
    bool     include_hidden;
    bool     skip_dataless_contents;
    bool     local_mounts_only;
    bool     skip_slow_virtual_dirs;  /* skip CloudStorage/Caches/CoreSimulator/node_modules/.build when crawling broad roots like ~ */
    const volatile int *cancel_flag;
    VeloCrawlProgressCallback progress_cb;
    void    *progress_ctx;
    uint32_t progress_interval_nodes; /* e.g. 4096 */
} VeloCrawlOptionsEx;

int velo_crawl_tree_ex(
    VeloArena *arena,
    const char *root_path,
    const VeloCrawlOptionsEx *opts,
    VeloNodeID *out_root_id,
    uint32_t *out_added,
    bool *out_cancelled
);

VeloFileKind velo_stat_classify(const char *path, int *out_errno, uint64_t *out_size, uint32_t *out_flags, mode_t *out_mode);
bool velo_normalize_firmlink(const char *in_path, char *out_path, size_t out_cap);
bool velo_is_local_mount(const char *path, int *out_errno);

/* Dual-Tier Watcher: kqueue (<1ms active dir) + FSEvents (volume delta) */
typedef struct VeloWatcher VeloWatcher;
typedef void (*VeloWatcherCallback)(void *ctx, const char *path, uint32_t event_flags);

#define VELO_WATCH_WRITE  (1u << 0)
#define VELO_WATCH_RENAME (1u << 1)
#define VELO_WATCH_DELETE (1u << 2)
#define VELO_WATCH_ATTRIB (1u << 3)
#define VELO_WATCH_RESCAN (1u << 4)

VeloWatcher *velo_watcher_create(VeloArena *arena, VeloWatcherCallback cb, void *ctx);
int  velo_watcher_watch_dir(VeloWatcher *watcher, const char *dir_path);
int  velo_watcher_start_fsevents(VeloWatcher *watcher, const char *root_path, uint64_t since_event_id);
uint64_t velo_watcher_latest_event_id(const VeloWatcher *watcher);
void velo_watcher_destroy(VeloWatcher *watcher);

/* =========================================================================
 * 3. Transactional APFS I/O, Conflict Matrix, Undo & Busy-PID (velo_io.c)
 * ========================================================================= */

typedef enum {
    VELO_CONFLICT_UNIQUE        = 0,
    VELO_CONFLICT_NEWER         = 1,
    VELO_CONFLICT_OLDER         = 2,
    VELO_CONFLICT_IDENTICAL     = 3,
    VELO_CONFLICT_TYPE_MISMATCH = 4
} VeloConflictKind;

typedef enum {
    VELO_RESOLVE_KEEP_NEWER   = 0,
    VELO_RESOLVE_OVERWRITE    = 1,
    VELO_RESOLVE_SKIP         = 2,
    VELO_RESOLVE_RENAME_BOTH  = 3,
    VELO_RESOLVE_CLONE_BACKUP = 4
} VeloConflictResolution;

typedef struct {
    char             *rel_path;
    char             *src_path;
    char             *dst_path;
    uint64_t          src_size;
    uint64_t          dst_size;
    int64_t           src_mtime;
    int64_t           dst_mtime;
    VeloConflictKind  kind;
    VeloConflictResolution resolution;
} VeloConflictEntry;

typedef struct {
    VeloConflictEntry *entries;
    size_t             count;
} VeloConflictMatrix;

typedef struct {
    uint64_t bytes_done;
    uint64_t bytes_total;
    uint32_t items_done;
    uint32_t items_total;
    bool     used_apfs_clone;
    bool     cancelled;
} VeloIOProgress;

typedef bool (*VeloIOProgressCallback)(void *ctx, const VeloIOProgress *progress);

int velo_io_clone_or_copy(
    const char *src_path,
    const char *dst_path,
    bool verify_blake3,
    bool record_undo,
    const char *ledger_path,
    VeloIOProgressCallback cb,
    void *cb_ctx,
    bool *out_used_clone
);

int velo_io_move_excl(const char *src_path, const char *dst_path, bool record_undo, const char *ledger_path);
int velo_io_swap_atomic(const char *path_a, const char *path_b, bool record_undo, const char *ledger_path);
int velo_io_trash(const char *path, bool record_undo, const char *ledger_path, char *out_trash_path, size_t trash_cap);

int  velo_io_analyze_conflicts(const char *src_dir, const char *dst_dir, VeloConflictMatrix *out_matrix);
void velo_io_conflict_matrix_free(VeloConflictMatrix *matrix);
int  velo_io_apply_conflicts(const VeloConflictMatrix *matrix, bool is_move, const char *ledger_path);

int  velo_io_undo_last(const char *ledger_path, char *out_summary, size_t summary_cap);
int  velo_io_redo_last(const char *ledger_path, char *out_summary, size_t summary_cap);

typedef struct {
    int32_t pid;
    char    proc_name[256];
    char    open_path[1024];
} VeloBusyPID;

typedef struct {
    VeloBusyPID *items;
    size_t       count;
} VeloBusyPIDList;

int  velo_io_find_busy_pids(const char *mount_or_path, VeloBusyPIDList *out_list);
void velo_io_busy_pids_free(VeloBusyPIDList *list);

/* =========================================================================
 * 4. ARM64 NEON Fuzzy Search, Query DSL & Content Search
 * ========================================================================= */

#define VELO_MAX_MATCH_POSITIONS 64

typedef struct {
    VeloNodeID node_id;
    int32_t    score;
    uint16_t   match_count;
    uint16_t   match_positions[VELO_MAX_MATCH_POSITIONS]; /* byte offsets in basename */
} VeloFuzzyMatch;

typedef struct {
    VeloFuzzyMatch *matches;
    size_t          count;
    size_t          stage1_survivors;
    double          elapsed_ms;
} VeloFuzzyResults;

typedef enum {
    VELO_FILTER_TYPE_ANY     = 0,
    VELO_FILTER_TYPE_DIR     = 1,
    VELO_FILTER_TYPE_FILE    = 2,
    VELO_FILTER_TYPE_SYMLINK = 3,
    VELO_FILTER_TYPE_APP     = 4
} VeloFilterType;

typedef enum {
    VELO_ATOM_FUZZY  = 0,
    VELO_ATOM_EXACT  = 1,
    VELO_ATOM_PREFIX = 2,
    VELO_ATOM_SUFFIX = 3
} VeloAtomMode;

typedef struct {
    char         *pattern;
    char         *folded_pattern;
    uint64_t      bloom64;
    VeloAtomMode  mode;
    bool          negated;
} VeloQueryAtom;

typedef struct {
    VeloQueryAtom *atoms;
    size_t         atom_count;
    VeloFilterType type_filter;
    char         **extensions;
    size_t         ext_count;
    int64_t        min_size;
    int64_t        max_size;
    int64_t        modified_after_sec;
    int64_t        modified_before_sec;
    int8_t         git_filter;     /* -1 any, or VeloGitStatus */
    int8_t         dataless_filter;/* -1 any, 0 false, 1 true */
    bool           scope_here;
    bool           content_mode;
    char          *content_pattern;
    char          *tag_filter;
    bool           typo_tolerance;
    bool           smart_case_sensitive;
} VeloParsedQuery;

int  velo_query_parse(const char *raw_query, VeloParsedQuery *out_query);
void velo_query_free(VeloParsedQuery *query);

int velo_fuzzy_search(
    const VeloArena *arena,
    const VeloParsedQuery *query,
    VeloNodeID scope_parent_id, /* VELO_NODE_INVALID for global */
    size_t max_results,
    VeloFuzzyResults *out_results
);
void velo_fuzzy_results_free(VeloFuzzyResults *results);

/* Exposed Scalar Reference Engines for Red-Team NEON vs Scalar Parity Tests */
size_t velo_stage1_scalar(
    const uint64_t *path_blooms,
    const uint32_t *flags,
    uint32_t node_count,
    uint64_t query_mask,
    uint32_t *out_indices,
    size_t out_cap
);

int32_t velo_sw_score_scalar(
    const char *candidate,
    size_t cand_len,
    const char *pattern,
    size_t pat_len,
    bool case_sensitive,
    bool is_basename,
    uint16_t *out_positions,
    uint16_t *out_pos_count
);

int32_t velo_sw_score_neon_batch8(
    const char *const candidates[8],
    const uint16_t cand_lens[8],
    const char *pattern,
    size_t pat_len,
    bool case_sensitive,
    int32_t out_scores[8]
);

/* Multi-threaded mmap + NEON Content Search */
typedef struct {
    char     *file_path;
    uint64_t  line_number;
    uint64_t  byte_offset;
    uint16_t  match_col;
    uint16_t  match_len;
    char     *line_preview;
} VeloContentMatch;

typedef struct {
    VeloContentMatch *matches;
    size_t            count;
    size_t            files_scanned;
    size_t            files_skipped_dataless;
    size_t            files_skipped_binary;
    double            elapsed_ms;
} VeloContentResults;

int velo_content_search(
    const char *root_or_file,
    const char *pattern,
    bool use_regex,
    bool case_sensitive,
    size_t max_matches,
    VeloContentResults *out_results
);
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
);
bool velo_file_is_text_probe(const char *path);
void velo_content_results_free(VeloContentResults *results);

/* =========================================================================
 * 4B. Composable C17 Multi-Threaded Pipe & Regex Arena Evaluator (velo_pipe.c)
 * ========================================================================= */

typedef enum {
    VELO_SEMANTIC_ANY        = 0,
    VELO_SEMANTIC_TEXT       = 1,
    VELO_SEMANTIC_CODE       = 2,
    VELO_SEMANTIC_JSON       = 3,
    VELO_SEMANTIC_MARKDOWN   = 4,
    VELO_SEMANTIC_DATA       = 5,
    VELO_SEMANTIC_IMAGE      = 6,
    VELO_SEMANTIC_VIDEO      = 7,
    VELO_SEMANTIC_AUDIO      = 8,
    VELO_SEMANTIC_MEDIA      = 9,
    VELO_SEMANTIC_ARCHIVE    = 10,
    VELO_SEMANTIC_DOCUMENT   = 11,
    VELO_SEMANTIC_BINARY     = 12,
    VELO_SEMANTIC_EXECUTABLE = 13,
    VELO_SEMANTIC_FONT       = 14,
    VELO_SEMANTIC_MODEL3D    = 15
} VeloSemanticType;

typedef enum {
    VELO_REGEX_TARGET_NAME = 0,
    VELO_REGEX_TARGET_PATH = 1,
    VELO_REGEX_TARGET_EXT  = 2
} VeloRegexTarget;

typedef struct {
    const char      *pattern;
    VeloRegexTarget  target;
    bool             case_sensitive;
    bool             negated;
} VeloRegexFilter;

typedef enum {
    VELO_PIPE_SORT_SCORE = 0,
    VELO_PIPE_SORT_NAME  = 1,
    VELO_PIPE_SORT_SIZE  = 2,
    VELO_PIPE_SORT_MTIME = 3,
    VELO_PIPE_SORT_DEPTH = 4
} VeloPipeSortKey;

typedef struct {
    const char            *fuzzy_query;
    VeloFilterType         type_filter;
    bool                   type_negated;
    VeloSemanticType       semantic_type;
    bool                   semantic_negated;
    bool                   probe_extensionless_text;
    const char *const     *extensions;
    size_t                 ext_count;
    const char *const     *excluded_extensions;
    size_t                 excluded_ext_count;
    const VeloRegexFilter *regex_filters;
    size_t                 regex_count;
    int64_t                min_size;
    int64_t                max_size;
    bool                   min_size_exclusive;
    bool                   max_size_exclusive;
    int64_t                mtime_after_sec;
    int64_t                mtime_before_sec;
    int64_t                birthtime_after_sec;
    int64_t                birthtime_before_sec;
    int32_t                min_depth;
    int32_t                max_depth;
    int8_t                 hidden_filter;
    int8_t                 dataless_filter;
    int8_t                 executable_filter;
    int8_t                 git_filter;
    VeloNodeID             scope_parent_id;
    bool                   exclude_scope_root;
    VeloPipeSortKey        sort_key;
    bool                   sort_ascending;
    size_t                 max_results;
    const volatile int    *cancel_flag;
} VeloPipeFilterSpec;

typedef struct {
    VeloFuzzyMatch *matches;
    size_t          count;
    size_t          total_matched;
    size_t          nodes_scanned;
    double          elapsed_ms;
    bool            cancelled;
    int             regex_error_index;
} VeloPipeResults;

int  velo_pipe_eval_arena(
    const VeloArena *arena,
    const VeloPipeFilterSpec *spec,
    VeloPipeResults *out_results
);
void velo_pipe_results_free(VeloPipeResults *results);

/* =========================================================================
 * 5. NEON Hashing, Deep Forensics, Git & Mach-O
 * ========================================================================= */

typedef struct {
    uint8_t  blake3[32];
    uint8_t  sha256[32];
    uint32_t crc32c;
    char     blake3_hex[65];
    char     sha256_hex[65];
    char     crc32c_hex[9];
    bool     from_cache;
    bool     skipped_dataless;
    double   throughput_mbps;
} VeloHashResult;

int      velo_hash_file(const char *path, bool compute_blake3, bool compute_sha256, bool compute_crc32c, VeloHashResult *out_res);
void     velo_hash_bytes(const uint8_t *data, size_t len, uint8_t out_blake3[32], uint8_t out_sha256[32], uint32_t *out_crc32c);
uint32_t velo_crc32c(uint32_t crc, const uint8_t *data, size_t len);

typedef struct {
    char    *name;
    uint8_t *value;
    size_t   size;
    char    *decoded_preview;
} VeloXattrEntry;

typedef struct {
    int32_t pid;
    char    proc_name[256];
    int32_t fd;
    uint32_t open_flags;
} VeloOpenFDInfo;

typedef struct {
    VeloFileKind kind;
    int          error_code;
    uint64_t     logical_bytes;
    uint64_t     physical_bytes;
    double       sparse_percent;
    bool         is_apfs_clone;
    bool         is_dataless;
    uint64_t     ino;
    int32_t      dev;
    uint32_t     nlink;
    uint16_t     mode;
    uint32_t     uid;
    uint32_t     gid;
    char         user_name[128];
    char         group_name[128];
    char         perm_symbolic[16];
    char         perm_octal[8];
    uint32_t     bsd_flags;
    char         bsd_flags_str[256];
    char         acl_summary[256];
    int64_t      mtime_sec;
    int64_t      mtime_nsec;
    int64_t      atime_sec;
    int64_t      ctime_sec;
    int64_t      birthtime_sec;
    char         symlink_target[1024];
    bool         symlink_broken;
    char         magic_description[256];
    char         quarantine_summary[512];
    char         where_froms[1024];
    VeloXattrEntry *xattrs;
    size_t          xattr_count;
} VeloForensicsInfo;

int  velo_forensics_inspect(const char *path, VeloForensicsInfo *out_info);
void velo_forensics_free(VeloForensicsInfo *info);
int  velo_xattr_set(const char *path, const char *name, const uint8_t *data, size_t len);
int  velo_xattr_remove(const char *path, const char *name);
int  velo_open_fds_for_path(const char *path, VeloOpenFDInfo **out_fds, size_t *out_count);
void velo_open_fds_free(VeloOpenFDInfo *fds);

typedef struct {
    bool          in_repo;
    char          repo_root[1024];
    char          branch[256];
    char          head_oid[41];
    char          commit_summary[512];
    VeloGitStatus file_status;
    uint32_t      dirty_count;
    uint32_t      staged_count;
    uint32_t      untracked_count;
} VeloGitRepoInfo;

int velo_git_inspect_file(const char *path, VeloGitRepoInfo *out_info);

typedef struct {
    char     arch[32];
    uint64_t offset;
    uint64_t size;
    char     min_os[32];
    char     sdk_version[32];
    bool     is_pie;
    bool     has_code_signature;
    char     team_id[64];
    char     signing_id[256];
} VeloMachOSlice;

typedef struct {
    bool            is_macho;
    bool            is_fat;
    VeloMachOSlice *slices;
    size_t          slice_count;
    char          **dylibs;
    size_t          dylib_count;
    char           *entitlements_xml;
} VeloMachOInfo;

int  velo_macho_inspect(const char *path, VeloMachOInfo *out_info);
void velo_macho_free(VeloMachOInfo *info);

/* =========================================================================
 * 6. Universal Preview Parsers (Text/CSV/Hex, Archive, Parquet, SQLite, Waveform)
 * ========================================================================= */

typedef struct {
    VeloFileKind kind;
    int          error_code;
    uint64_t     file_size;
    uint64_t     window_offset;
    size_t       window_len;
    const char  *data;
    uint64_t    *line_offsets; /* offsets relative to window_offset */
    size_t       line_count;
    bool         is_binary;
    bool         truncated;
    char         magic_desc[128];
    void        *_internal_map;
} VeloTextWindow;

VeloFileKind velo_preview_classify(const char *path, int *out_errno, uint64_t *out_size);
int  velo_text_open_window(const char *path, uint64_t offset, size_t max_window_bytes, size_t max_lines, VeloTextWindow *out_win);
void velo_text_window_free(VeloTextWindow *win);

typedef struct {
    char   **columns;
    size_t   col_count;
    char   **col_types;
    char   **cells; /* row-major: row * col_count + col */
    size_t   row_count;
    char     delimiter;
} VeloCsvTable;

int  velo_csv_parse_window(const char *data, size_t len, size_t max_rows, bool is_jsonl, VeloCsvTable *out_table);
void velo_csv_free(VeloCsvTable *table);

int velo_hex_read_slice(const char *path, uint64_t offset, size_t len, uint8_t *out_buf, size_t *out_read);
int velo_hex_extract_strings(const char *path, uint64_t max_scan_bytes, size_t min_run, char **out_text, size_t *out_len);

typedef struct {
    char    *path;
    uint64_t uncompressed_size;
    uint64_t compressed_size;
    bool     is_dir;
    uint32_t method;
    uint64_t data_offset;
} VeloArchiveEntry;

typedef struct {
    char             format[32];
    VeloArchiveEntry *entries;
    size_t            count;
    uint64_t          total_uncompressed;
    uint64_t          total_compressed;
    bool              rejected_unsafe;
    char              safety_reason[256];
} VeloArchiveTree;

int  velo_archive_inspect(const char *path, VeloArchiveTree *out_tree);
int  velo_archive_extract_entry_mem(const char *archive_path, const char *entry_path, uint64_t max_bytes, uint8_t **out_data, size_t *out_len);
void velo_archive_free(VeloArchiveTree *tree);

typedef struct {
    char *name;
    char *physical_type;
    char *logical_type;
    char *codec;
} VeloParquetColumn;

typedef struct {
    bool               valid;
    int64_t            num_rows;
    uint32_t           num_row_groups;
    char               created_by[128];
    VeloParquetColumn *columns;
    size_t             column_count;
} VeloParquetInfo;

int  velo_parquet_inspect(const char *path, VeloParquetInfo *out_info);
void velo_parquet_free(VeloParquetInfo *info);

typedef struct {
    char    *name;
    char    *type;
    char    *ddl;
    int64_t  row_count;
} VeloSqliteTableMeta;

typedef struct {
    bool                 valid;
    bool                 busy_fallback_immutable;
    VeloSqliteTableMeta *tables;
    size_t               table_count;
} VeloSqliteInfo;

typedef struct {
    char   **col_names;
    size_t   col_count;
    char   **cells;
    size_t   row_count;
} VeloSqliteTableData;

int  velo_sqlite_inspect(const char *path, VeloSqliteInfo *out_info);
int  velo_sqlite_read_table(const char *path, const char *table_name, size_t limit, size_t offset, VeloSqliteTableData *out_data);
void velo_sqlite_info_free(VeloSqliteInfo *info);
void velo_sqlite_table_data_free(VeloSqliteTableData *data);

typedef struct {
    float  *peaks;
    float  *rms;
    size_t  bucket_count;
    float   peak_dbfs;
} VeloWaveformData;

int  velo_waveform_compute_pcm(const float *samples, size_t sample_count, size_t buckets, VeloWaveformData *out_data);
void velo_waveform_free(VeloWaveformData *data);

typedef struct {
    uint32_t r[256];
    uint32_t g[256];
    uint32_t b[256];
    uint32_t luma[256];
    uint32_t pixel_count;
} VeloHistogramData;

void velo_histogram_compute_rgba(const uint8_t *rgba, size_t pixel_count, VeloHistogramData *out_hist);

#ifdef __cplusplus
}
#endif

#endif /* VELOCORE_ABI_H */
