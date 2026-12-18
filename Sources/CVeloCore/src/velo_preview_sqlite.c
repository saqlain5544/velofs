#include "../include/velocore_abi.h"
#include "velo_internal.h"

#include <errno.h>
#include <sqlite3.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

static bool velo_sqlite_classify_safe(const char *path) {
    if (!path || !*path) return false;
    int err = 0;
    uint64_t sz = 0;
    uint32_t flags = 0;
    VeloFileKind kind = velo_stat_classify(path, &err, &sz, &flags, NULL);
    if (kind == VELO_KIND_SYMLINK && !(flags & VELO_FLAG_BROKEN_LINK)) {
        struct stat tst;
        if (stat(path, &tst) != 0 || (tst.st_flags & SF_DATALESS) || !S_ISREG(tst.st_mode)) {
            return false;
        }
        return true;
    }
    return kind == VELO_KIND_REGULAR;
}

static char *velo_sqlite_build_uri(const char *path, bool immutable) {
    size_t len = strlen(path);
    /* Worst case every byte is %XX (3x) + prefix/suffix */
    size_t cap = len * 3u + 64u;
    char *uri = (char *)malloc(cap);
    if (!uri) return NULL;

    size_t pos = 0;
    memcpy(uri, "file:", 5);
    pos = 5;

    static const char k_hex[] = "0123456789ABCDEF";
    for (size_t i = 0; i < len; i++) {
        unsigned char c = (unsigned char)path[i];
        if (c == '%' || c == '?' || c == '#' || c < 0x20 || c == 0x7F) {
            uri[pos++] = '%';
            uri[pos++] = k_hex[(c >> 4) & 0x0Fu];
            uri[pos++] = k_hex[c & 0x0Fu];
        } else {
            uri[pos++] = (char)c;
        }
    }

    const char *query = immutable ? "?mode=ro&immutable=1" : "?mode=ro";
    size_t qlen = strlen(query);
    memcpy(uri + pos, query, qlen + 1u);
    return uri;
}

static char *velo_sqlite_quote_ident(const char *ident) {
    size_t len = strlen(ident);
    char *out = (char *)malloc(len * 2u + 3u);
    if (!out) return NULL;
    size_t pos = 0;
    out[pos++] = '"';
    for (size_t i = 0; i < len; i++) {
        if (ident[i] == '"') {
            out[pos++] = '"';
        }
        out[pos++] = ident[i];
    }
    out[pos++] = '"';
    out[pos] = '\0';
    return out;
}

static int velo_sqlite_progress_cb(void *ctx) {
    int *steps = (int *)ctx;
    (*steps)++;
    /* Interrupt COUNT(*) after ~500k VM ticks (~5-15ms) so huge DBs never stall UI */
    return (*steps > 200) ? 1 : 0;
}

static int velo_sqlite_open_ro_with_fallback(
    const char *path,
    sqlite3 **out_db,
    bool *out_immutable
) {
    *out_db = NULL;
    *out_immutable = false;

    char *uri = velo_sqlite_build_uri(path, false);
    if (!uri) return -ENOMEM;

    sqlite3 *db = NULL;
    int rc = sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, NULL);
    free(uri);

    if (rc == SQLITE_OK && db) {
        (void)sqlite3_exec(db, "PRAGMA query_only = ON;", NULL, NULL, NULL);
        (void)sqlite3_exec(db, "PRAGMA busy_timeout = 150;", NULL, NULL, NULL);

        sqlite3_stmt *probe = NULL;
        rc = sqlite3_prepare_v2(db, "SELECT count(*) FROM sqlite_master;", -1, &probe, NULL);
        if (rc == SQLITE_OK) {
            rc = sqlite3_step(probe);
            if (rc == SQLITE_ROW || rc == SQLITE_DONE) {
                rc = SQLITE_OK;
            }
        }
        if (probe) sqlite3_finalize(probe);
    }

    if (rc != SQLITE_OK) {
        bool should_fallback = (rc == SQLITE_BUSY || rc == SQLITE_LOCKED ||
                                rc == SQLITE_READONLY || rc == SQLITE_CANTOPEN ||
                                rc == SQLITE_IOERR);
        if (db) {
            sqlite3_close(db);
            db = NULL;
        }
        if (should_fallback) {
            char *imm_uri = velo_sqlite_build_uri(path, true);
            if (!imm_uri) return -ENOMEM;
            rc = sqlite3_open_v2(imm_uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, NULL);
            free(imm_uri);
            if (rc == SQLITE_OK && db) {
                (void)sqlite3_exec(db, "PRAGMA query_only = ON;", NULL, NULL, NULL);
                sqlite3_stmt *probe = NULL;
                rc = sqlite3_prepare_v2(db, "SELECT count(*) FROM sqlite_master;", -1, &probe, NULL);
                if (rc == SQLITE_OK) {
                    int s = sqlite3_step(probe);
                    rc = (s == SQLITE_ROW || s == SQLITE_DONE) ? SQLITE_OK : s;
                }
                if (probe) sqlite3_finalize(probe);
                if (rc == SQLITE_OK) {
                    *out_db = db;
                    *out_immutable = true;
                    return 0;
                }
            }
            if (db) sqlite3_close(db);
        }
        return -EIO;
    }

    *out_db = db;
    return 0;
}

static int64_t velo_sqlite_count_rows(sqlite3 *db, const char *table_name, const char *type_str) {
    if (strcmp(type_str, "table") != 0) return -1;
    char *quoted = velo_sqlite_quote_ident(table_name);
    if (!quoted) return -1;

    size_t sql_cap = strlen(quoted) + 32u;
    char *sql = (char *)malloc(sql_cap);
    if (!sql) {
        free(quoted);
        return -1;
    }
    snprintf(sql, sql_cap, "SELECT COUNT(*) FROM %s;", quoted);
    free(quoted);

    int steps = 0;
    sqlite3_progress_handler(db, 2500, velo_sqlite_progress_cb, &steps);

    sqlite3_stmt *stmt = NULL;
    int64_t count = -1;
    if (sqlite3_prepare_v2(db, sql, -1, &stmt, NULL) == SQLITE_OK) {
        if (sqlite3_step(stmt) == SQLITE_ROW) {
            count = sqlite3_column_int64(stmt, 0);
        }
    }
    if (stmt) sqlite3_finalize(stmt);
    sqlite3_progress_handler(db, 0, NULL, NULL);
    free(sql);

    if (count < 0) {
        /* Fallback to sqlite_stat1 estimate if COUNT(*) was interrupted */
        sqlite3_stmt *s1 = NULL;
        if (sqlite3_prepare_v2(db, "SELECT stat FROM sqlite_stat1 WHERE tbl = ?1 LIMIT 1;", -1, &s1, NULL) == SQLITE_OK) {
            sqlite3_bind_text(s1, 1, table_name, -1, SQLITE_TRANSIENT);
            if (sqlite3_step(s1) == SQLITE_ROW) {
                const unsigned char *txt = sqlite3_column_text(s1, 0);
                if (txt) {
                    count = strtoll((const char *)txt, NULL, 10);
                }
            }
            sqlite3_finalize(s1);
        }
    }
    return count;
}

int velo_sqlite_inspect(const char *path, VeloSqliteInfo *out_info) {
    if (!out_info) return -EINVAL;
    memset(out_info, 0, sizeof(*out_info));
    if (!velo_sqlite_classify_safe(path)) return -EACCES;

    sqlite3 *db = NULL;
    bool immutable = false;
    int rc = velo_sqlite_open_ro_with_fallback(path, &db, &immutable);
    if (rc != 0 || !db) return rc ? rc : -EIO;

    out_info->busy_fallback_immutable = immutable;

    sqlite3_stmt *stmt = NULL;
    const char *q = "SELECT name, type, COALESCE(sql, '') FROM sqlite_master "
                    "WHERE type IN ('table', 'view') AND name NOT LIKE 'sqlite_%' "
                    "ORDER BY type, name;";
    if (sqlite3_prepare_v2(db, q, -1, &stmt, NULL) != SQLITE_OK) {
        sqlite3_close(db);
        return -EINVAL;
    }

    size_t cap = 16u;
    out_info->tables = (VeloSqliteTableMeta *)calloc(cap, sizeof(VeloSqliteTableMeta));
    if (!out_info->tables) {
        sqlite3_finalize(stmt);
        sqlite3_close(db);
        return -ENOMEM;
    }

    while (sqlite3_step(stmt) == SQLITE_ROW) {
        const char *name = (const char *)sqlite3_column_text(stmt, 0);
        const char *type = (const char *)sqlite3_column_text(stmt, 1);
        const char *ddl = (const char *)sqlite3_column_text(stmt, 2);
        if (!name || !type) continue;

        if (out_info->table_count == cap) {
            size_t ncap = cap * 2u;
            VeloSqliteTableMeta *grown = (VeloSqliteTableMeta *)realloc(
                out_info->tables, ncap * sizeof(VeloSqliteTableMeta));
            if (!grown) break;
            out_info->tables = grown;
            cap = ncap;
        }

        VeloSqliteTableMeta *m = &out_info->tables[out_info->table_count++];
        m->name = strdup(name);
        m->type = strdup(type);
        m->ddl = strdup(ddl ? ddl : "");
        m->row_count = velo_sqlite_count_rows(db, name, type);
    }

    sqlite3_finalize(stmt);
    sqlite3_close(db);
    out_info->valid = true;
    return 0;
}

int velo_sqlite_read_table(
    const char *path,
    const char *table_name,
    size_t limit,
    size_t offset,
    VeloSqliteTableData *out_data
) {
    if (!out_data) return -EINVAL;
    memset(out_data, 0, sizeof(*out_data));
    if (!table_name || !*table_name || !velo_sqlite_classify_safe(path)) return -EINVAL;

    if (limit == 0) limit = 200u;
    if (limit > 5000u) limit = 5000u;

    sqlite3 *db = NULL;
    bool immutable = false;
    int rc = velo_sqlite_open_ro_with_fallback(path, &db, &immutable);
    if (rc != 0 || !db) return rc ? rc : -EIO;

    /* Verify table_name exists in sqlite_master before quoting */
    sqlite3_stmt *chk = NULL;
    bool exists = false;
    if (sqlite3_prepare_v2(db,
            "SELECT 1 FROM sqlite_master WHERE type IN ('table','view') AND name = ?1 LIMIT 1;",
            -1, &chk, NULL) == SQLITE_OK) {
        sqlite3_bind_text(chk, 1, table_name, -1, SQLITE_TRANSIENT);
        exists = (sqlite3_step(chk) == SQLITE_ROW);
        sqlite3_finalize(chk);
    }
    if (!exists) {
        sqlite3_close(db);
        return -ENOENT;
    }

    char *quoted = velo_sqlite_quote_ident(table_name);
    if (!quoted) {
        sqlite3_close(db);
        return -ENOMEM;
    }
    size_t sql_cap = strlen(quoted) + 64u;
    char *sql = (char *)malloc(sql_cap);
    if (!sql) {
        free(quoted);
        sqlite3_close(db);
        return -ENOMEM;
    }
    snprintf(sql, sql_cap, "SELECT * FROM %s LIMIT ?1 OFFSET ?2;", quoted);
    free(quoted);

    sqlite3_stmt *stmt = NULL;
    if (sqlite3_prepare_v2(db, sql, -1, &stmt, NULL) != SQLITE_OK) {
        free(sql);
        sqlite3_close(db);
        return -EINVAL;
    }
    free(sql);

    sqlite3_bind_int64(stmt, 1, (sqlite3_int64)limit);
    sqlite3_bind_int64(stmt, 2, (sqlite3_int64)offset);

    int ncols = sqlite3_column_count(stmt);
    if (ncols <= 0) {
        sqlite3_finalize(stmt);
        sqlite3_close(db);
        return 0;
    }

    out_data->col_count = (size_t)ncols;
    out_data->col_names = (char **)calloc((size_t)ncols, sizeof(char *));
    if (!out_data->col_names) {
        sqlite3_finalize(stmt);
        sqlite3_close(db);
        return -ENOMEM;
    }
    for (int c = 0; c < ncols; c++) {
        const char *cname = sqlite3_column_name(stmt, c);
        out_data->col_names[c] = strdup(cname ? cname : "");
    }

    size_t row_cap = (limit < 64u) ? limit : 64u;
    size_t row_count = 0;
    char **cells = (char **)calloc(row_cap * (size_t)ncols, sizeof(char *));
    if (!cells) {
        sqlite3_finalize(stmt);
        sqlite3_close(db);
        velo_sqlite_table_data_free(out_data);
        return -ENOMEM;
    }

    while (sqlite3_step(stmt) == SQLITE_ROW && row_count < limit) {
        if (row_count == row_cap) {
            size_t ncap = row_cap * 2u;
            if (ncap > limit) ncap = limit;
            char **grown = (char **)realloc(cells, ncap * (size_t)ncols * sizeof(char *));
            if (!grown) break;
            memset(grown + row_cap * (size_t)ncols, 0,
                   (ncap - row_cap) * (size_t)ncols * sizeof(char *));
            cells = grown;
            row_cap = ncap;
        }

        for (int c = 0; c < ncols; c++) {
            int ctype = sqlite3_column_type(stmt, c);
            char *cell = NULL;
            if (ctype == SQLITE_NULL) {
                cell = strdup("NULL");
            } else if (ctype == SQLITE_BLOB) {
                int bytes = sqlite3_column_bytes(stmt, c);
                char tmp[64];
                snprintf(tmp, sizeof(tmp), "<BLOB %d B>", bytes);
                cell = strdup(tmp);
            } else {
                const unsigned char *txt = sqlite3_column_text(stmt, c);
                cell = strdup(txt ? (const char *)txt : "");
            }
            cells[row_count * (size_t)ncols + (size_t)c] = cell;
        }
        row_count++;
    }

    out_data->cells = cells;
    out_data->row_count = row_count;
    sqlite3_finalize(stmt);
    sqlite3_close(db);
    return 0;
}

void velo_sqlite_info_free(VeloSqliteInfo *info) {
    if (!info) return;
    if (info->tables) {
        for (size_t i = 0; i < info->table_count; i++) {
            free(info->tables[i].name);
            free(info->tables[i].type);
            free(info->tables[i].ddl);
        }
        free(info->tables);
    }
    memset(info, 0, sizeof(*info));
}

void velo_sqlite_table_data_free(VeloSqliteTableData *data) {
    if (!data) return;
    if (data->col_names) {
        for (size_t c = 0; c < data->col_count; c++) {
            free(data->col_names[c]);
        }
        free(data->col_names);
    }
    if (data->cells) {
        size_t total = data->row_count * data->col_count;
        for (size_t i = 0; i < total; i++) {
            free(data->cells[i]);
        }
        free(data->cells);
    }
    memset(data, 0, sizeof(*data));
}
