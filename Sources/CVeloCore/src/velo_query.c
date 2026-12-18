#include "../include/velocore_abi.h"
#include "velo_internal.h"

#include <ctype.h>
#include <errno.h>
#include <limits.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

static int velo_strncasecmp_ascii(const char *a, const char *b, size_t n) {
    for (size_t i = 0; i < n; i++) {
        unsigned char ca = (unsigned char)velo_ascii_lower(a[i]);
        unsigned char cb = (unsigned char)velo_ascii_lower(b[i]);
        if (ca != cb) return (int)ca - (int)cb;
        if (ca == '\0') return 0;
    }
    return 0;
}

static int velo_strcasecmp_ascii(const char *a, const char *b) {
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

static char *velo_strdup_n(const char *s, size_t len) {
    char *out = (char *)malloc(len + 1);
    if (!out) return NULL;
    if (len > 0) memcpy(out, s, len);
    out[len] = '\0';
    return out;
}

static bool velo_add_extension(VeloParsedQuery *q, const char *ext, size_t len) {
    if (len > 0 && ext[0] == '.') {
        ext++;
        len--;
    }
    if (len == 0) return true;

    char *lower = (char *)malloc(len + 1);
    if (!lower) return false;
    for (size_t i = 0; i < len; i++) {
        lower[i] = velo_ascii_lower(ext[i]);
    }
    lower[len] = '\0';

    for (size_t i = 0; i < q->ext_count; i++) {
        if (strcmp(q->extensions[i], lower) == 0) {
            free(lower);
            return true;
        }
    }

    char **grown = (char **)realloc(q->extensions, (q->ext_count + 1) * sizeof(char *));
    if (!grown) {
        free(lower);
        return false;
    }
    q->extensions = grown;
    q->extensions[q->ext_count++] = lower;
    return true;
}

static bool velo_parse_size_filter(const char *val, VeloParsedQuery *q) {
    if (!val || *val == '\0') return false;

    const char *p = val;
    char op = '\0';
    bool inclusive = false;

    if (p[0] == '>' && p[1] == '=') {
        op = '>';
        inclusive = true;
        p += 2;
    } else if (p[0] == '<' && p[1] == '=') {
        op = '<';
        inclusive = true;
        p += 2;
    } else if (p[0] == '>' || p[0] == '<' || p[0] == '=') {
        op = p[0];
        inclusive = (op == '=');
        p += 1;
    } else {
        op = '=';
        inclusive = true;
    }

    if (*p == '\0' || (!isdigit((unsigned char)*p) && *p != '.')) {
        return false;
    }

    char *endptr = NULL;
    double num = strtod(p, &endptr);
    if (endptr == p || !isfinite(num) || num < 0.0) {
        return false;
    }

    while (*endptr == ' ') endptr++;

    double mult = 1.0;
    if (*endptr == '\0' || velo_strcasecmp_ascii(endptr, "b") == 0) {
        mult = 1.0;
    } else if (velo_strcasecmp_ascii(endptr, "k") == 0 ||
               velo_strcasecmp_ascii(endptr, "ki") == 0 ||
               velo_strcasecmp_ascii(endptr, "kib") == 0) {
        mult = 1024.0;
    } else if (velo_strcasecmp_ascii(endptr, "kb") == 0) {
        mult = 1000.0;
    } else if (velo_strcasecmp_ascii(endptr, "m") == 0 ||
               velo_strcasecmp_ascii(endptr, "mi") == 0 ||
               velo_strcasecmp_ascii(endptr, "mib") == 0) {
        mult = 1024.0 * 1024.0;
    } else if (velo_strcasecmp_ascii(endptr, "mb") == 0) {
        mult = 1000.0 * 1000.0;
    } else if (velo_strcasecmp_ascii(endptr, "g") == 0 ||
               velo_strcasecmp_ascii(endptr, "gi") == 0 ||
               velo_strcasecmp_ascii(endptr, "gib") == 0) {
        mult = 1024.0 * 1024.0 * 1024.0;
    } else if (velo_strcasecmp_ascii(endptr, "gb") == 0) {
        mult = 1000.0 * 1000.0 * 1000.0;
    } else if (velo_strcasecmp_ascii(endptr, "t") == 0 ||
               velo_strcasecmp_ascii(endptr, "ti") == 0 ||
               velo_strcasecmp_ascii(endptr, "tib") == 0) {
        mult = 1024.0 * 1024.0 * 1024.0 * 1024.0;
    } else if (velo_strcasecmp_ascii(endptr, "tb") == 0) {
        mult = 1000.0 * 1000.0 * 1000.0 * 1000.0;
    } else {
        return false;
    }

    double scaled = num * mult;
    if (scaled > (double)INT64_MAX) scaled = (double)INT64_MAX;
    int64_t bytes = (int64_t)llround(scaled);

    if (op == '>') {
        if (!inclusive && bytes == 0) bytes = 1;
        q->min_size = bytes;
    } else if (op == '<') {
        if (!inclusive && bytes > 0) {
            /* Keep exact threshold if round unit, or inclusive check in search */
        }
        q->max_size = bytes;
    } else {
        q->min_size = bytes;
        q->max_size = bytes;
    }
    return true;
}

static bool velo_parse_modified_filter(const char *val, VeloParsedQuery *q) {
    if (!val || *val == '\0') return false;

    const char *p = val;
    char op = '<';
    if (p[0] == '>' && p[1] == '=') {
        op = '>';
        p += 2;
    } else if (p[0] == '<' && p[1] == '=') {
        op = '<';
        p += 2;
    } else if (p[0] == '>' || p[0] == '<') {
        op = p[0];
        p += 1;
    }

    if (*p == '\0' || (!isdigit((unsigned char)*p) && *p != '.')) {
        return false;
    }

    char *endptr = NULL;
    double num = strtod(p, &endptr);
    if (endptr == p || !isfinite(num) || num < 0.0) {
        return false;
    }

    while (*endptr == ' ') endptr++;

    int64_t target_sec = 0;
    if (*endptr == '\0' && num >= 1000000000.0) {
        target_sec = (int64_t)num;
    } else {
        double mult = 86400.0;
        if (*endptr == '\0' || velo_strcasecmp_ascii(endptr, "s") == 0 ||
            velo_strcasecmp_ascii(endptr, "sec") == 0 ||
            velo_strcasecmp_ascii(endptr, "secs") == 0) {
            mult = (*endptr == '\0') ? 86400.0 : 1.0;
        } else if (velo_strcasecmp_ascii(endptr, "m") == 0 ||
                   velo_strcasecmp_ascii(endptr, "min") == 0 ||
                   velo_strcasecmp_ascii(endptr, "mins") == 0) {
            mult = 60.0;
        } else if (velo_strcasecmp_ascii(endptr, "h") == 0 ||
                   velo_strcasecmp_ascii(endptr, "hr") == 0 ||
                   velo_strcasecmp_ascii(endptr, "hrs") == 0 ||
                   velo_strcasecmp_ascii(endptr, "hour") == 0 ||
                   velo_strcasecmp_ascii(endptr, "hours") == 0) {
            mult = 3600.0;
        } else if (velo_strcasecmp_ascii(endptr, "d") == 0 ||
                   velo_strcasecmp_ascii(endptr, "day") == 0 ||
                   velo_strcasecmp_ascii(endptr, "days") == 0) {
            mult = 86400.0;
        } else if (velo_strcasecmp_ascii(endptr, "w") == 0 ||
                   velo_strcasecmp_ascii(endptr, "wk") == 0 ||
                   velo_strcasecmp_ascii(endptr, "week") == 0 ||
                   velo_strcasecmp_ascii(endptr, "weeks") == 0) {
            mult = 604800.0;
        } else if (velo_strcasecmp_ascii(endptr, "y") == 0 ||
                   velo_strcasecmp_ascii(endptr, "yr") == 0 ||
                   velo_strcasecmp_ascii(endptr, "year") == 0 ||
                   velo_strcasecmp_ascii(endptr, "years") == 0) {
            mult = 31536000.0;
        } else {
            return false;
        }

        int64_t now_sec = (int64_t)time(NULL);
        double delta_d = num * mult;
        int64_t delta = (delta_d > (double)now_sec) ? now_sec : (int64_t)llround(delta_d);
        target_sec = now_sec - delta;
        if (target_sec < 0) target_sec = 0;
    }

    if (op == '<') {
        q->modified_after_sec = target_sec;
    } else {
        q->modified_before_sec = target_sec;
    }
    return true;
}

static bool velo_try_parse_filter(const char *tok, VeloParsedQuery *q) {
    const char *colon = strchr(tok, ':');
    if (!colon || colon == tok || colon[1] == '\0') {
        return false;
    }

    size_t key_len = (size_t)(colon - tok);
    const char *val = colon + 1;

    if (key_len == 2 && velo_strncasecmp_ascii(tok, "in", 2) == 0) {
        if (velo_strcasecmp_ascii(val, "here") == 0) {
            q->scope_here = true;
            return true;
        }
        if (velo_strcasecmp_ascii(val, "global") == 0) {
            q->scope_here = false;
            return true;
        }
        return false;
    }

    if (key_len == 4 && velo_strncasecmp_ascii(tok, "type", 4) == 0) {
        if (velo_strcasecmp_ascii(val, "dir") == 0 ||
            velo_strcasecmp_ascii(val, "directory") == 0 ||
            velo_strcasecmp_ascii(val, "folder") == 0) {
            q->type_filter = VELO_FILTER_TYPE_DIR;
            return true;
        }
        if (velo_strcasecmp_ascii(val, "file") == 0) {
            q->type_filter = VELO_FILTER_TYPE_FILE;
            return true;
        }
        if (velo_strcasecmp_ascii(val, "symlink") == 0 ||
            velo_strcasecmp_ascii(val, "link") == 0) {
            q->type_filter = VELO_FILTER_TYPE_SYMLINK;
            return true;
        }
        if (velo_strcasecmp_ascii(val, "app") == 0 ||
            velo_strcasecmp_ascii(val, "bundle") == 0) {
            q->type_filter = VELO_FILTER_TYPE_APP;
            return true;
        }
        if (velo_strcasecmp_ascii(val, "any") == 0) {
            q->type_filter = VELO_FILTER_TYPE_ANY;
            return true;
        }
        return false;
    }

    if (key_len == 3 && velo_strncasecmp_ascii(tok, "ext", 3) == 0) {
        const char *seg = val;
        while (*seg) {
            const char *comma = strchr(seg, ',');
            size_t seg_len = comma ? (size_t)(comma - seg) : strlen(seg);
            if (!velo_add_extension(q, seg, seg_len)) {
                return false;
            }
            if (!comma) break;
            seg = comma + 1;
        }
        return true;
    }

    if (key_len == 4 && velo_strncasecmp_ascii(tok, "size", 4) == 0) {
        return velo_parse_size_filter(val, q);
    }

    if ((key_len == 8 && velo_strncasecmp_ascii(tok, "modified", 8) == 0) ||
        (key_len == 5 && velo_strncasecmp_ascii(tok, "mtime", 5) == 0)) {
        return velo_parse_modified_filter(val, q);
    }

    if (key_len == 3 && velo_strncasecmp_ascii(tok, "git", 3) == 0) {
        if (velo_strcasecmp_ascii(val, "dirty") == 0) {
            q->git_filter = -2; /* internal sentinel for dirty (modified|staged|untracked|conflicted) */
            return true;
        }
        if (velo_strcasecmp_ascii(val, "none") == 0) {
            q->git_filter = (int8_t)VELO_GIT_NONE;
            return true;
        }
        if (velo_strcasecmp_ascii(val, "clean") == 0) {
            q->git_filter = (int8_t)VELO_GIT_CLEAN;
            return true;
        }
        if (velo_strcasecmp_ascii(val, "modified") == 0) {
            q->git_filter = (int8_t)VELO_GIT_MODIFIED;
            return true;
        }
        if (velo_strcasecmp_ascii(val, "staged") == 0) {
            q->git_filter = (int8_t)VELO_GIT_STAGED;
            return true;
        }
        if (velo_strcasecmp_ascii(val, "untracked") == 0) {
            q->git_filter = (int8_t)VELO_GIT_UNTRACKED;
            return true;
        }
        if (velo_strcasecmp_ascii(val, "ignored") == 0) {
            q->git_filter = (int8_t)VELO_GIT_IGNORED;
            return true;
        }
        if (velo_strcasecmp_ascii(val, "conflicted") == 0) {
            q->git_filter = (int8_t)VELO_GIT_CONFLICTED;
            return true;
        }
        if (velo_strcasecmp_ascii(val, "any") == 0) {
            q->git_filter = -1;
            return true;
        }
        return false;
    }

    if (key_len == 3 && velo_strncasecmp_ascii(tok, "tag", 3) == 0) {
        free(q->tag_filter);
        q->tag_filter = strdup(val);
        return q->tag_filter != NULL;
    }

    if (key_len == 8 && velo_strncasecmp_ascii(tok, "dataless", 8) == 0) {
        if (velo_strcasecmp_ascii(val, "false") == 0 ||
            strcmp(val, "0") == 0 ||
            velo_strcasecmp_ascii(val, "no") == 0) {
            q->dataless_filter = 0;
            return true;
        }
        if (velo_strcasecmp_ascii(val, "true") == 0 ||
            strcmp(val, "1") == 0 ||
            velo_strcasecmp_ascii(val, "yes") == 0) {
            q->dataless_filter = 1;
            return true;
        }
        if (velo_strcasecmp_ascii(val, "any") == 0) {
            q->dataless_filter = -1;
            return true;
        }
        return false;
    }

    if (key_len == 4 && velo_strncasecmp_ascii(tok, "typo", 4) == 0) {
        if (velo_strcasecmp_ascii(val, "true") == 0 ||
            strcmp(val, "1") == 0 ||
            velo_strcasecmp_ascii(val, "yes") == 0) {
            q->typo_tolerance = true;
            return true;
        }
        if (velo_strcasecmp_ascii(val, "false") == 0 ||
            strcmp(val, "0") == 0 ||
            velo_strcasecmp_ascii(val, "no") == 0) {
            q->typo_tolerance = false;
            return true;
        }
        return false;
    }

    return false;
}

static bool velo_add_atom(VeloParsedQuery *q, const char *tok, size_t tok_len) {
    if (tok_len == 0) return true;

    bool negated = false;
    if (tok_len > 1 && tok[0] == '!') {
        negated = true;
        tok++;
        tok_len--;
    }

    VeloAtomMode mode = VELO_ATOM_FUZZY;
    if (tok_len > 1 && tok[0] == '\'') {
        mode = VELO_ATOM_EXACT;
        tok++;
        tok_len--;
    } else if (tok_len > 1 && tok[0] == '^') {
        mode = VELO_ATOM_PREFIX;
        tok++;
        tok_len--;
    } else if (tok_len > 1 && tok[tok_len - 1] == '$') {
        mode = VELO_ATOM_SUFFIX;
        tok_len--;
    }

    if (tok_len == 0) return true;

    for (size_t i = 0; i < tok_len; i++) {
        if (tok[i] >= 'A' && tok[i] <= 'Z') {
            q->smart_case_sensitive = true;
            break;
        }
    }

    char *pat = velo_strdup_n(tok, tok_len);
    if (!pat) return false;

    size_t fold_cap = tok_len * 3 + 32;
    char *folded = (char *)malloc(fold_cap);
    if (!folded) {
        free(pat);
        return false;
    }
    size_t folded_len = velo_fold_nfc_utf8(pat, tok_len, folded, fold_cap);
    if (folded_len >= fold_cap) {
        fold_cap = folded_len + 1;
        char *grown_fold = (char *)realloc(folded, fold_cap);
        if (!grown_fold) {
            free(folded);
            free(pat);
            return false;
        }
        folded = grown_fold;
        folded_len = velo_fold_nfc_utf8(pat, tok_len, folded, fold_cap);
    }
    folded[folded_len] = '\0';

    uint64_t bloom = velo_bloom64(folded, folded_len);

    VeloQueryAtom *grown = (VeloQueryAtom *)realloc(
        q->atoms, (q->atom_count + 1) * sizeof(VeloQueryAtom));
    if (!grown) {
        free(folded);
        free(pat);
        return false;
    }
    q->atoms = grown;
    q->atoms[q->atom_count] = (VeloQueryAtom){
        .pattern = pat,
        .folded_pattern = folded,
        .bloom64 = bloom,
        .mode = mode,
        .negated = negated
    };
    q->atom_count++;
    return true;
}

static bool velo_append_content_pattern(VeloParsedQuery *q, const char *s, size_t len) {
    if (len == 0) return true;
    if (!q->content_pattern) {
        q->content_pattern = velo_strdup_n(s, len);
        return q->content_pattern != NULL;
    }
    size_t cur_len = strlen(q->content_pattern);
    char *grown = (char *)realloc(q->content_pattern, cur_len + 1 + len + 1);
    if (!grown) return false;
    grown[cur_len] = ' ';
    memcpy(grown + cur_len + 1, s, len);
    grown[cur_len + 1 + len] = '\0';
    q->content_pattern = grown;
    return true;
}

int velo_query_parse(const char *raw_query, VeloParsedQuery *out_query) {
    if (!out_query) return -EINVAL;

    memset(out_query, 0, sizeof(*out_query));
    out_query->type_filter = VELO_FILTER_TYPE_ANY;
    out_query->min_size = -1;
    out_query->max_size = -1;
    out_query->modified_after_sec = -1;
    out_query->modified_before_sec = -1;
    out_query->git_filter = -1;
    out_query->dataless_filter = -1;

    if (!raw_query || *raw_query == '\0') {
        return 0;
    }

    size_t raw_len = strlen(raw_query);
    char *tok_buf = (char *)malloc(raw_len + 1);
    if (!tok_buf) return -ENOMEM;

    const char *p = raw_query;
    while (*p != '\0') {
        while (*p == ' ' || *p == '\t' || *p == '\n' || *p == '\r') {
            p++;
        }
        if (*p == '\0') break;

        size_t tlen = 0;
        bool in_dquote = false;
        while (*p != '\0') {
            char c = *p;
            if (!in_dquote && (c == ' ' || c == '\t' || c == '\n' || c == '\r')) {
                break;
            }
            if (c == '"') {
                in_dquote = !in_dquote;
                p++;
                continue;
            }
            if (c == '\\' && in_dquote && p[1] == '"') {
                tok_buf[tlen++] = '"';
                p += 2;
                continue;
            }
            tok_buf[tlen++] = c;
            p++;
        }
        tok_buf[tlen] = '\0';

        if (tlen == 0) continue;

        if (tok_buf[0] == '@') {
            out_query->content_mode = true;
            if (tlen > 1) {
                if (!velo_append_content_pattern(out_query, tok_buf + 1, tlen - 1)) {
                    free(tok_buf);
                    velo_query_free(out_query);
                    return -ENOMEM;
                }
            }
            continue;
        }

        if (velo_try_parse_filter(tok_buf, out_query)) {
            continue;
        }

        if (!velo_add_atom(out_query, tok_buf, tlen)) {
            free(tok_buf);
            velo_query_free(out_query);
            return -ENOMEM;
        }
    }

    free(tok_buf);
    return 0;
}

void velo_query_free(VeloParsedQuery *query) {
    if (!query) return;

    for (size_t i = 0; i < query->atom_count; i++) {
        free(query->atoms[i].pattern);
        free(query->atoms[i].folded_pattern);
    }
    free(query->atoms);

    for (size_t i = 0; i < query->ext_count; i++) {
        free(query->extensions[i]);
    }
    free(query->extensions);

    free(query->content_pattern);
    free(query->tag_filter);

    memset(query, 0, sizeof(*query));
    query->min_size = -1;
    query->max_size = -1;
    query->modified_after_sec = -1;
    query->modified_before_sec = -1;
    query->git_filter = -1;
    query->dataless_filter = -1;
}
