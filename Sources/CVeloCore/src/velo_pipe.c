#include "../include/velocore_abi.h"
#include "velo_internal.h"

#include <arm_neon.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <limits.h>
#include <regex.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

/* =========================================================================
 * Composable C17 Multi-Threaded Pipe, Semantic Type & Regex Arena Evaluator
 * ========================================================================= */

static int velo_pipe_strcasecmp(const char *a, const char *b) {
    while (*a && *b) {
        unsigned char ca = (unsigned char)velo_ascii_lower(*a);
        unsigned char cb = (unsigned char)velo_ascii_lower(*b);
        if (ca != cb) return (int)ca - (int)cb;
        a++;
        b++;
    }
    return (int)(unsigned char)velo_ascii_lower(*a) -
           (int)(unsigned char)velo_ascii_lower(*b);
}

static bool velo_ext_in_table(const char *ext, const char *const *table, size_t n) {
    for (size_t i = 0; i < n; i++) {
        if (velo_pipe_strcasecmp(ext, table[i]) == 0) return true;
    }
    return false;
}

static bool velo_ext_matches_semantic(const char *ext, VeloSemanticType sem) {
    if (!ext || ext[0] == '\0') return false;
    if (ext[0] == '.') ext++;
    if (ext[0] == '\0') return false;

    static const char *const kCodeExts[] = {
        "swift","c","h","cc","cpp","cxx","hh","hpp","m","mm","metal","rs","zig",
        "go","py","pyi","js","mjs","cjs","ts","tsx","jsx","java","kt","kts","scala",
        "rb","php","pl","pm","lua","sh","bash","zsh","fish","ps1","sql","r","jl",
        "dart","ex","exs","erl","hs","ml","mli","fs","clj","cljs","scm","el","vim",
        "asm","s","cmake","mk","gradle","groovy","proto","thrift","graphql","gql",
        "wgsl","glsl","hlsl","astro","vue","svelte","css","scss","sass","less","html",
        "htm","xml","xhtml","svg","plist","xcconfig","entitlements","dockerfile","tf",
        "tfvars","hcl","nix","mojo","v","nim","cr","d","f90","cob","sol","move"
    };
    static const char *const kJsonExts[] = {
        "json","jsonl","ndjson","geojson","jsonc","json5","topojson","webmanifest","har"
    };
    static const char *const kMarkdownExts[] = {
        "md","markdown","mdown","mkd","mdx","rmd"
    };
    static const char *const kDataExts[] = {
        "csv","tsv","psv","json","jsonl","ndjson","parquet","pq","sqlite","sqlite3",
        "db","yaml","yml","toml","ini","cfg","conf","env","properties","xml","avro",
        "feather","arrow","orc","xlsx","xls","ods"
    };
    static const char *const kTextExtraExts[] = {
        "txt","text","log","out","err","readme","license","copying","authors","changes",
        "changelog","todo","org","tex","latex","bib","rst","adoc","asciidoc","rtf",
        "diff","patch","gitignore","gitattributes","gitmodules","editorconfig","npmrc",
        "yarnrc","bashrc","zshrc","profile","vimrc","tmux","lock","resolved","sum",
        "mod","pbxproj","strings","xcstrings","modulemap","tbd","def","map","srt","vtt",
        "ics","vcf","pem","crt","cer","pub","asc","sig","nfo","diz"
    };
    static const char *const kImageExts[] = {
        "png","jpg","jpeg","gif","webp","avif","heic","heif","tif","tiff","bmp","ico",
        "icns","svg","svgz","psd","psb","ai","eps","exr","hdr","dng","cr2","cr3","nef",
        "arw","raf","orf","rw2","pef","srw","jxl","jp2","tga","dds","qoi","apng"
    };
    static const char *const kVideoExts[] = {
        "mp4","mov","m4v","mkv","webm","avi","wmv","flv","mpg","mpeg","ts","m2ts",
        "mts","3gp","ogv","vob","mxf","prores","rmvb","asf"
    };
    static const char *const kAudioExts[] = {
        "mp3","m4a","aac","wav","aif","aiff","flac","ogg","oga","opus","wma","alac",
        "caf","mid","midi","ac3","dts","ape","wv","mka"
    };
    static const char *const kArchiveExts[] = {
        "zip","tar","gz","tgz","bz2","tbz2","xz","txz","zst","tzst","7z","rar","lz4",
        "lzma","cab","iso","dmg","pkg","mpkg","xar","cpio","deb","rpm","whl","jar",
        "war","ear","apk","ipa","aar","egg","crx","xpi","asar"
    };
    static const char *const kDocumentExts[] = {
        "pdf","doc","docx","odt","rtf","rtfd","pages","key","numbers","ppt","pptx",
        "odp","xls","xlsx","ods","epub","mobi","azw3","djvu","ps","tex","org","md","markdown"
    };
    static const char *const kBinaryExts[] = {
        "o","a","so","dylib","dll","exe","bin","dat","class","pyc","pyo","wasm","bc",
        "metallib","car","nib","storyboardc","momd","velocache","idx","pack","node",
        "macho","elf","dex","odex","vdex"
    };
    static const char *const kFontExts[] = {
        "ttf","otf","ttc","otc","woff","woff2","dfont","pfb","pfa","eot"
    };
    static const char *const kModel3DExts[] = {
        "usdz","usda","usdc","usd","obj","stl","ply","dae","glb","gltf","fbx","3ds","blend"
    };

    switch (sem) {
        case VELO_SEMANTIC_ANY:
            return true;
        case VELO_SEMANTIC_CODE:
            return velo_ext_in_table(ext, kCodeExts, sizeof(kCodeExts) / sizeof(kCodeExts[0]));
        case VELO_SEMANTIC_JSON:
            return velo_ext_in_table(ext, kJsonExts, sizeof(kJsonExts) / sizeof(kJsonExts[0]));
        case VELO_SEMANTIC_MARKDOWN:
            return velo_ext_in_table(ext, kMarkdownExts, sizeof(kMarkdownExts) / sizeof(kMarkdownExts[0]));
        case VELO_SEMANTIC_DATA:
            return velo_ext_in_table(ext, kDataExts, sizeof(kDataExts) / sizeof(kDataExts[0]));
        case VELO_SEMANTIC_TEXT:
            return velo_ext_in_table(ext, kTextExtraExts, sizeof(kTextExtraExts) / sizeof(kTextExtraExts[0])) ||
                   velo_ext_in_table(ext, kCodeExts, sizeof(kCodeExts) / sizeof(kCodeExts[0])) ||
                   velo_ext_in_table(ext, kJsonExts, sizeof(kJsonExts) / sizeof(kJsonExts[0])) ||
                   velo_ext_in_table(ext, kMarkdownExts, sizeof(kMarkdownExts) / sizeof(kMarkdownExts[0])) ||
                   velo_pipe_strcasecmp(ext, "csv") == 0 ||
                   velo_pipe_strcasecmp(ext, "tsv") == 0 ||
                   velo_pipe_strcasecmp(ext, "yaml") == 0 ||
                   velo_pipe_strcasecmp(ext, "yml") == 0 ||
                   velo_pipe_strcasecmp(ext, "toml") == 0 ||
                   velo_pipe_strcasecmp(ext, "ini") == 0 ||
                   velo_pipe_strcasecmp(ext, "cfg") == 0 ||
                   velo_pipe_strcasecmp(ext, "conf") == 0 ||
                   velo_pipe_strcasecmp(ext, "env") == 0 ||
                   velo_pipe_strcasecmp(ext, "properties") == 0;
        case VELO_SEMANTIC_IMAGE:
            return velo_ext_in_table(ext, kImageExts, sizeof(kImageExts) / sizeof(kImageExts[0]));
        case VELO_SEMANTIC_VIDEO:
            return velo_ext_in_table(ext, kVideoExts, sizeof(kVideoExts) / sizeof(kVideoExts[0]));
        case VELO_SEMANTIC_AUDIO:
            return velo_ext_in_table(ext, kAudioExts, sizeof(kAudioExts) / sizeof(kAudioExts[0]));
        case VELO_SEMANTIC_MEDIA:
            return velo_ext_in_table(ext, kImageExts, sizeof(kImageExts) / sizeof(kImageExts[0])) ||
                   velo_ext_in_table(ext, kVideoExts, sizeof(kVideoExts) / sizeof(kVideoExts[0])) ||
                   velo_ext_in_table(ext, kAudioExts, sizeof(kAudioExts) / sizeof(kAudioExts[0]));
        case VELO_SEMANTIC_ARCHIVE:
            return velo_ext_in_table(ext, kArchiveExts, sizeof(kArchiveExts) / sizeof(kArchiveExts[0]));
        case VELO_SEMANTIC_DOCUMENT:
            return velo_ext_in_table(ext, kDocumentExts, sizeof(kDocumentExts) / sizeof(kDocumentExts[0]));
        case VELO_SEMANTIC_BINARY:
            return velo_ext_in_table(ext, kBinaryExts, sizeof(kBinaryExts) / sizeof(kBinaryExts[0])) ||
                   velo_ext_in_table(ext, kImageExts, sizeof(kImageExts) / sizeof(kImageExts[0])) ||
                   velo_ext_in_table(ext, kVideoExts, sizeof(kVideoExts) / sizeof(kVideoExts[0])) ||
                   velo_ext_in_table(ext, kAudioExts, sizeof(kAudioExts) / sizeof(kAudioExts[0])) ||
                   velo_ext_in_table(ext, kArchiveExts, sizeof(kArchiveExts) / sizeof(kArchiveExts[0])) ||
                   velo_ext_in_table(ext, kFontExts, sizeof(kFontExts) / sizeof(kFontExts[0]));
        case VELO_SEMANTIC_EXECUTABLE:
            return velo_pipe_strcasecmp(ext, "dylib") == 0 ||
                   velo_pipe_strcasecmp(ext, "so") == 0 ||
                   velo_pipe_strcasecmp(ext, "app") == 0 ||
                   velo_pipe_strcasecmp(ext, "command") == 0 ||
                   velo_pipe_strcasecmp(ext, "sh") == 0;
        case VELO_SEMANTIC_FONT:
            return velo_ext_in_table(ext, kFontExts, sizeof(kFontExts) / sizeof(kFontExts[0]));
        case VELO_SEMANTIC_MODEL3D:
            return velo_ext_in_table(ext, kModel3DExts, sizeof(kModel3DExts) / sizeof(kModel3DExts[0]));
        default:
            return false;
    }
}

static bool velo_known_extensionless_text_name(const char *name, uint16_t len) {
    static const char *const kNames[] = {
        "Makefile","GNUmakefile","makefile","Dockerfile","Containerfile","Rakefile",
        "Gemfile","Podfile","Fastfile","Brewfile","Vagrantfile","Procfile","Justfile",
        "LICENSE","LICENCE","README","CHANGELOG","AUTHORS","COPYING","INSTALL","NOTICE",
        "TODO","VERSION","OWNERS","CODEOWNERS","BUILD","WORKSPACE","Jenkinsfile",
        ".gitignore",".gitattributes",".gitmodules",".editorconfig",".env",".npmrc",
        ".bashrc",".zshrc",".zprofile",".profile",".vimrc",".tmux.conf",".clang-format"
    };
    for (size_t i = 0; i < sizeof(kNames) / sizeof(kNames[0]); i++) {
        size_t kl = strlen(kNames[i]);
        if (kl == len && strncasecmp(name, kNames[i], len) == 0) {
            return true;
        }
    }
    return false;
}

static size_t velo_pipe_build_path_unlocked(
    const VeloArena *arena,
    VeloNodeID node_id,
    char *out_buf,
    size_t buf_cap
) {
    if (!arena || !out_buf || buf_cap == 0u || node_id >= arena->count) return 0u;
    VeloNodeID chain[256];
    size_t depth = 0u;
    VeloNodeID cur = node_id;
    while (cur != VELO_NODE_INVALID && cur < arena->count && depth < 256u) {
        chain[depth++] = cur;
        VeloNodeID next = arena->parent_id[cur];
        if (next == cur) break;
        cur = next;
    }
    size_t pos = 0u;
    for (size_t idx = depth; idx > 0u; idx--) {
        VeloNodeID nid = chain[idx - 1u];
        const char *seg = arena->name_slab.base + arena->name_offset[nid];
        uint16_t slen = arena->name_len[nid];
        if (slen == 0u) continue;
        if (pos > 0u && out_buf[pos - 1u] != '/' && seg[0] != '/') {
            if (pos + 1u >= buf_cap) break;
            out_buf[pos++] = '/';
        }
        size_t avail = (buf_cap - 1u > pos) ? (buf_cap - 1u - pos) : 0u;
        size_t cpy = (slen < avail) ? slen : avail;
        if (cpy > 0u) {
            memcpy(out_buf + pos, seg, cpy);
            pos += cpy;
        }
    }
    out_buf[pos] = '\0';
    return pos;
}

/* Compute relative depth under scope_parent_id; returns -1 if not in scope */
static int32_t velo_pipe_relative_depth_unlocked(
    const VeloArena *arena,
    VeloNodeID id,
    VeloNodeID scope_parent_id,
    VeloNodeID *cached_pid,
    int32_t *cached_pdepth
) {
    if (scope_parent_id == VELO_NODE_INVALID) {
        /* Depth relative to arena root (parent_id == VELO_NODE_INVALID) */
        VeloNodeID pid = arena->parent_id[id];
        if (pid == VELO_NODE_INVALID) return 0;
        if (pid == *cached_pid && *cached_pdepth >= 0) {
            return *cached_pdepth + 1;
        }
        int32_t d = 0;
        VeloNodeID cur = pid;
        for (int guard = 0; guard < 256 && cur != VELO_NODE_INVALID && cur < arena->count; guard++) {
            d++;
            VeloNodeID next = arena->parent_id[cur];
            if (next == cur) break;
            cur = next;
        }
        *cached_pid = pid;
        *cached_pdepth = d - 1;
        return d;
    }

    if (id == scope_parent_id) return 0;
    VeloNodeID pid = arena->parent_id[id];
    if (pid == *cached_pid) {
        return (*cached_pdepth >= 0) ? (*cached_pdepth + 1) : -1;
    }

    int32_t d = 0;
    VeloNodeID cur = pid;
    for (int guard = 0; guard < 256 && cur != VELO_NODE_INVALID && cur < arena->count; guard++) {
        if (cur == scope_parent_id) {
            *cached_pid = pid;
            *cached_pdepth = d;
            return d + 1;
        }
        d++;
        VeloNodeID next = arena->parent_id[cur];
        if (next == cur) break;
        cur = next;
    }
    *cached_pid = pid;
    *cached_pdepth = -1;
    return -1;
}

static bool velo_pipe_subseq(const char *hay, size_t hay_len, const char *pat, size_t pat_len, bool case_sens) {
    if (pat_len == 0u) return true;
    if (hay_len < pat_len) return false;
    size_t pi = 0u;
    if (case_sens) {
        for (size_t i = 0u; i < hay_len && pi < pat_len; i++) {
            if (hay[i] == pat[pi]) pi++;
        }
    } else {
        for (size_t i = 0u; i < hay_len && pi < pat_len; i++) {
            if (velo_ascii_lower(hay[i]) == velo_ascii_lower(pat[pi])) pi++;
        }
    }
    return pi == pat_len;
}

static bool velo_pipe_substr(const char *hay, size_t hay_len, const char *pat, size_t pat_len, bool case_sens) {
    if (pat_len == 0u) return true;
    if (hay_len < pat_len) return false;
    size_t lim = hay_len - pat_len;
    for (size_t i = 0u; i <= lim; i++) {
        bool ok = true;
        if (case_sens) {
            ok = (memcmp(hay + i, pat, pat_len) == 0);
        } else {
            for (size_t j = 0u; j < pat_len; j++) {
                if (velo_ascii_lower(hay[i + j]) != velo_ascii_lower(pat[j])) {
                    ok = false;
                    break;
                }
            }
        }
        if (ok) return true;
    }
    return false;
}

static bool velo_pipe_match_atom(
    const char *name,
    size_t name_len,
    const char *full_path,
    size_t path_len,
    const VeloQueryAtom *atom,
    bool case_sens,
    int32_t *out_score,
    uint16_t *out_pos,
    uint16_t *out_pos_count
) {
    const char *pat = case_sens ? atom->pattern : atom->folded_pattern;
    size_t plen = pat ? strlen(pat) : 0u;
    if (plen == 0u) return true;

    if (atom->mode == VELO_ATOM_PREFIX) {
        bool m = (name_len >= plen) &&
                 velo_pipe_substr(name, plen, pat, plen, case_sens);
        if (m && out_score) *out_score += (int32_t)plen * 24 + 48;
        if (m && out_pos && out_pos_count && *out_pos_count == 0u) {
            size_t c = (plen < VELO_MAX_MATCH_POSITIONS) ? plen : VELO_MAX_MATCH_POSITIONS;
            for (size_t i = 0u; i < c; i++) out_pos[i] = (uint16_t)i;
            *out_pos_count = (uint16_t)c;
        }
        return m;
    }
    if (atom->mode == VELO_ATOM_SUFFIX) {
        bool m = (name_len >= plen) &&
                 velo_pipe_substr(name + (name_len - plen), plen, pat, plen, case_sens);
        if (m && out_score) *out_score += (int32_t)plen * 22 + 32;
        if (m && out_pos && out_pos_count && *out_pos_count == 0u) {
            size_t off = name_len - plen;
            size_t c = (plen < VELO_MAX_MATCH_POSITIONS) ? plen : VELO_MAX_MATCH_POSITIONS;
            for (size_t i = 0u; i < c; i++) out_pos[i] = (uint16_t)(off + i);
            *out_pos_count = (uint16_t)c;
        }
        return m;
    }
    if (atom->mode == VELO_ATOM_EXACT) {
        if (velo_pipe_substr(name, name_len, pat, plen, case_sens)) {
            if (out_score) *out_score += (int32_t)plen * 24 + 36;
            if (out_pos && out_pos_count && *out_pos_count == 0u) {
                /* locate offset for highlight */
                for (size_t i = 0u; i + plen <= name_len; i++) {
                    if (velo_pipe_substr(name + i, plen, pat, plen, case_sens)) {
                        size_t c = (plen < VELO_MAX_MATCH_POSITIONS) ? plen : VELO_MAX_MATCH_POSITIONS;
                        for (size_t k = 0u; k < c; k++) out_pos[k] = (uint16_t)(i + k);
                        *out_pos_count = (uint16_t)c;
                        break;
                    }
                }
            }
            return true;
        }
        if (full_path && velo_pipe_substr(full_path, path_len, pat, plen, case_sens)) {
            if (out_score) *out_score += (int32_t)plen * 14;
            return true;
        }
        return false;
    }

    /* Fuzzy atom: prefer basename Smith-Waterman, fallback to full path */
    if (velo_pipe_subseq(name, name_len, pat, plen, case_sens)) {
        uint16_t tmp_pos[VELO_MAX_MATCH_POSITIONS];
        uint16_t tmp_cnt = 0u;
        int32_t s = velo_sw_score_scalar(
            name, name_len, pat, plen, case_sens, true,
            (out_pos && out_pos_count && *out_pos_count == 0u) ? tmp_pos : NULL,
            (out_pos && out_pos_count && *out_pos_count == 0u) ? &tmp_cnt : NULL
        );
        if (s > INT32_MIN / 4) {
            if (out_score) *out_score += s;
            if (out_pos && out_pos_count && *out_pos_count == 0u && tmp_cnt > 0u) {
                memcpy(out_pos, tmp_pos, tmp_cnt * sizeof(uint16_t));
                *out_pos_count = tmp_cnt;
            }
            return true;
        }
    }
    /* Full-path fallback: only match across parent folders when query explicitly references a path
     * separator OR the subsequence aligns tightly (preventing 150-char random scattered path noise!) */
    if (full_path && velo_pipe_subseq(full_path, path_len, pat, plen, case_sens)) {
        uint16_t path_pos[VELO_MAX_MATCH_POSITIONS];
        uint16_t path_cnt = 0u;
        int32_t s = velo_sw_score_scalar(full_path, path_len, pat, plen, case_sens, false, path_pos, &path_cnt);
        if (s > INT32_MIN / 4) {
            bool has_slash = (memchr(pat, '/', plen) != NULL);
            bool tight_span = true;
            if (!has_slash && path_cnt >= 2u) {
                uint16_t span = path_pos[path_cnt - 1u] - path_pos[0];
                if (span > (uint16_t)(plen * 3u + 6u)) {
                    tight_span = false;
                }
            }
            if (tight_span) {
                if (out_score) *out_score += s;
                return true;
            }
        }
    }
    return false;
}

typedef struct {
    VeloFuzzyMatch match;
    uint64_t       sort_u64;
    int64_t        sort_i64;
    int32_t        depth;
} VeloPipeItem;

typedef struct {
    VeloPipeItem *items;
    size_t        count;
    size_t        cap;
} VeloPipeVec;

static bool velo_pipe_vec_push(VeloPipeVec *v, const VeloPipeItem *item) {
    if (v->count == v->cap) {
        size_t ncap = v->cap ? v->cap * 2u : 128u;
        VeloPipeItem *g = (VeloPipeItem *)realloc(v->items, ncap * sizeof(VeloPipeItem));
        if (!g) return false;
        v->items = g;
        v->cap = ncap;
    }
    v->items[v->count++] = *item;
    return true;
}

typedef struct {
    const VeloArena *arena;
    VeloPipeSortKey  key;
    bool             ascending;
} VeloPipeSortCtx;

static int velo_pipe_cmp(void *ctx_ptr, const void *a_ptr, const void *b_ptr) {
    const VeloPipeSortCtx *ctx = (const VeloPipeSortCtx *)ctx_ptr;
    const VeloPipeItem *a = (const VeloPipeItem *)a_ptr;
    const VeloPipeItem *b = (const VeloPipeItem *)b_ptr;
    int cmp = 0;

    switch (ctx->key) {
        case VELO_PIPE_SORT_SCORE:
            if (a->match.score != b->match.score) {
                cmp = (a->match.score < b->match.score) ? -1 : 1;
            } else {
                cmp = (a->depth > b->depth) ? -1 : (a->depth < b->depth ? 1 : 0);
            }
            break;
        case VELO_PIPE_SORT_SIZE:
            cmp = (a->sort_u64 < b->sort_u64) ? -1 : (a->sort_u64 > b->sort_u64 ? 1 : 0);
            break;
        case VELO_PIPE_SORT_MTIME:
            cmp = (a->sort_i64 < b->sort_i64) ? -1 : (a->sort_i64 > b->sort_i64 ? 1 : 0);
            break;
        case VELO_PIPE_SORT_DEPTH:
            cmp = (a->depth < b->depth) ? -1 : (a->depth > b->depth ? 1 : 0);
            break;
        case VELO_PIPE_SORT_NAME: {
            const char *na = ctx->arena->name_slab.base + ctx->arena->name_offset[a->match.node_id];
            const char *nb = ctx->arena->name_slab.base + ctx->arena->name_offset[b->match.node_id];
            cmp = velo_pipe_strcasecmp(na, nb);
            break;
        }
    }
    if (cmp == 0) {
        cmp = (a->match.node_id < b->match.node_id) ? -1 : (a->match.node_id > b->match.node_id ? 1 : 0);
    }
    return ctx->ascending ? cmp : -cmp;
}

int velo_pipe_eval_arena(
    const VeloArena *arena,
    const VeloPipeFilterSpec *spec,
    VeloPipeResults *out_results
) {
    if (!out_results) return -EINVAL;
    memset(out_results, 0, sizeof(*out_results));
    out_results->regex_error_index = -1;
    if (!arena || !spec) return -EINVAL;

    uint64_t t_start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);

    /* Validate all regex filters upfront before acquiring rwlock */
    int base_reg_flags = REG_EXTENDED;
#ifdef REG_ENHANCED
    base_reg_flags |= REG_ENHANCED;
#endif
    bool has_name_or_path_regex = false;
    bool has_path_regex = false;
    for (size_t r = 0u; r < spec->regex_count; r++) {
        const VeloRegexFilter *rf = &spec->regex_filters[r];
        if (!rf->pattern || rf->pattern[0] == '\0') {
            out_results->regex_error_index = (int)r;
            return -EINVAL;
        }
        regex_t tmp;
        int fl = base_reg_flags | (rf->case_sensitive ? 0 : REG_ICASE);
        if (regcomp(&tmp, rf->pattern, fl) != 0) {
            out_results->regex_error_index = (int)r;
            return -EINVAL;
        }
        regfree(&tmp);
        if (rf->target == VELO_REGEX_TARGET_NAME) has_name_or_path_regex = true;
        if (rf->target == VELO_REGEX_TARGET_PATH) {
            has_name_or_path_regex = true;
            has_path_regex = true;
        }
    }

    /* Parse optional fuzzy query atoms */
    VeloParsedQuery parsed_q;
    memset(&parsed_q, 0, sizeof(parsed_q));
    bool has_fuzzy_atoms = false;
    uint64_t query_bloom_mask = 0ULL;
    if (spec->fuzzy_query && spec->fuzzy_query[0] != '\0') {
        if (velo_query_parse(spec->fuzzy_query, &parsed_q) == 0 && parsed_q.atom_count > 0u) {
            has_fuzzy_atoms = true;
            for (size_t a = 0u; a < parsed_q.atom_count; a++) {
                if (!parsed_q.atoms[a].negated) {
                    query_bloom_mask |= parsed_q.atoms[a].bloom64;
                }
            }
        }
    }

    pthread_rwlock_rdlock(&((VeloArena *)arena)->rwlock);

    uint32_t total_nodes = arena->count;
    out_results->nodes_scanned = total_nodes;

    if (total_nodes == 0u || (spec->cancel_flag && *spec->cancel_flag != 0)) {
        out_results->cancelled = (spec->cancel_flag && *spec->cancel_flag != 0);
        pthread_rwlock_unlock(&((VeloArena *)arena)->rwlock);
        velo_query_free(&parsed_q);
        uint64_t t_end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        out_results->elapsed_ms = (double)(t_end - t_start) / 1e6;
        return 0;
    }

    /* Precompute O(1) extension acceptance table over arena->ext_names[0..ext_count-1]:
     * 0 = reject, 1 = accept, 2 = extensionless (needs name/content text probe if requested) */
    bool need_ext_table =
        (spec->semantic_type != VELO_SEMANTIC_ANY) ||
        (spec->ext_count > 0u) ||
        (spec->excluded_ext_count > 0u);
    for (size_t r = 0u; r < spec->regex_count; r++) {
        if (spec->regex_filters[r].target == VELO_REGEX_TARGET_EXT) {
            need_ext_table = true;
            break;
        }
    }

    uint16_t ext_cnt = arena->ext_count;
    uint8_t *ext_table = NULL;
    if (need_ext_table) {
        size_t tcap = (ext_cnt > 0u) ? (size_t)ext_cnt : 1u;
        ext_table = (uint8_t *)malloc(tcap);
        if (!ext_table) {
            pthread_rwlock_unlock(&((VeloArena *)arena)->rwlock);
            velo_query_free(&parsed_q);
            return -ENOMEM;
        }

        /* Compile any VELO_REGEX_TARGET_EXT regexes once */
        regex_t *ext_res = NULL;
        size_t ext_re_count = 0u;
        bool *ext_re_neg = NULL;
        for (size_t r = 0u; r < spec->regex_count; r++) {
            if (spec->regex_filters[r].target == VELO_REGEX_TARGET_EXT) ext_re_count++;
        }
        if (ext_re_count > 0u) {
            ext_res = (regex_t *)calloc(ext_re_count, sizeof(regex_t));
            ext_re_neg = (bool *)calloc(ext_re_count, sizeof(bool));
            size_t k = 0u;
            for (size_t r = 0u; r < spec->regex_count; r++) {
                if (spec->regex_filters[r].target == VELO_REGEX_TARGET_EXT) {
                    int fl = base_reg_flags | (spec->regex_filters[r].case_sensitive ? 0 : REG_ICASE);
                    regcomp(&ext_res[k], spec->regex_filters[r].pattern, fl);
                    ext_re_neg[k] = spec->regex_filters[r].negated;
                    k++;
                }
            }
        }

        for (size_t ei = 0u; ei < tcap; ei++) {
            const char *ename = (ei < ext_cnt && arena->ext_names && arena->ext_names[ei])
                ? arena->ext_names[ei] : "";
            if (ename[0] == '.') ename++;
            bool is_empty_ext = (ename[0] == '\0');
            bool ok = true;
            bool defer_probe = false;

            if (spec->ext_count > 0u) {
                bool matched = false;
                if (!is_empty_ext) {
                    for (size_t j = 0u; j < spec->ext_count; j++) {
                        const char *want = spec->extensions[j];
                        if (want && want[0] == '.') want++;
                        if (want && velo_pipe_strcasecmp(ename, want) == 0) {
                            matched = true;
                            break;
                        }
                    }
                }
                if (!matched) ok = false;
            }

            if (ok && spec->excluded_ext_count > 0u && !is_empty_ext) {
                for (size_t j = 0u; j < spec->excluded_ext_count; j++) {
                    const char *ex = spec->excluded_extensions[j];
                    if (ex && ex[0] == '.') ex++;
                    if (ex && velo_pipe_strcasecmp(ename, ex) == 0) {
                        ok = false;
                        break;
                    }
                }
            }

            if (ok && ext_re_count > 0u) {
                for (size_t k = 0u; k < ext_re_count; k++) {
                    bool hit = (regexec(&ext_res[k], ename, 0, NULL, 0) == 0);
                    if (ext_re_neg[k] ? hit : !hit) {
                        ok = false;
                        break;
                    }
                }
            }

            if (ok && spec->semantic_type != VELO_SEMANTIC_ANY) {
                if (is_empty_ext &&
                    (spec->semantic_type == VELO_SEMANTIC_TEXT ||
                     spec->semantic_type == VELO_SEMANTIC_BINARY ||
                     spec->semantic_type == VELO_SEMANTIC_EXECUTABLE)) {
                    defer_probe = true;
                } else {
                    bool sem_hit = velo_ext_matches_semantic(ename, spec->semantic_type);
                    if (spec->semantic_negated ? sem_hit : !sem_hit) {
                        ok = false;
                    }
                }
            }

            ext_table[ei] = ok ? (defer_probe ? 2u : 1u) : 0u;
        }

        if (ext_res) {
            for (size_t k = 0u; k < ext_re_count; k++) regfree(&ext_res[k]);
            free(ext_res);
            free(ext_re_neg);
        }
    }

    size_t n_workers = (total_nodes >= 16384u) ? 8u : ((total_nodes >= 2048u) ? 4u : 1u);
    VeloPipeVec *worker_vecs = (VeloPipeVec *)calloc(n_workers, sizeof(VeloPipeVec));
    size_t *worker_matched_total = (size_t *)calloc(n_workers, sizeof(size_t));
    atomic_bool any_cancelled = false;
    if (!worker_vecs || !worker_matched_total) {
        free(worker_vecs);
        free(worker_matched_total);
        free(ext_table);
        pthread_rwlock_unlock(&((VeloArena *)arena)->rwlock);
        velo_query_free(&parsed_q);
        return -ENOMEM;
    }

    const VeloParsedQuery *pq_ptr = has_fuzzy_atoms ? &parsed_q : NULL;
    const uint8_t *ext_tbl_ptr = ext_table;
    bool need_depth = (spec->scope_parent_id != VELO_NODE_INVALID) ||
                      (spec->min_depth >= 0) ||
                      (spec->max_depth >= 0) ||
                      (spec->sort_key == VELO_PIPE_SORT_DEPTH) ||
                      (spec->sort_key == VELO_PIPE_SORT_SCORE);
    size_t per_worker_keep = (spec->max_results > 0u) ? spec->max_results : 100000u;
    if (per_worker_keep < 256u) per_worker_keep = 256u;
    if (per_worker_keep > 100000u) per_worker_keep = 100000u;
    size_t per_worker_trim_trigger = per_worker_keep * 2u;
    atomic_bool *cancel_out_ptr = &any_cancelled;

    dispatch_apply(n_workers, DISPATCH_APPLY_AUTO, ^(size_t w) {
        uint32_t chunk = (total_nodes + (uint32_t)n_workers - 1u) / (uint32_t)n_workers;
        uint32_t start = (uint32_t)w * chunk;
        uint32_t end = start + chunk;
        if (start >= total_nodes) return;
        if (end > total_nodes) end = total_nodes;

        /* Compile per-worker NAME/PATH regexes (lock-free thread-local regexec) */
        regex_t *local_res = NULL;
        size_t *local_re_indices = NULL;
        size_t local_re_count = 0u;
        if (has_name_or_path_regex) {
            local_res = (regex_t *)calloc(spec->regex_count, sizeof(regex_t));
            local_re_indices = (size_t *)calloc(spec->regex_count, sizeof(size_t));
            if (local_res && local_re_indices) {
                for (size_t r = 0u; r < spec->regex_count; r++) {
                    if (spec->regex_filters[r].target == VELO_REGEX_TARGET_NAME ||
                        spec->regex_filters[r].target == VELO_REGEX_TARGET_PATH) {
                        int fl = base_reg_flags | (spec->regex_filters[r].case_sensitive ? 0 : REG_ICASE);
                        if (regcomp(&local_res[local_re_count], spec->regex_filters[r].pattern, fl) == 0) {
                            local_re_indices[local_re_count++] = r;
                        }
                    }
                }
            }
        }

        const uint64_t *path_blooms = arena->path_bloom64;
        const uint32_t *flags = arena->flags;
        const uint64_t *logical_col = arena->logical_bytes;
        const int64_t *mtime_col = arena->mtime_sec;
        const uint32_t *birth_col = arena->birthtime_sec;
        const uint16_t *ext_col = arena->ext_id;

        VeloNodeID depth_cached_pid = VELO_NODE_INVALID;
        int32_t depth_cached_val = -1;
        VeloNodeID path_cached_pid = VELO_NODE_INVALID;
        char path_cached_dir[2048];
        size_t path_cached_len = 0u;

        uint64x2_t qmask = vdupq_n_u64(query_bloom_mask);

        for (uint32_t id = start; id < end; ) {
            if ((id & 1023u) == 0u && spec->cancel_flag && *spec->cancel_flag != 0) {
                atomic_store_explicit(cancel_out_ptr, true, memory_order_relaxed);
                break;
            }

            /* Fast NEON 8-wide 64-bit bloom skip when a fuzzy query mask is active */
            if (query_bloom_mask != 0ULL && id + 8u <= end) {
                uint64x2_t b0 = vld1q_u64(path_blooms + id);
                uint64x2_t b1 = vld1q_u64(path_blooms + id + 2);
                uint64x2_t b2 = vld1q_u64(path_blooms + id + 4);
                uint64x2_t b3 = vld1q_u64(path_blooms + id + 6);
                uint64x2_t m0 = vceqq_u64(vandq_u64(b0, qmask), qmask);
                uint64x2_t m1 = vceqq_u64(vandq_u64(b1, qmask), qmask);
                uint64x2_t m2 = vceqq_u64(vandq_u64(b2, qmask), qmask);
                uint64x2_t m3 = vceqq_u64(vandq_u64(b3, qmask), qmask);
                uint64x2_t any = vorrq_u64(vorrq_u64(m0, m1), vorrq_u64(m2, m3));
                if (vmaxvq_u32(vreinterpretq_u32_u64(any)) == 0u) {
                    id += 8u;
                    continue;
                }
            }

            uint32_t fl = flags[id];
            if ((fl & VELO_FLAG_TOMBSTONE) != 0u) { id++; continue; }
            if (query_bloom_mask != 0ULL && (path_blooms[id] & query_bloom_mask) != query_bloom_mask) {
                id++;
                continue;
            }
            if (spec->exclude_scope_root &&
                ((spec->scope_parent_id != VELO_NODE_INVALID && id == spec->scope_parent_id) ||
                 (spec->scope_parent_id == VELO_NODE_INVALID && arena->parent_id[id] == VELO_NODE_INVALID))) {
                id++;
                continue;
            }

            /* 1. Structural type filter (O(1) bitmask) */
            if (spec->type_filter != VELO_FILTER_TYPE_ANY) {
                bool tmatch = false;
                switch (spec->type_filter) {
                    case VELO_FILTER_TYPE_DIR:     tmatch = (fl & VELO_FLAG_DIR) != 0u; break;
                    case VELO_FILTER_TYPE_FILE:    tmatch = (fl & VELO_FLAG_FILE) != 0u; break;
                    case VELO_FILTER_TYPE_SYMLINK: tmatch = (fl & VELO_FLAG_SYMLINK) != 0u; break;
                    case VELO_FILTER_TYPE_APP:     tmatch = (fl & VELO_FLAG_APP_BUNDLE) != 0u; break;
                    default: tmatch = true; break;
                }
                if (spec->type_negated ? tmatch : !tmatch) { id++; continue; }
            }

            /* Semantic types only match regular files (unless negated or executable .app) */
            if (spec->semantic_type != VELO_SEMANTIC_ANY && !spec->semantic_negated &&
                spec->semantic_type != VELO_SEMANTIC_EXECUTABLE) {
                if ((fl & VELO_FLAG_FILE) == 0u) { id++; continue; }
            }

            /* 2. Flags filters (hidden / dataless / executable / git) */
            if (spec->hidden_filter == 0 && (fl & VELO_FLAG_HIDDEN) != 0u) { id++; continue; }
            if (spec->hidden_filter == 1 && (fl & VELO_FLAG_HIDDEN) == 0u) { id++; continue; }
            if (spec->dataless_filter == 0 && (fl & VELO_FLAG_DATALESS) != 0u) { id++; continue; }
            if (spec->dataless_filter == 1 && (fl & VELO_FLAG_DATALESS) == 0u) { id++; continue; }
            if (spec->executable_filter == 0 && (fl & VELO_FLAG_EXECUTABLE) != 0u) { id++; continue; }
            if (spec->executable_filter == 1 && (fl & VELO_FLAG_EXECUTABLE) == 0u) { id++; continue; }
            if (spec->git_filter >= 0 && arena->git_status[id] != (uint8_t)spec->git_filter) { id++; continue; }
            if (spec->git_filter == -2) {
                uint8_t gs = arena->git_status[id];
                if (gs != VELO_GIT_MODIFIED && gs != VELO_GIT_STAGED &&
                    gs != VELO_GIT_UNTRACKED && gs != VELO_GIT_CONFLICTED) { id++; continue; }
            }

            /* 3. Size & timestamp ranges (O(1) contiguous columns) */
            uint64_t lbytes = logical_col[id];
            if (spec->min_size >= 0) {
                if (spec->min_size_exclusive ? ((int64_t)lbytes <= spec->min_size) : ((int64_t)lbytes < spec->min_size)) {
                    id++;
                    continue;
                }
            }
            if (spec->max_size >= 0) {
                if (spec->max_size_exclusive ? ((int64_t)lbytes >= spec->max_size) : ((int64_t)lbytes > spec->max_size)) {
                    id++;
                    continue;
                }
            }
            int64_t mtime = mtime_col[id];
            if (spec->mtime_after_sec >= 0 && mtime < spec->mtime_after_sec) { id++; continue; }
            if (spec->mtime_before_sec >= 0 && mtime > spec->mtime_before_sec) { id++; continue; }
            int64_t btime = (int64_t)birth_col[id];
            if (spec->birthtime_after_sec >= 0 && btime < spec->birthtime_after_sec) { id++; continue; }
            if (spec->birthtime_before_sec >= 0 && btime > spec->birthtime_before_sec) { id++; continue; }

            /* 4. O(1) extension / semantic type table check */
            uint8_t ext_status = 1u;
            if (ext_tbl_ptr) {
                uint16_t eid = ext_col[id];
                ext_status = (eid < ext_cnt) ? ext_tbl_ptr[eid] : ext_tbl_ptr[0];
                if (ext_status == 0u) { id++; continue; }
            }

            /* 5. Subtree scope & relative depth */
            int32_t rel_depth = 0;
            if (need_depth) {
                rel_depth = velo_pipe_relative_depth_unlocked(
                    arena, id, spec->scope_parent_id, &depth_cached_pid, &depth_cached_val);
                if (rel_depth < 0) { id++; continue; }
                if (spec->min_depth >= 0 && rel_depth < spec->min_depth) { id++; continue; }
                if (spec->max_depth >= 0 && rel_depth > spec->max_depth) { id++; continue; }
            }

            /* 6. Materialize basename & (only if needed) cached full path */
            const char *raw_name = arena->name_slab.base + arena->name_offset[id];
            uint16_t raw_len = arena->name_len[id];
            char name_buf[1024];
            size_t ncopy = (raw_len < sizeof(name_buf) - 1u) ? raw_len : (sizeof(name_buf) - 1u);
            memcpy(name_buf, raw_name, ncopy);
            name_buf[ncopy] = '\0';

            char full_path[2304];
            size_t full_len = 0u;
            bool path_built = false;

            if (has_path_regex || pq_ptr != NULL || ext_status == 2u) {
                VeloNodeID pid = arena->parent_id[id];
                if (pid == VELO_NODE_INVALID || pid >= total_nodes) {
                    full_len = (ncopy < sizeof(full_path) - 1u) ? ncopy : (sizeof(full_path) - 1u);
                    memcpy(full_path, name_buf, full_len);
                    full_path[full_len] = '\0';
                } else {
                    if (pid != path_cached_pid) {
                        path_cached_len = velo_pipe_build_path_unlocked(
                            arena, pid, path_cached_dir, sizeof(path_cached_dir));
                        path_cached_pid = pid;
                    }
                    full_len = path_cached_len;
                    if (full_len > 0u) {
                        memcpy(full_path, path_cached_dir, full_len);
                        if (full_path[full_len - 1u] != '/' && name_buf[0] != '/' &&
                            full_len + 1u < sizeof(full_path)) {
                            full_path[full_len++] = '/';
                        }
                    }
                    size_t avail = sizeof(full_path) - 1u - full_len;
                    size_t c = (ncopy < avail) ? ncopy : avail;
                    if (c > 0u) {
                        memcpy(full_path + full_len, name_buf, c);
                        full_len += c;
                    }
                    full_path[full_len] = '\0';
                }
                path_built = true;
            }

            /* 7. Compiled regex filters on NAME and PATH */
            bool regex_ok = true;
            for (size_t k = 0u; k < local_re_count; k++) {
                const VeloRegexFilter *rf = &spec->regex_filters[local_re_indices[k]];
                const char *target_str = (rf->target == VELO_REGEX_TARGET_PATH) ? full_path : name_buf;
                bool hit = (regexec(&local_res[k], target_str, 0, NULL, 0) == 0);
                if (rf->negated ? hit : !hit) {
                    regex_ok = false;
                    break;
                }
            }
            if (!regex_ok) { id++; continue; }

            /* 8. Fuzzy / fzf-style atoms & scoring (with NFC-folded Unicode parity) */
            int32_t score = 0;
            uint16_t match_pos[VELO_MAX_MATCH_POSITIONS];
            uint16_t match_cnt = 0u;
            if (pq_ptr != NULL) {
                bool atoms_ok = true;
                bool cs = pq_ptr->smart_case_sensitive;
                const char *match_name = name_buf;
                size_t match_name_len = ncopy;
                if (!cs && !velo_is_ascii_only(name_buf, ncopy) &&
                    arena->folded_slab.base && arena->folded_len) {
                    match_name = arena->folded_slab.base + arena->folded_offset[id];
                    match_name_len = arena->folded_len[id];
                }
                char fold_path_buf[2304];
                const char *match_path = path_built ? full_path : NULL;
                size_t match_path_len = full_len;
                if (!cs && path_built && !velo_is_ascii_only(full_path, full_len)) {
                    match_path_len = velo_fold_nfc_utf8(full_path, full_len, fold_path_buf, sizeof(fold_path_buf));
                    match_path = fold_path_buf;
                }
                for (size_t a = 0u; a < pq_ptr->atom_count; a++) {
                    const VeloQueryAtom *at = &pq_ptr->atoms[a];
                    bool hit = velo_pipe_match_atom(
                        match_name, match_name_len,
                        match_path, match_path_len,
                        at, cs,
                        at->negated ? NULL : &score,
                        at->negated ? NULL : match_pos,
                        at->negated ? NULL : &match_cnt
                    );
                    if (at->negated ? hit : !hit) {
                        atoms_ok = false;
                        break;
                    }
                }
                if (!atoms_ok) { id++; continue; }
                /* Add bounded frecency bonus & slight shallower-depth preference */
                score += (int32_t)(arena->frecency[id] * 4.0f) - (rel_depth * 2);
            } else {
                /* Non-fuzzy pipe query: favor shallower depth and higher frecency */
                score = 1000 - (rel_depth * 8) + (int32_t)(arena->frecency[id] * 4.0f);
            }

            /* 9. Deferred extensionless semantic check (runs LAST — cost-based pushdown!) */
            if (ext_status == 2u) {
                bool sem_hit = false;
                if (spec->semantic_type == VELO_SEMANTIC_EXECUTABLE) {
                    sem_hit = (fl & VELO_FLAG_EXECUTABLE) != 0u;
                } else if (spec->semantic_type == VELO_SEMANTIC_TEXT) {
                    if (velo_known_extensionless_text_name(name_buf, raw_len)) {
                        sem_hit = true;
                    } else if (spec->probe_extensionless_text && (fl & VELO_FLAG_FILE) && !(fl & VELO_FLAG_DATALESS)) {
                        sem_hit = velo_file_is_text_probe(full_path);
                    }
                } else if (spec->semantic_type == VELO_SEMANTIC_BINARY) {
                    if (velo_known_extensionless_text_name(name_buf, raw_len)) {
                        sem_hit = false;
                    } else if ((fl & VELO_FLAG_EXECUTABLE) != 0u) {
                        sem_hit = true;
                    } else if (spec->probe_extensionless_text && (fl & VELO_FLAG_FILE) && !(fl & VELO_FLAG_DATALESS)) {
                        sem_hit = !velo_file_is_text_probe(full_path);
                    }
                }
                if (spec->semantic_negated ? sem_hit : !sem_hit) {
                    id++;
                    continue;
                }
            }

            worker_matched_total[w]++;
            VeloPipeItem item;
            memset(&item, 0, sizeof(item));
            item.match.node_id = id;
            item.match.score = score;
            item.match.match_count = match_cnt;
            if (match_cnt > 0u) {
                memcpy(item.match.match_positions, match_pos, match_cnt * sizeof(uint16_t));
            }
            item.sort_u64 = lbytes;
            item.sort_i64 = mtime;
            item.depth = rel_depth;
            velo_pipe_vec_push(&worker_vecs[w], &item);
            if (worker_vecs[w].count >= per_worker_trim_trigger) {
                VeloPipeSortCtx wctx = {
                    .arena = arena,
                    .key = spec->sort_key,
                    .ascending = spec->sort_ascending
                };
                qsort_r(worker_vecs[w].items, worker_vecs[w].count, sizeof(VeloPipeItem), &wctx, velo_pipe_cmp);
                worker_vecs[w].count = per_worker_keep;
            }
            id++;
        }

        if (local_res) {
            for (size_t k = 0u; k < local_re_count; k++) regfree(&local_res[k]);
            free(local_res);
        }
        free(local_re_indices);
    });

    size_t merged_count = 0u;
    size_t total_matched = 0u;
    for (size_t w = 0u; w < n_workers; w++) {
        merged_count += worker_vecs[w].count;
        total_matched += worker_matched_total[w];
    }

    if (merged_count > 0u) {
        VeloPipeItem *all = (VeloPipeItem *)malloc(merged_count * sizeof(VeloPipeItem));
        if (all) {
            size_t pos = 0u;
            for (size_t w = 0u; w < n_workers; w++) {
                if (worker_vecs[w].count > 0u) {
                    memcpy(all + pos, worker_vecs[w].items, worker_vecs[w].count * sizeof(VeloPipeItem));
                    pos += worker_vecs[w].count;
                }
            }

            VeloPipeSortCtx sctx = {
                .arena = arena,
                .key = spec->sort_key,
                .ascending = spec->sort_ascending
            };
            qsort_r(all, merged_count, sizeof(VeloPipeItem), &sctx, velo_pipe_cmp);

            size_t keep = merged_count;
            if (spec->max_results > 0u && keep > spec->max_results) {
                keep = spec->max_results;
            }
            out_results->matches = (VeloFuzzyMatch *)malloc(keep * sizeof(VeloFuzzyMatch));
            if (out_results->matches) {
                for (size_t i = 0u; i < keep; i++) {
                    out_results->matches[i] = all[i].match;
                }
                out_results->count = keep;
            }
            free(all);
        }
    }

    out_results->total_matched = total_matched;
    out_results->cancelled = atomic_load(&any_cancelled);

    for (size_t w = 0u; w < n_workers; w++) {
        free(worker_vecs[w].items);
    }
    free(worker_vecs);
    free(worker_matched_total);
    free(ext_table);

    pthread_rwlock_unlock(&((VeloArena *)arena)->rwlock);
    velo_query_free(&parsed_q);

    uint64_t t_end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    out_results->elapsed_ms = (double)(t_end - t_start) / 1e6;
    return 0;
}

void velo_pipe_results_free(VeloPipeResults *results) {
    if (!results) return;
    free(results->matches);
    memset(results, 0, sizeof(*results));
}
