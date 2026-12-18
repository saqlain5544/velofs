#include "../include/velocore_abi.h"
#include "velo_internal.h"

#include <arm_neon.h>
#include <dispatch/dispatch.h>
#include <errno.h>
#include <limits.h>
#include <math.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

/* =========================================================================
 * Smith-Waterman Constants (Bit-Exact Parity between Scalar & NEON Batch8)
 * ========================================================================= */

#define VELO_SW_BIAS           16384u
#define VELO_SW_MATCH          16u
#define VELO_SW_CONSECUTIVE    6u
#define VELO_SW_START_BONUS    8u
#define VELO_SW_BOUNDARY_BONUS 10u
#define VELO_SW_CAMEL_BONUS    8u
#define VELO_SW_GAP_OPEN       3u
#define VELO_SW_GAP_EXTEND     1u
#define VELO_SW_BASENAME_BOOST 12
#define VELO_SW_NO_MATCH       (INT32_MIN / 4)

static inline bool velo_is_boundary_char(char c) {
    return c == '/' || c == '_' || c == '-' || c == '.' || c == ' ';
}

static inline uint16_t velo_char_bonus(const char *s, size_t j) {
    if (j == 0) {
        return VELO_SW_START_BONUS;
    }
    char prev = s[j - 1];
    char cur = s[j];
    if (velo_is_boundary_char(prev)) {
        return VELO_SW_BOUNDARY_BONUS;
    }
    if ((prev >= 'a' && prev <= 'z') && (cur >= 'A' && cur <= 'Z')) {
        return VELO_SW_CAMEL_BONUS;
    }
    return 0;
}

static inline uint8_t velo_fold_char(char c, bool case_sensitive) {
    if (case_sensitive) return (uint8_t)c;
    return (uint8_t)velo_ascii_lower(c);
}

/* =========================================================================
 * Stage 1: Scalar Reference & ARM64 NEON 4x Unrolled (8 nodes/iter)
 * ========================================================================= */

size_t velo_stage1_scalar(
    const uint64_t *path_blooms,
    const uint32_t *flags,
    uint32_t node_count,
    uint64_t query_mask,
    uint32_t *out_indices,
    size_t out_cap
) {
    if (!path_blooms || !flags || node_count == 0) {
        return 0;
    }

    size_t count = 0;
    for (uint32_t i = 0; i < node_count; i++) {
        if ((flags[i] & VELO_FLAG_TOMBSTONE) != 0) {
            continue;
        }
        if ((path_blooms[i] & query_mask) == query_mask) {
            if (out_indices != NULL) {
                if (count < out_cap) {
                    out_indices[count++] = i;
                } else {
                    break;
                }
            } else {
                count++;
            }
        }
    }
    return count;
}

static size_t velo_stage1_neon_range(
    const uint64_t *path_blooms,
    const uint32_t *flags,
    uint32_t start,
    uint32_t end,
    uint64_t query_mask,
    uint32_t *out_indices,
    size_t out_cap
) {
    size_t count = 0;
    uint32_t i = start;

    uint64x2_t qmask = vdupq_n_u64(query_mask);
    uint32x4_t tomb = vdupq_n_u32(VELO_FLAG_TOMBSTONE);

    while (i + 8u <= end) {
        uint64x2_t b0 = vld1q_u64(path_blooms + i);
        uint64x2_t b1 = vld1q_u64(path_blooms + i + 2);
        uint64x2_t b2 = vld1q_u64(path_blooms + i + 4);
        uint64x2_t b3 = vld1q_u64(path_blooms + i + 6);

        uint64x2_t m0 = vceqq_u64(vandq_u64(b0, qmask), qmask);
        uint64x2_t m1 = vceqq_u64(vandq_u64(b1, qmask), qmask);
        uint64x2_t m2 = vceqq_u64(vandq_u64(b2, qmask), qmask);
        uint64x2_t m3 = vceqq_u64(vandq_u64(b3, qmask), qmask);

        uint64x2_t any = vorrq_u64(vorrq_u64(m0, m1), vorrq_u64(m2, m3));
        if (vmaxvq_u32(vreinterpretq_u32_u64(any)) != 0u) {
            uint32x4_t f0 = vld1q_u32(flags + i);
            uint32x4_t f1 = vld1q_u32(flags + i + 4);
            uint32x4_t alive0 = vmvnq_u32(vtstq_u32(f0, tomb));
            uint32x4_t alive1 = vmvnq_u32(vtstq_u32(f1, tomb));

            uint64_t hits[8] = {
                vgetq_lane_u64(m0, 0) & (uint64_t)vgetq_lane_u32(alive0, 0),
                vgetq_lane_u64(m0, 1) & (uint64_t)vgetq_lane_u32(alive0, 1),
                vgetq_lane_u64(m1, 0) & (uint64_t)vgetq_lane_u32(alive0, 2),
                vgetq_lane_u64(m1, 1) & (uint64_t)vgetq_lane_u32(alive0, 3),
                vgetq_lane_u64(m2, 0) & (uint64_t)vgetq_lane_u32(alive1, 0),
                vgetq_lane_u64(m2, 1) & (uint64_t)vgetq_lane_u32(alive1, 1),
                vgetq_lane_u64(m3, 0) & (uint64_t)vgetq_lane_u32(alive1, 2),
                vgetq_lane_u64(m3, 1) & (uint64_t)vgetq_lane_u32(alive1, 3)
            };

            for (uint32_t k = 0; k < 8u; k++) {
                if (hits[k] != 0u) {
                    if (out_indices != NULL) {
                        if (count < out_cap) {
                            out_indices[count++] = i + k;
                        } else {
                            return count;
                        }
                    } else {
                        count++;
                    }
                }
            }
        }
        i += 8u;
    }

    for (; i < end; i++) {
        if ((flags[i] & VELO_FLAG_TOMBSTONE) == 0u &&
            (path_blooms[i] & query_mask) == query_mask) {
            if (out_indices != NULL) {
                if (count < out_cap) {
                    out_indices[count++] = i;
                } else {
                    break;
                }
            } else {
                count++;
            }
        }
    }

    return count;
}

typedef struct {
    const uint64_t *path_blooms;
    const uint32_t *flags;
    uint32_t        node_count;
    uint64_t        query_mask;
    uint32_t        num_chunks;
    uint32_t      **chunk_bufs;
    size_t         *chunk_counts;
} VeloStage1Ctx;

static size_t velo_stage1_neon(
    const uint64_t *path_blooms,
    const uint32_t *flags,
    uint32_t node_count,
    uint64_t query_mask,
    uint32_t *out_indices,
    size_t out_cap
) {
    if (!path_blooms || !flags || node_count == 0) {
        return 0;
    }

    if (node_count < 16384u || out_indices == NULL) {
        return velo_stage1_neon_range(
            path_blooms, flags, 0, node_count, query_mask, out_indices, out_cap);
    }

    const uint32_t num_chunks = 8u;
    uint32_t *chunk_bufs[8] = {0};
    size_t chunk_counts[8] = {0};

    uint32_t base_chunk = (node_count / num_chunks) & ~7u;
    if (base_chunk == 0) base_chunk = node_count / num_chunks;

    bool alloc_ok = true;
    for (uint32_t c = 0; c < num_chunks; c++) {
        uint32_t start = c * base_chunk;
        uint32_t end = (c + 1u == num_chunks) ? node_count : (start + base_chunk);
        uint32_t len = (end > start) ? (end - start) : 0u;
        if (len > 0u) {
            chunk_bufs[c] = (uint32_t *)malloc((size_t)len * sizeof(uint32_t));
            if (!chunk_bufs[c]) {
                alloc_ok = false;
                break;
            }
        }
    }

    if (!alloc_ok) {
        for (uint32_t c = 0; c < num_chunks; c++) free(chunk_bufs[c]);
        return velo_stage1_neon_range(
            path_blooms, flags, 0, node_count, query_mask, out_indices, out_cap);
    }

    VeloStage1Ctx ctx = {
        .path_blooms = path_blooms,
        .flags = flags,
        .node_count = node_count,
        .query_mask = query_mask,
        .num_chunks = num_chunks,
        .chunk_bufs = chunk_bufs,
        .chunk_counts = chunk_counts
    };

    dispatch_apply(num_chunks, DISPATCH_APPLY_AUTO, ^(size_t c) {
        uint32_t start = (uint32_t)c * base_chunk;
        uint32_t end = ((uint32_t)c + 1u == ctx.num_chunks) ? ctx.node_count : (start + base_chunk);
        if (end > start) {
            ctx.chunk_counts[c] = velo_stage1_neon_range(
                ctx.path_blooms,
                ctx.flags,
                start,
                end,
                ctx.query_mask,
                ctx.chunk_bufs[c],
                (size_t)(end - start)
            );
        }
    });

    size_t total = 0;
    for (uint32_t c = 0; c < num_chunks; c++) {
        size_t n = chunk_counts[c];
        if (n > 0 && total < out_cap) {
            size_t to_copy = n;
            if (total + to_copy > out_cap) {
                to_copy = out_cap - total;
            }
            memcpy(out_indices + total, chunk_bufs[c], to_copy * sizeof(uint32_t));
            total += to_copy;
        }
        free(chunk_bufs[c]);
    }
    return total;
}

/* =========================================================================
 * Stage 2: Scalar Affine-Gap Smith-Waterman with Exact Traceback
 * ========================================================================= */

int32_t velo_sw_score_scalar(
    const char *candidate,
    size_t cand_len,
    const char *pattern,
    size_t pat_len,
    bool case_sensitive,
    bool is_basename,
    uint16_t *out_positions,
    uint16_t *out_pos_count
) {
    if (out_pos_count) *out_pos_count = 0;

    if (pat_len == 0) {
        return 0;
    }
    if (!candidate || !pattern || cand_len == 0 || cand_len < pat_len) {
        return VELO_SW_NO_MATCH;
    }

    uint16_t stack_buf[1024];
    uint16_t *heap_buf = NULL;
    uint16_t *row_buf = NULL;
    if (cand_len * 3u <= 1024u) {
        row_buf = stack_buf;
    } else {
        heap_buf = (uint16_t *)malloc(cand_len * 3u * sizeof(uint16_t));
        if (!heap_buf) return VELO_SW_NO_MATCH;
        row_buf = heap_buf;
    }

    uint16_t *h_prev = row_buf;
    uint16_t *h_curr = row_buf + cand_len;
    uint16_t *bonus = row_buf + 2u * cand_len;

    for (size_t j = 0; j < cand_len; j++) {
        bonus[j] = velo_char_bonus(candidate, j);
    }

    bool need_traceback = (out_positions != NULL && out_pos_count != NULL);
    uint16_t stack_prev_j[4096];
    uint16_t *heap_prev_j = NULL;
    uint16_t *prev_j = NULL;

    if (need_traceback) {
        size_t cells = pat_len * cand_len;
        if (cells <= 4096u) {
            prev_j = stack_prev_j;
        } else {
            heap_prev_j = (uint16_t *)malloc(cells * sizeof(uint16_t));
            if (!heap_prev_j) {
                free(heap_buf);
                return VELO_SW_NO_MATCH;
            }
            prev_j = heap_prev_j;
        }
    }

    /* Row 0 */
    uint8_t p0 = velo_fold_char(pattern[0], case_sensitive);
    for (size_t j = 0; j < cand_len; j++) {
        uint8_t cc = velo_fold_char(candidate[j], case_sensitive);
        if (cc == p0) {
            uint32_t v = (uint32_t)VELO_SW_BIAS + VELO_SW_MATCH + bonus[j];
            h_curr[j] = (v > UINT16_MAX) ? UINT16_MAX : (uint16_t)v;
        } else {
            h_curr[j] = 0;
        }
    }

    /* Rows 1 .. pat_len - 1 */
    for (size_t i = 1; i < pat_len; i++) {
        uint16_t *tmp = h_prev;
        h_prev = h_curr;
        h_curr = tmp;

        uint8_t pch = velo_fold_char(pattern[i], case_sensitive);
        uint16_t e_gap = 0;
        uint16_t e_gap_src = 0;
        uint16_t h_prev_left = 0;

        for (size_t j = 0; j < cand_len; j++) {
            uint16_t h_val = 0;
            uint16_t pj_val = 0;
            uint8_t cc = velo_fold_char(candidate[j], case_sensitive);

            if (cc == pch) {
                uint16_t diag = 0;
                if (h_prev_left > 0) {
                    uint32_t d = (uint32_t)h_prev_left + VELO_SW_MATCH + VELO_SW_CONSECUTIVE + bonus[j];
                    diag = (d > UINT16_MAX) ? UINT16_MAX : (uint16_t)d;
                }
                uint16_t gap = 0;
                if (e_gap > 0) {
                    uint32_t g = (uint32_t)e_gap + VELO_SW_MATCH + bonus[j];
                    gap = (g > UINT16_MAX) ? UINT16_MAX : (uint16_t)g;
                }
                if (diag >= gap) {
                    h_val = diag;
                    pj_val = (j > 0) ? (uint16_t)(j - 1u) : 0u;
                } else {
                    h_val = gap;
                    pj_val = e_gap_src;
                }
            }

            h_curr[j] = h_val;
            if (prev_j) {
                prev_j[i * cand_len + j] = pj_val;
            }

            uint16_t e_from_e = 0;
            if (e_gap > 0) {
                e_from_e = (e_gap > VELO_SW_GAP_EXTEND) ? (uint16_t)(e_gap - VELO_SW_GAP_EXTEND) : 1u;
                if (e_from_e == 0) e_from_e = 1u;
            }
            uint16_t e_from_h = 0;
            if (h_prev_left > 0) {
                e_from_h = (h_prev_left > VELO_SW_GAP_OPEN) ? (uint16_t)(h_prev_left - VELO_SW_GAP_OPEN) : 1u;
                if (e_from_h == 0) e_from_h = 1u;
            }

            if (e_from_h >= e_from_e && e_from_h > 0) {
                e_gap = e_from_h;
                e_gap_src = (j > 0) ? (uint16_t)(j - 1u) : 0u;
            } else {
                e_gap = e_from_e;
            }

            h_prev_left = h_prev[j];
        }
    }

    uint16_t best_raw = 0;
    size_t best_j = 0;
    for (size_t j = 0; j < cand_len; j++) {
        if (h_curr[j] > best_raw) {
            best_raw = h_curr[j];
            best_j = j;
        }
    }

    if (best_raw == 0) {
        free(heap_prev_j);
        free(heap_buf);
        return VELO_SW_NO_MATCH;
    }

    if (need_traceback && prev_j != NULL) {
        uint16_t stack_pos[256];
        uint16_t *heap_pos = NULL;
        uint16_t *tmp_pos = stack_pos;
        if (pat_len > 256u) {
            heap_pos = (uint16_t *)malloc(pat_len * sizeof(uint16_t));
        }
        if (heap_pos != NULL || pat_len <= 256u) {
            if (heap_pos) tmp_pos = heap_pos;
            size_t cur_j = best_j;
            for (size_t idx = pat_len; idx > 0; idx--) {
                size_t i = idx - 1u;
                tmp_pos[i] = (uint16_t)cur_j;
                if (i > 0) {
                    cur_j = prev_j[i * cand_len + cur_j];
                }
            }
            size_t copy_n = pat_len;
            if (copy_n > VELO_MAX_MATCH_POSITIONS) {
                copy_n = VELO_MAX_MATCH_POSITIONS;
            }
            memcpy(out_positions, tmp_pos, copy_n * sizeof(uint16_t));
            *out_pos_count = (uint16_t)copy_n;
            free(heap_pos);
        }
    }

    free(heap_prev_j);
    free(heap_buf);

    int32_t score = (int32_t)best_raw - (int32_t)VELO_SW_BIAS;
    if (is_basename) {
        score += VELO_SW_BASENAME_BOOST;
    }
    return score;
}

/* =========================================================================
 * Stage 2: ARM64 NEON 8-Lane Inter-Sequence Parallel Smith-Waterman
 * ========================================================================= */

int32_t velo_sw_score_neon_batch8(
    const char *const candidates[8],
    const uint16_t cand_lens[8],
    const char *pattern,
    size_t pat_len,
    bool case_sensitive,
    int32_t out_scores[8]
) {
    if (!candidates || !cand_lens || !out_scores) {
        return -EINVAL;
    }

    if (pat_len == 0) {
        for (int k = 0; k < 8; k++) out_scores[k] = 0;
        return 0;
    }

    if (!pattern) {
        for (int k = 0; k < 8; k++) out_scores[k] = VELO_SW_NO_MATCH;
        return 0;
    }

    uint16_t effective_lens[8];
    uint16_t max_len = 0;
    for (int k = 0; k < 8; k++) {
        if (!candidates[k] || cand_lens[k] < pat_len) {
            effective_lens[k] = 0;
        } else {
            effective_lens[k] = cand_lens[k];
            if (cand_lens[k] > max_len) {
                max_len = cand_lens[k];
            }
        }
    }

    if (max_len == 0) {
        for (int k = 0; k < 8; k++) out_scores[k] = VELO_SW_NO_MATCH;
        return 0;
    }

    /* Stack buffers for typical path/basename lengths; heap fallback if huge */
    uint16x8_t stack_vecs[512 * 3];
    uint16x8_t *heap_vecs = NULL;
    uint16x8_t *vecs = stack_vecs;
    if ((size_t)max_len > 512u) {
        heap_vecs = (uint16x8_t *)malloc((size_t)max_len * 3u * sizeof(uint16x8_t));
        if (!heap_vecs) {
            for (int k = 0; k < 8; k++) out_scores[k] = VELO_SW_NO_MATCH;
            return -ENOMEM;
        }
        vecs = heap_vecs;
    }

    uint16x8_t *h_prev = vecs;
    uint16x8_t *h_curr = vecs + max_len;
    uint16x8_t *bonus_vecs = vecs + 2u * max_len;

    /* Precompute bonus vectors across all 8 lanes */
    for (uint16_t j = 0; j < max_len; j++) {
        uint16_t b[8] = {0, 0, 0, 0, 0, 0, 0, 0};
        for (int k = 0; k < 8; k++) {
            if (j < effective_lens[k]) {
                b[k] = velo_char_bonus(candidates[k], j);
            }
        }
        bonus_vecs[j] = vld1q_u16(b);
    }

    const uint16x8_t zero = vdupq_n_u16(0u);
    const uint16x8_t one = vdupq_n_u16(1u);
    const uint16x8_t v_bias = vdupq_n_u16(VELO_SW_BIAS);
    const uint16x8_t v_match = vdupq_n_u16(VELO_SW_MATCH);
    const uint16x8_t v_match_consec = vdupq_n_u16(VELO_SW_MATCH + VELO_SW_CONSECUTIVE);
    const uint16x8_t v_gap_open = vdupq_n_u16(VELO_SW_GAP_OPEN);
    const uint16x8_t v_gap_ext = vdupq_n_u16(VELO_SW_GAP_EXTEND);
    const uint16x8_t v_lens = vld1q_u16(effective_lens);

    /* Row 0 */
    uint16x8_t p0_vec = vdupq_n_u16(velo_fold_char(pattern[0], case_sensitive));
    for (uint16_t j = 0; j < max_len; j++) {
        uint16_t c_arr[8] = {0, 0, 0, 0, 0, 0, 0, 0};
        for (int k = 0; k < 8; k++) {
            if (j < effective_lens[k]) {
                c_arr[k] = velo_fold_char(candidates[k][j], case_sensitive);
            }
        }
        uint16x8_t cand_vec = vld1q_u16(c_arr);
        uint16x8_t len_ok = vcltq_u16(vdupq_n_u16(j), v_lens);
        uint16x8_t eq = vandq_u16(vceqq_u16(cand_vec, p0_vec), len_ok);
        uint16x8_t score0 = vqaddq_u16(v_bias, vqaddq_u16(v_match, bonus_vecs[j]));
        h_curr[j] = vbslq_u16(eq, score0, zero);
    }

    /* Rows 1 .. pat_len - 1 */
    for (size_t i = 1; i < pat_len; i++) {
        uint16x8_t *tmp = h_prev;
        h_prev = h_curr;
        h_curr = tmp;

        uint16x8_t pch_vec = vdupq_n_u16(velo_fold_char(pattern[i], case_sensitive));
        uint16x8_t e_gap = zero;
        uint16x8_t h_prev_left = zero;

        for (uint16_t j = 0; j < max_len; j++) {
            uint16_t c_arr[8] = {0, 0, 0, 0, 0, 0, 0, 0};
            for (int k = 0; k < 8; k++) {
                if (j < effective_lens[k]) {
                    c_arr[k] = velo_fold_char(candidates[k][j], case_sensitive);
                }
            }
            uint16x8_t cand_vec = vld1q_u16(c_arr);
            uint16x8_t len_ok = vcltq_u16(vdupq_n_u16(j), v_lens);
            uint16x8_t eq = vandq_u16(vceqq_u16(cand_vec, pch_vec), len_ok);

            uint16x8_t h_nz = vmvnq_u16(vceqq_u16(h_prev_left, zero));
            uint16x8_t e_nz = vmvnq_u16(vceqq_u16(e_gap, zero));

            uint16x8_t b_j = bonus_vecs[j];
            uint16x8_t diag_raw = vqaddq_u16(h_prev_left, vqaddq_u16(v_match_consec, b_j));
            uint16x8_t diag = vbslq_u16(h_nz, diag_raw, zero);

            uint16x8_t gap_raw = vqaddq_u16(e_gap, vqaddq_u16(v_match, b_j));
            uint16x8_t gap = vbslq_u16(e_nz, gap_raw, zero);

            uint16x8_t best = vmaxq_u16(diag, gap);
            h_curr[j] = vbslq_u16(eq, best, zero);

            uint16x8_t e_from_e = vbslq_u16(
                e_nz, vmaxq_u16(vqsubq_u16(e_gap, v_gap_ext), one), zero);
            uint16x8_t e_from_h = vbslq_u16(
                h_nz, vmaxq_u16(vqsubq_u16(h_prev_left, v_gap_open), one), zero);
            e_gap = vmaxq_u16(e_from_e, e_from_h);

            h_prev_left = h_prev[j];
        }
    }

    uint16x8_t row_max = zero;
    for (uint16_t j = 0; j < max_len; j++) {
        row_max = vmaxq_u16(row_max, h_curr[j]);
    }

    uint16_t raw_scores[8];
    vst1q_u16(raw_scores, row_max);

    for (int k = 0; k < 8; k++) {
        if (effective_lens[k] == 0 || raw_scores[k] == 0) {
            out_scores[k] = VELO_SW_NO_MATCH;
        } else {
            out_scores[k] = (int32_t)raw_scores[k] - (int32_t)VELO_SW_BIAS;
        }
    }

    free(heap_vecs);
    return 0;
}

/* =========================================================================
 * Typo Tolerance (1-Edit Semi-Global Damerau-Levenshtein) & Atom Matching
 * ========================================================================= */

static bool velo_damerau_levenshtein_1_match(
    const char *cand,
    size_t n,
    const char *pat,
    size_t m,
    bool case_sensitive
) {
    if (m == 0) return true;
    if (m == 1) return n >= 1;
    if (n + 1 < m) return false;

    uint16_t stack_dp[3 * 256];
    uint16_t *heap_dp = NULL;
    uint16_t *dp = stack_dp;
    size_t stride = n + 1u;
    if (stride * 3u > sizeof(stack_dp) / sizeof(stack_dp[0])) {
        heap_dp = (uint16_t *)malloc(stride * 3u * sizeof(uint16_t));
        if (!heap_dp) return false;
        dp = heap_dp;
    }

    uint16_t *row_pp = dp;
    uint16_t *row_p = dp + stride;
    uint16_t *row_c = dp + 2u * stride;

    /* Semi-global: free start anywhere in cand */
    for (size_t j = 0; j <= n; j++) row_p[j] = 0;

    for (size_t i = 1; i <= m; i++) {
        row_c[0] = (uint16_t)i;
        uint8_t pi = velo_fold_char(pat[i - 1u], case_sensitive);
        uint8_t pi_prev = (i > 1u) ? velo_fold_char(pat[i - 2u], case_sensitive) : 0;

        for (size_t j = 1; j <= n; j++) {
            uint8_t cj = velo_fold_char(cand[j - 1u], case_sensitive);
            uint16_t cost = (pi == cj) ? 0u : 1u;

            uint16_t d = (uint16_t)(row_p[j] + 1u);
            uint16_t ins = (uint16_t)(row_c[j - 1u] + 1u);
            uint16_t sub = (uint16_t)(row_p[j - 1u] + cost);
            if (ins < d) d = ins;
            if (sub < d) d = sub;

            if (i > 1u && j > 1u) {
                uint8_t cj_prev = velo_fold_char(cand[j - 2u], case_sensitive);
                if (pi == cj_prev && pi_prev == cj) {
                    uint16_t trans = (uint16_t)(row_pp[j - 2u] + 1u);
                    if (trans < d) d = trans;
                }
            }
            row_c[j] = d;
        }

        uint16_t *tmp = row_pp;
        row_pp = row_p;
        row_p = row_c;
        row_c = tmp;
    }

    uint16_t best = UINT16_MAX;
    for (size_t j = 1; j <= n; j++) {
        if (row_p[j] < best) best = row_p[j];
    }

    free(heap_dp);
    return best <= 1u;
}

static bool velo_bytes_equal(const char *a, const char *b, size_t len, bool case_sensitive) {
    if (case_sensitive) {
        return memcmp(a, b, len) == 0;
    }
    for (size_t i = 0; i < len; i++) {
        if (velo_ascii_lower(a[i]) != velo_ascii_lower(b[i])) return false;
    }
    return true;
}

static ptrdiff_t velo_find_substring(
    const char *haystack,
    size_t hay_len,
    const char *needle,
    size_t needle_len,
    bool case_sensitive
) {
    if (needle_len == 0) return 0;
    if (hay_len < needle_len) return -1;
    size_t limit = hay_len - needle_len;
    for (size_t i = 0; i <= limit; i++) {
        if (velo_bytes_equal(haystack + i, needle, needle_len, case_sensitive)) {
            return (ptrdiff_t)i;
        }
    }
    return -1;
}

static int32_t velo_score_exact_prefix_suffix(
    const char *text,
    size_t text_len,
    const char *pat,
    size_t pat_len,
    VeloAtomMode mode,
    bool case_sensitive,
    bool is_basename,
    uint16_t *out_positions,
    uint16_t *out_pos_count
) {
    if (out_pos_count) *out_pos_count = 0;
    if (pat_len == 0) return 0;
    if (text_len < pat_len) return VELO_SW_NO_MATCH;

    ptrdiff_t start = -1;
    if (mode == VELO_ATOM_PREFIX) {
        if (velo_bytes_equal(text, pat, pat_len, case_sensitive)) {
            start = 0;
        }
    } else if (mode == VELO_ATOM_SUFFIX) {
        size_t off = text_len - pat_len;
        if (velo_bytes_equal(text + off, pat, pat_len, case_sensitive)) {
            start = (ptrdiff_t)off;
        }
    } else {
        start = velo_find_substring(text, text_len, pat, pat_len, case_sensitive);
    }

    if (start < 0) return VELO_SW_NO_MATCH;

    int32_t score = (int32_t)pat_len * (int32_t)VELO_SW_MATCH;
    if (pat_len > 1u) {
        score += (int32_t)(pat_len - 1u) * (int32_t)VELO_SW_CONSECUTIVE;
    }
    score += (int32_t)velo_char_bonus(text, (size_t)start);
    if (is_basename) {
        score += VELO_SW_BASENAME_BOOST;
    }

    if (out_positions && out_pos_count) {
        size_t cnt = (pat_len > VELO_MAX_MATCH_POSITIONS) ? VELO_MAX_MATCH_POSITIONS : pat_len;
        for (size_t i = 0; i < cnt; i++) {
            out_positions[i] = (uint16_t)((size_t)start + i);
        }
        *out_pos_count = (uint16_t)cnt;
    }
    return score;
}

/* =========================================================================
 * Structured Filter Predicates & Subtree Scope
 * ========================================================================= */

static int velo_strcasecmp_local(const char *a, const char *b) {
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

static bool velo_match_tag(uint8_t tag_mask, const char *tag_filter) {
    if (!tag_filter || tag_filter[0] == '\0') return true;
    if (tag_mask == 0) return false;
    if (strcmp(tag_filter, "*") == 0 || velo_strcasecmp_local(tag_filter, "any") == 0) {
        return tag_mask != 0;
    }

    /* Numeric mask (decimal or 0x...) */
    if ((tag_filter[0] >= '0' && tag_filter[0] <= '9')) {
        char *end = NULL;
        unsigned long val = strtoul(tag_filter, &end, 0);
        if (end != tag_filter && *end == '\0') {
            return (tag_mask & (uint8_t)val) != 0;
        }
    }

    static const struct { const char *name; uint8_t bit; } colors[] = {
        { "gray",   1u << 0 },
        { "grey",   1u << 0 },
        { "green",  1u << 1 },
        { "purple", 1u << 2 },
        { "blue",   1u << 3 },
        { "yellow", 1u << 4 },
        { "red",    1u << 5 },
        { "orange", 1u << 6 }
    };
    for (size_t i = 0; i < sizeof(colors) / sizeof(colors[0]); i++) {
        if (velo_strcasecmp_local(tag_filter, colors[i].name) == 0) {
            return (tag_mask & colors[i].bit) != 0;
        }
    }

    return tag_mask != 0;
}

static bool velo_node_in_scope(
    const VeloArena *arena,
    VeloNodeID node_id,
    VeloNodeID scope_parent_id,
    uint8_t *scope_cache
) {
    if (scope_parent_id == VELO_NODE_INVALID) return true;
    if (node_id == scope_parent_id) return true;
    if (scope_cache[node_id] != 0) {
        return scope_cache[node_id] == 2u;
    }

    VeloNodeID chain[256];
    size_t chain_len = 0;
    VeloNodeID cur = node_id;
    bool in_scope = false;

    while (cur != VELO_NODE_INVALID && cur < arena->count && chain_len < 256u) {
        if (cur == scope_parent_id) {
            in_scope = true;
            break;
        }
        if (scope_cache[cur] != 0) {
            in_scope = (scope_cache[cur] == 2u);
            break;
        }
        chain[chain_len++] = cur;
        VeloNodeID parent = arena->parent_id[cur];
        if (parent == cur) break;
        cur = parent;
    }

    uint8_t mark = in_scope ? 2u : 1u;
    for (size_t i = 0; i < chain_len; i++) {
        scope_cache[chain[i]] = mark;
    }
    return in_scope;
}

static bool velo_passes_filters(
    const VeloArena *arena,
    VeloNodeID id,
    const VeloParsedQuery *query
) {
    if (!query) return true;

    uint32_t fl = arena->flags[id];

    switch (query->type_filter) {
        case VELO_FILTER_TYPE_DIR:
            if ((fl & VELO_FLAG_DIR) == 0u) return false;
            break;
        case VELO_FILTER_TYPE_FILE:
            if ((fl & VELO_FLAG_FILE) == 0u) return false;
            break;
        case VELO_FILTER_TYPE_SYMLINK:
            if ((fl & VELO_FLAG_SYMLINK) == 0u) return false;
            break;
        case VELO_FILTER_TYPE_APP:
            if ((fl & VELO_FLAG_APP_BUNDLE) == 0u) return false;
            break;
        case VELO_FILTER_TYPE_ANY:
        default:
            break;
    }

    if (query->ext_count > 0) {
        uint16_t eid = arena->ext_id[id];
        bool ext_ok = false;
        if (eid < arena->ext_count && arena->ext_names != NULL && arena->ext_names[eid] != NULL) {
            const char *ename = arena->ext_names[eid];
            if (ename[0] == '.') ename++;
            if (ename[0] != '\0') {
                for (size_t e = 0; e < query->ext_count; e++) {
                    if (velo_strcasecmp_local(ename, query->extensions[e]) == 0) {
                        ext_ok = true;
                        break;
                    }
                }
            }
        }
        if (!ext_ok) return false;
    }

    if (query->min_size >= 0 && (int64_t)arena->logical_bytes[id] < query->min_size) {
        return false;
    }
    if (query->max_size >= 0 && (int64_t)arena->logical_bytes[id] > query->max_size) {
        return false;
    }

    if (query->modified_after_sec >= 0 && arena->mtime_sec[id] < query->modified_after_sec) {
        return false;
    }
    if (query->modified_before_sec >= 0 && arena->mtime_sec[id] > query->modified_before_sec) {
        return false;
    }

    if (query->git_filter >= 0) {
        if (arena->git_status[id] != (uint8_t)query->git_filter) return false;
    } else if (query->git_filter == -2) {
        uint8_t gs = arena->git_status[id];
        if (gs != VELO_GIT_MODIFIED &&
            gs != VELO_GIT_STAGED &&
            gs != VELO_GIT_UNTRACKED &&
            gs != VELO_GIT_CONFLICTED) {
            return false;
        }
    }

    if (query->dataless_filter == 0) {
        if ((fl & VELO_FLAG_DATALESS) != 0u) return false;
    } else if (query->dataless_filter == 1) {
        if ((fl & VELO_FLAG_DATALESS) == 0u) return false;
    }

    if (query->tag_filter != NULL && query->tag_filter[0] != '\0') {
        if (!velo_match_tag(arena->tag_mask[id], query->tag_filter)) {
            return false;
        }
    }

    return true;
}

/* =========================================================================
 * Bounded Top-K Min-Heap
 * ========================================================================= */

typedef struct {
    VeloNodeID node_id;
    int32_t    score;
    uint16_t   name_len;
} VeloHeapItem;

static inline bool velo_heap_worse(const VeloHeapItem *a, const VeloHeapItem *b) {
    /* Min-heap keeps WORST item at root: lower score, or longer name, or larger node_id */
    if (a->score != b->score) return a->score < b->score;
    if (a->name_len != b->name_len) return a->name_len > b->name_len;
    return a->node_id > b->node_id;
}

static void velo_heap_sift_up(VeloHeapItem *heap, size_t idx) {
    while (idx > 0) {
        size_t parent = (idx - 1u) / 2u;
        if (velo_heap_worse(&heap[idx], &heap[parent])) {
            VeloHeapItem tmp = heap[idx];
            heap[idx] = heap[parent];
            heap[parent] = tmp;
            idx = parent;
        } else {
            break;
        }
    }
}

static void velo_heap_sift_down(VeloHeapItem *heap, size_t count, size_t idx) {
    for (;;) {
        size_t left = 2u * idx + 1u;
        size_t right = left + 1u;
        size_t smallest = idx;
        if (left < count && velo_heap_worse(&heap[left], &heap[smallest])) {
            smallest = left;
        }
        if (right < count && velo_heap_worse(&heap[right], &heap[smallest])) {
            smallest = right;
        }
        if (smallest == idx) break;
        VeloHeapItem tmp = heap[idx];
        heap[idx] = heap[smallest];
        heap[smallest] = tmp;
        idx = smallest;
    }
}

static void velo_heap_push(
    VeloHeapItem *heap,
    size_t *count,
    size_t cap,
    VeloHeapItem item
) {
    if (cap == 0) return;
    if (*count < cap) {
        heap[*count] = item;
        velo_heap_sift_up(heap, *count);
        (*count)++;
    } else if (velo_heap_worse(&heap[0], &item)) {
        heap[0] = item;
        velo_heap_sift_down(heap, *count, 0);
    }
}

static int velo_cmp_desc(const void *pa, const void *pb) {
    const VeloHeapItem *a = (const VeloHeapItem *)pa;
    const VeloHeapItem *b = (const VeloHeapItem *)pb;
    if (a->score != b->score) return (a->score > b->score) ? -1 : 1;
    if (a->name_len != b->name_len) return (a->name_len < b->name_len) ? -1 : 1;
    if (a->node_id != b->node_id) return (a->node_id < b->node_id) ? -1 : 1;
    return 0;
}

/* =========================================================================
 * Atom Evaluation & Batched Scoring Worker
 * ========================================================================= */

static bool velo_atom_matches_node(
    const VeloArena *arena,
    VeloNodeID id,
    const VeloQueryAtom *atom,
    bool case_sensitive,
    bool typo_tolerance,
    int32_t *out_score,
    uint16_t *out_positions,
    uint16_t *out_pos_count
) {
    if (out_pos_count) *out_pos_count = 0;

    const char *raw_name = arena->name_slab.base + arena->name_offset[id];
    uint16_t raw_len = arena->name_len[id];
    const char *pat = case_sensitive ? atom->pattern : atom->folded_pattern;
    size_t pat_len = strlen(pat);

    const char *folded_name = (arena->folded_slab.base && arena->folded_len)
        ? (arena->folded_slab.base + arena->folded_offset[id])
        : raw_name;
    uint16_t folded_len = (arena->folded_len) ? arena->folded_len[id] : raw_len;

    bool check_raw_first = case_sensitive || velo_is_ascii_only(raw_name, raw_len);
    const char *name_to_use = check_raw_first ? raw_name : folded_name;
    size_t len_to_use = check_raw_first ? raw_len : folded_len;

    if (atom->mode == VELO_ATOM_FUZZY) {
        int32_t s = velo_sw_score_scalar(
            name_to_use, len_to_use, pat, pat_len, case_sensitive, true,
            out_positions, out_pos_count);
        if (s != VELO_SW_NO_MATCH) {
            if (out_score) *out_score = s;
            return true;
        }
        /* Try full path if pattern wasn't solely in basename */
        char path_buf[2048];
        size_t plen = velo_arena_get_path(arena, id, path_buf, sizeof(path_buf));
        if (plen > 0) {
            if (!case_sensitive && !velo_is_ascii_only(path_buf, plen)) {
                char fold_path[2048];
                size_t fplen = velo_fold_nfc_utf8(path_buf, plen, fold_path, sizeof(fold_path));
                s = velo_sw_score_scalar(
                    fold_path, fplen, pat, pat_len, false, false, NULL, NULL);
            } else {
                s = velo_sw_score_scalar(
                    path_buf, plen, pat, pat_len, case_sensitive, false, NULL, NULL);
            }
            if (s != VELO_SW_NO_MATCH) {
                if (out_pos_count) *out_pos_count = 0;
                if (out_score) *out_score = s;
                return true;
            }
        }
        if (typo_tolerance && velo_damerau_levenshtein_1_match(
                name_to_use, len_to_use, pat, pat_len, case_sensitive)) {
            int32_t typo_s = (int32_t)pat_len * (int32_t)VELO_SW_MATCH - 18 + VELO_SW_BASENAME_BOOST;
            if (typo_s < 1) typo_s = 1;
            if (out_score) *out_score = typo_s;
            return true;
        }
        return false;
    }

    int32_t s = velo_score_exact_prefix_suffix(
        name_to_use, len_to_use, pat, pat_len, atom->mode, case_sensitive, true,
        out_positions, out_pos_count);
    if (s != VELO_SW_NO_MATCH) {
        if (out_score) *out_score = s;
        return true;
    }

    if (atom->mode == VELO_ATOM_EXACT) {
        char path_buf[2048];
        size_t plen = velo_arena_get_path(arena, id, path_buf, sizeof(path_buf));
        if (plen > 0) {
            if (!case_sensitive && !velo_is_ascii_only(path_buf, plen)) {
                char fold_path[2048];
                size_t fplen = velo_fold_nfc_utf8(path_buf, plen, fold_path, sizeof(fold_path));
                s = velo_score_exact_prefix_suffix(
                    fold_path, fplen, pat, pat_len, atom->mode, false, false, NULL, NULL);
            } else {
                s = velo_score_exact_prefix_suffix(
                    path_buf, plen, pat, pat_len, atom->mode, case_sensitive, false, NULL, NULL);
            }
            if (s != VELO_SW_NO_MATCH) {
                if (out_pos_count) *out_pos_count = 0;
                if (out_score) *out_score = s;
                return true;
            }
        }
    }

    return false;
}

static void velo_score_survivor_range(
    const VeloArena *arena,
    const VeloParsedQuery *query,
    const uint32_t *survivors,
    size_t start,
    size_t end,
    size_t primary_fuzzy_idx,
    VeloHeapItem *heap,
    size_t *heap_count,
    size_t max_results
) {
    bool case_sens = query ? query->smart_case_sensitive : false;
    bool typo_tol = query ? query->typo_tolerance : false;
    size_t atom_count = query ? query->atom_count : 0;

    if (primary_fuzzy_idx == SIZE_MAX) {
        for (size_t idx = start; idx < end; idx++) {
            VeloNodeID id = survivors[idx];
            bool ok = true;
            int32_t total = 0;

            for (size_t a = 0; a < atom_count; a++) {
                const VeloQueryAtom *atom = &query->atoms[a];
                if (atom->negated) {
                    if (velo_atom_matches_node(arena, id, atom, case_sens, false, NULL, NULL, NULL)) {
                        ok = false;
                        break;
                    }
                } else {
                    int32_t s = 0;
                    if (!velo_atom_matches_node(arena, id, atom, case_sens, typo_tol, &s, NULL, NULL)) {
                        ok = false;
                        break;
                    }
                    total += s;
                }
            }
            if (!ok) continue;

            float frec = arena->frecency[id];
            if (frec < 0.0f) frec = 0.0f;
            float fboost = frec * 4.0f;
            if (fboost > 32.0f) fboost = 32.0f;
            total += (int32_t)fboost;

            velo_heap_push(heap, heap_count, max_results, (VeloHeapItem){
                .node_id = id,
                .score = total,
                .name_len = arena->name_len[id]
            });
        }
        return;
    }

    /* Batch Stage 1 survivors in groups of 8 into velo_sw_score_neon_batch8 */
    const VeloQueryAtom *prim = &query->atoms[primary_fuzzy_idx];
    const char *prim_pat = case_sens ? prim->pattern : prim->folded_pattern;
    size_t prim_pat_len = strlen(prim_pat);

    for (size_t base = start; base < end; base += 8u) {
        size_t batch_n = (end - base < 8u) ? (end - base) : 8u;
        const char *cands[8] = {NULL};
        uint16_t clens[8] = {0};
        VeloNodeID ids[8] = {0};
        bool pre_ok[8] = {false};

        for (size_t k = 0; k < batch_n; k++) {
            VeloNodeID id = survivors[base + k];
            ids[k] = id;

            /* Check negated atoms first */
            bool ok = true;
            for (size_t a = 0; a < atom_count; a++) {
                if (query->atoms[a].negated) {
                    if (velo_atom_matches_node(
                            arena, id, &query->atoms[a], case_sens, false, NULL, NULL, NULL)) {
                        ok = false;
                        break;
                    }
                }
            }
            pre_ok[k] = ok;
            if (!ok) continue;

            const char *raw_name = arena->name_slab.base + arena->name_offset[id];
            uint16_t raw_len = arena->name_len[id];
            if (case_sens || velo_is_ascii_only(raw_name, raw_len) ||
                !arena->folded_slab.base || !arena->folded_len) {
                cands[k] = raw_name;
                clens[k] = raw_len;
            } else {
                cands[k] = arena->folded_slab.base + arena->folded_offset[id];
                clens[k] = arena->folded_len[id];
            }
        }

        int32_t batch_scores[8];
        velo_sw_score_neon_batch8(cands, clens, prim_pat, prim_pat_len, case_sens, batch_scores);

        for (size_t k = 0; k < batch_n; k++) {
            if (!pre_ok[k]) continue;
            VeloNodeID id = ids[k];
            int32_t prim_score = batch_scores[k];

            if (prim_score != VELO_SW_NO_MATCH) {
                prim_score += VELO_SW_BASENAME_BOOST;
            } else {
                /* Fallback to full-path match and/or 1-edit typo tolerance */
                if (!velo_atom_matches_node(
                        arena, id, prim, case_sens, typo_tol, &prim_score, NULL, NULL)) {
                    continue;
                }
            }

            int32_t total = prim_score;
            bool ok = true;
            for (size_t a = 0; a < atom_count; a++) {
                if (a == primary_fuzzy_idx || query->atoms[a].negated) continue;
                int32_t s = 0;
                if (!velo_atom_matches_node(
                        arena, id, &query->atoms[a], case_sens, typo_tol, &s, NULL, NULL)) {
                    ok = false;
                    break;
                }
                total += s;
            }
            if (!ok) continue;

            float frec = arena->frecency[id];
            if (frec < 0.0f) frec = 0.0f;
            float fboost = frec * 4.0f;
            if (fboost > 32.0f) fboost = 32.0f;
            total += (int32_t)fboost;

            velo_heap_push(heap, heap_count, max_results, (VeloHeapItem){
                .node_id = id,
                .score = total,
                .name_len = arena->name_len[id]
            });
        }
    }
}

/* =========================================================================
 * Public Search Entry Point
 * ========================================================================= */

int velo_fuzzy_search(
    const VeloArena *arena,
    const VeloParsedQuery *query,
    VeloNodeID scope_parent_id,
    size_t max_results,
    VeloFuzzyResults *out_results
) {
    if (!out_results) return -EINVAL;
    memset(out_results, 0, sizeof(*out_results));

    if (!arena || arena->magic != VELO_ARENA_MAGIC) {
        return -EINVAL;
    }

    uint64_t t_start = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);

    if (max_results == 0) {
        uint64_t t_end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        out_results->elapsed_ms = (double)(t_end - t_start) / 1e6;
        return 0;
    }

    pthread_rwlock_rdlock((pthread_rwlock_t *)&arena->rwlock);

    uint32_t n_nodes = arena->count;
    if (n_nodes == 0) {
        pthread_rwlock_unlock((pthread_rwlock_t *)&arena->rwlock);
        uint64_t t_end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        out_results->elapsed_ms = (double)(t_end - t_start) / 1e6;
        return 0;
    }

    /* Build combined Stage 1 NEON Bloom64 mask from positive atoms */
    uint64_t query_mask = 0;
    if (query && !query->typo_tolerance) {
        for (size_t a = 0; a < query->atom_count; a++) {
            const VeloQueryAtom *atom = &query->atoms[a];
            if (atom->negated) continue;
            /* Skip bloom mask for atoms containing '/' since path_bloom64 ORs parent|name */
            if (atom->folded_pattern && strchr(atom->folded_pattern, '/') == NULL) {
                query_mask |= atom->bloom64;
            }
        }
    }

    uint32_t *stage1_ids = (uint32_t *)malloc((size_t)n_nodes * sizeof(uint32_t));
    if (!stage1_ids) {
        pthread_rwlock_unlock((pthread_rwlock_t *)&arena->rwlock);
        return -ENOMEM;
    }

    size_t stage1_count = velo_stage1_neon(
        arena->path_bloom64,
        arena->flags,
        n_nodes,
        query_mask,
        stage1_ids,
        (size_t)n_nodes
    );
    out_results->stage1_survivors = stage1_count;

    /* Apply subtree scope + structured metadata filters in-place on stage1_ids */
    uint8_t *scope_cache = NULL;
    if (scope_parent_id != VELO_NODE_INVALID) {
        scope_cache = (uint8_t *)calloc((size_t)n_nodes, sizeof(uint8_t));
        if (!scope_cache) {
            free(stage1_ids);
            pthread_rwlock_unlock((pthread_rwlock_t *)&arena->rwlock);
            return -ENOMEM;
        }
    }

    size_t filtered_count = 0;
    for (size_t i = 0; i < stage1_count; i++) {
        VeloNodeID id = stage1_ids[i];
        if (scope_cache && !velo_node_in_scope(arena, id, scope_parent_id, scope_cache)) {
            continue;
        }
        if (!velo_passes_filters(arena, id, query)) {
            continue;
        }
        stage1_ids[filtered_count++] = id;
    }
    free(scope_cache);

    if (filtered_count == 0) {
        free(stage1_ids);
        pthread_rwlock_unlock((pthread_rwlock_t *)&arena->rwlock);
        uint64_t t_end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
        out_results->elapsed_ms = (double)(t_end - t_start) / 1e6;
        return 0;
    }

    /* Pick primary positive fuzzy atom for NEON batch8 acceleration */
    size_t primary_fuzzy_idx = SIZE_MAX;
    if (query) {
        for (size_t a = 0; a < query->atom_count; a++) {
            if (!query->atoms[a].negated && query->atoms[a].mode == VELO_ATOM_FUZZY) {
                primary_fuzzy_idx = a;
                break;
            }
        }
    }

    VeloHeapItem *final_heap = (VeloHeapItem *)malloc(max_results * sizeof(VeloHeapItem));
    if (!final_heap) {
        free(stage1_ids);
        pthread_rwlock_unlock((pthread_rwlock_t *)&arena->rwlock);
        return -ENOMEM;
    }
    size_t final_count = 0;

    if (filtered_count < 2048u) {
        velo_score_survivor_range(
            arena, query, stage1_ids, 0, filtered_count, primary_fuzzy_idx,
            final_heap, &final_count, max_results);
    } else {
        const size_t n_workers = 8u;
        VeloHeapItem *worker_heaps[8] = {0};
        size_t worker_counts[8] = {0};
        bool ok_alloc = true;
        for (size_t w = 0; w < n_workers; w++) {
            worker_heaps[w] = (VeloHeapItem *)malloc(max_results * sizeof(VeloHeapItem));
            if (!worker_heaps[w]) {
                ok_alloc = false;
                break;
            }
        }

        if (!ok_alloc) {
            for (size_t w = 0; w < n_workers; w++) free(worker_heaps[w]);
            velo_score_survivor_range(
                arena, query, stage1_ids, 0, filtered_count, primary_fuzzy_idx,
                final_heap, &final_count, max_results);
        } else {
            size_t chunk = (filtered_count / n_workers) & ~7u;
            if (chunk == 0) chunk = filtered_count / n_workers;

            VeloHeapItem **wh_ptr = worker_heaps;
            size_t *wc_ptr = worker_counts;

            dispatch_apply(n_workers, DISPATCH_APPLY_AUTO, ^(size_t w) {
                size_t s = w * chunk;
                size_t e = (w + 1u == n_workers) ? filtered_count : (s + chunk);
                if (s < e) {
                    velo_score_survivor_range(
                        arena, query, stage1_ids, s, e, primary_fuzzy_idx,
                        wh_ptr[w], &wc_ptr[w], max_results);
                }
            });

            for (size_t w = 0; w < n_workers; w++) {
                for (size_t k = 0; k < worker_counts[w]; k++) {
                    velo_heap_push(final_heap, &final_count, max_results, worker_heaps[w][k]);
                }
                free(worker_heaps[w]);
            }
        }
    }

    free(stage1_ids);

    if (final_count > 0) {
        qsort(final_heap, final_count, sizeof(VeloHeapItem), velo_cmp_desc);

        out_results->matches = (VeloFuzzyMatch *)calloc(final_count, sizeof(VeloFuzzyMatch));
        if (!out_results->matches) {
            free(final_heap);
            pthread_rwlock_unlock((pthread_rwlock_t *)&arena->rwlock);
            return -ENOMEM;
        }
        out_results->count = final_count;

        /* Extract exact highlight match_positions for top K winners */
        size_t highlight_atom_idx = primary_fuzzy_idx;
        if (highlight_atom_idx == SIZE_MAX && query) {
            for (size_t a = 0; a < query->atom_count; a++) {
                if (!query->atoms[a].negated) {
                    highlight_atom_idx = a;
                    break;
                }
            }
        }

        bool case_sens = query ? query->smart_case_sensitive : false;
        for (size_t i = 0; i < final_count; i++) {
            VeloFuzzyMatch *m = &out_results->matches[i];
            m->node_id = final_heap[i].node_id;
            m->score = final_heap[i].score;
            m->match_count = 0;

            if (highlight_atom_idx != SIZE_MAX) {
                const VeloQueryAtom *atom = &query->atoms[highlight_atom_idx];
                int32_t dummy_score = 0;
                velo_atom_matches_node(
                    arena,
                    m->node_id,
                    atom,
                    case_sens,
                    false,
                    &dummy_score,
                    m->match_positions,
                    &m->match_count
                );
                /* Clamp offsets to raw basename length if folded differed */
                uint16_t raw_len = arena->name_len[m->node_id];
                uint16_t valid_cnt = 0;
                for (uint16_t p = 0; p < m->match_count; p++) {
                    if (m->match_positions[p] < raw_len) {
                        m->match_positions[valid_cnt++] = m->match_positions[p];
                    }
                }
                m->match_count = valid_cnt;
            }
        }
    }

    free(final_heap);
    pthread_rwlock_unlock((pthread_rwlock_t *)&arena->rwlock);

    uint64_t t_end = clock_gettime_nsec_np(CLOCK_UPTIME_RAW);
    out_results->elapsed_ms = (double)(t_end - t_start) / 1e6;
    return 0;
}

void velo_fuzzy_results_free(VeloFuzzyResults *results) {
    if (!results) return;
    free(results->matches);
    memset(results, 0, sizeof(*results));
}
