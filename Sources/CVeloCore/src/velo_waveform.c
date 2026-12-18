#include "../include/velocore_abi.h"
#include "velo_internal.h"

#include <arm_neon.h>
#include <errno.h>
#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

int velo_waveform_compute_pcm(
    const float *samples,
    size_t sample_count,
    size_t buckets,
    VeloWaveformData *out_data
) {
    if (!out_data) return -EINVAL;
    memset(out_data, 0, sizeof(*out_data));
    if (buckets == 0) return -EINVAL;

    float *peaks = (float *)calloc(buckets, sizeof(float));
    float *rms = (float *)calloc(buckets, sizeof(float));
    if (!peaks || !rms) {
        free(peaks);
        free(rms);
        return -ENOMEM;
    }

    out_data->peaks = peaks;
    out_data->rms = rms;
    out_data->bucket_count = buckets;
    out_data->peak_dbfs = -120.0f;

    if (!samples || sample_count == 0) {
        return 0;
    }

    float global_peak = 0.0f;

    for (size_t b = 0; b < buckets; b++) {
        size_t start = (b * sample_count) / buckets;
        size_t end = ((b + 1u) * sample_count) / buckets;
        if (end <= start && start < sample_count) {
            end = start + 1u;
        }
        if (start >= sample_count) {
            peaks[b] = 0.0f;
            rms[b] = 0.0f;
            continue;
        }
        if (end > sample_count) {
            end = sample_count;
        }

        size_t n = end - start;
        const float *ptr = samples + start;
        size_t i = 0;

        float32x4_t vmax_vec = vdupq_n_f32(0.0f);
        float32x4_t vsum_sq = vdupq_n_f32(0.0f);

        while (i + 4u <= n) {
            float32x4_t v = vld1q_f32(ptr + i);
            float32x4_t av = vabsq_f32(v);
            vmax_vec = vmaxq_f32(vmax_vec, av);
            float32x4_t sq = vmulq_f32(v, v);
            vsum_sq = vaddq_f32(vsum_sq, sq);
            i += 4u;
        }

        float bucket_peak = vmaxvq_f32(vmax_vec);
        float sum_sq = vaddvq_f32(vsum_sq);

        while (i < n) {
            float v = ptr[i];
            float av = fabsf(v);
            if (av > bucket_peak) bucket_peak = av;
            sum_sq += v * v;
            i++;
        }

        peaks[b] = bucket_peak;
        rms[b] = sqrtf(sum_sq / (float)n);
        if (bucket_peak > global_peak) {
            global_peak = bucket_peak;
        }
    }

    if (global_peak > 1e-6f) {
        out_data->peak_dbfs = 20.0f * log10f(global_peak);
    }
    return 0;
}

void velo_waveform_free(VeloWaveformData *data) {
    if (!data) return;
    free(data->peaks);
    free(data->rms);
    memset(data, 0, sizeof(*data));
}

void velo_histogram_compute_rgba(
    const uint8_t *rgba,
    size_t pixel_count,
    VeloHistogramData *out_hist
) {
    if (!out_hist) return;
    memset(out_hist, 0, sizeof(*out_hist));
    if (!rgba || pixel_count == 0) return;

    out_hist->pixel_count = (pixel_count > UINT32_MAX) ? UINT32_MAX : (uint32_t)pixel_count;

    size_t i = 0;
    uint16x8_t c_r = vdupq_n_u16(77u);
    uint16x8_t c_g = vdupq_n_u16(150u);
    uint16x8_t c_b = vdupq_n_u16(29u);
    uint16x8_t c_half = vdupq_n_u16(128u);

    while (i + 8u <= pixel_count) {
        uint8x8x4_t px = vld4_u8(rgba + i * 4u);
        uint16x8_t r16 = vmovl_u8(px.val[0]);
        uint16x8_t g16 = vmovl_u8(px.val[1]);
        uint16x8_t b16 = vmovl_u8(px.val[2]);

        uint16x8_t y16 = vmlaq_u16(c_half, r16, c_r);
        y16 = vmlaq_u16(y16, g16, c_g);
        y16 = vmlaq_u16(y16, b16, c_b);
        uint8x8_t y8 = vshrn_n_u16(y16, 8);

        uint8_t r_arr[8], g_arr[8], b_arr[8], y_arr[8];
        vst1_u8(r_arr, px.val[0]);
        vst1_u8(g_arr, px.val[1]);
        vst1_u8(b_arr, px.val[2]);
        vst1_u8(y_arr, y8);

        for (int k = 0; k < 8; k++) {
            out_hist->r[r_arr[k]]++;
            out_hist->g[g_arr[k]]++;
            out_hist->b[b_arr[k]]++;
            out_hist->luma[y_arr[k]]++;
        }
        i += 8u;
    }

    while (i < pixel_count) {
        uint8_t r = rgba[i * 4u + 0u];
        uint8_t g = rgba[i * 4u + 1u];
        uint8_t b = rgba[i * 4u + 2u];
        uint32_t y = (77u * (uint32_t)r + 150u * (uint32_t)g + 29u * (uint32_t)b + 128u) >> 8;
        if (y > 255u) y = 255u;
        out_hist->r[r]++;
        out_hist->g[g]++;
        out_hist->b[b]++;
        out_hist->luma[y]++;
        i++;
    }
}
