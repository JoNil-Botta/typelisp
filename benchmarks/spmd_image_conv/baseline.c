/* benchmarks/spmd_image_conv/baseline.c - clang C baseline for spmd_image_conv.
 *
 * Equivalent to benchmarks/spmd_image_conv/bench.tl: runs repeated passes of a
 * 5-tap separable 2D Gaussian blur (exact dyadic weights 0.0625, 0.25, 0.375,
 * 0.25, 0.0625), 3x3 Sobel gradient magnitude sqrtf(gx*gx + gy*gy), and a
 * bounded contractive feedback re-seed over a 256x256 float image (~768 KB
 * across three primary planes).
 *
 * Portable C11 with FP contraction disabled so IEEE-754 binary32 bits match
 * TypeLisp scalar/SSE2/AVX2 builds identically; hw_sqrtf lowers directly to
 * hardware sqrtss/sqrtps/vsqrtps without linking -lm at any opt level (-O0..-O2)
 * on Linux or Windows.
 */
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#if defined(__has_builtin)
#define SPIC_HAS_BUILTIN(x) __has_builtin(x)
#else
#define SPIC_HAS_BUILTIN(x) 0
#endif

#if !SPIC_HAS_BUILTIN(__builtin_elementwise_sqrt)
#if defined(__SSE__) || defined(_M_X64) || defined(_M_AMD64)
#include <xmmintrin.h>
#else
#include <math.h>
#endif
#endif

#pragma STDC FP_CONTRACT OFF

static inline float hw_sqrtf(float x) {
#if SPIC_HAS_BUILTIN(__builtin_elementwise_sqrt)
    return __builtin_elementwise_sqrt(x);
#elif defined(__SSE__) || defined(_M_X64) || defined(_M_AMD64)
    return _mm_cvtss_f32(_mm_sqrt_ss(_mm_set_ss(x)));
#else
    return sqrtf(x);
#endif
}

#define IMG_WIDTH 256
#define IMG_HEIGHT 256
#define IMG_PIXELS (IMG_WIDTH * IMG_HEIGHT)
#define BASE_PASSES 59

#define FNV_BASIS 0xcbf29ce484222325ULL
#define FNV_PRIME 1099511628211ULL

static uint64_t fnv_mix(uint64_t h, uint64_t v) {
    return (h ^ v) * FNV_PRIME;
}

static void init_image(float *img) {
    for (int64_t y = 0; y < IMG_HEIGHT; y++) {
        int64_t row_base = y * IMG_WIDTH;
        int in_y_box = (y >= 48) && (y < 208);
        for (int64_t x = 0; x < IMG_WIDTH; x++) {
            int64_t tex_int = ((y * 17) + (x * 31) + ((y ^ x) & 31)) & 255;
            float base = (float)tex_int * 0.25f;
            float edge = (in_y_box && (x >= 48) && (x < 208)) ? 64.0f : 0.0f;
            float diag = (((x + y) & 63) < 16) ? 32.0f : 0.0f;
            img[row_base + x] = (base + edge) + diag;
        }
    }
}

static void conv_horiz_5tap(const float *restrict src, float *restrict dst) {
    const float w0 = 0.0625f;
    const float w1 = 0.25f;
    const float w2 = 0.375f;
    for (int64_t y = 0; y < IMG_HEIGHT; y++) {
        int64_t base = y * IMG_WIDTH;
        dst[base] = src[base];
        dst[base + 1] = src[base + 1];
        for (int64_t x = 2; x < IMG_WIDTH - 2; x++) {
            int64_t idx = base + x;
            float s01 = (w0 * src[idx - 2]) + (w1 * src[idx - 1]);
            float s012 = s01 + (w2 * src[idx]);
            float s34 = (w1 * src[idx + 1]) + (w0 * src[idx + 2]);
            dst[idx] = s012 + s34;
        }
        dst[base + IMG_WIDTH - 2] = src[base + IMG_WIDTH - 2];
        dst[base + IMG_WIDTH - 1] = src[base + IMG_WIDTH - 1];
    }
}

static void conv_vert_5tap(const float *restrict src, float *restrict dst) {
    const float w0 = 0.0625f;
    const float w1 = 0.25f;
    const float w2 = 0.375f;
    memcpy(dst, src, (size_t)(2 * IMG_WIDTH) * sizeof(float));
    for (int64_t y = 2; y < IMG_HEIGHT - 2; y++) {
        int64_t r0 = (y - 2) * IMG_WIDTH;
        int64_t r1 = (y - 1) * IMG_WIDTH;
        int64_t r2 = y * IMG_WIDTH;
        int64_t r3 = (y + 1) * IMG_WIDTH;
        int64_t r4 = (y + 2) * IMG_WIDTH;
        for (int64_t x = 0; x < IMG_WIDTH; x++) {
            float s01 = (w0 * src[r0 + x]) + (w1 * src[r1 + x]);
            float s012 = s01 + (w2 * src[r2 + x]);
            float s34 = (w1 * src[r3 + x]) + (w0 * src[r4 + x]);
            dst[r2 + x] = s012 + s34;
        }
    }
    memcpy(dst + ((IMG_HEIGHT - 2) * IMG_WIDTH),
           src + ((IMG_HEIGHT - 2) * IMG_WIDTH),
           (size_t)(2 * IMG_WIDTH) * sizeof(float));
}

static void sobel_mag(const float *restrict src, float *restrict out) {
    memset(out, 0, (size_t)IMG_WIDTH * sizeof(float));
    for (int64_t y = 1; y < IMG_HEIGHT - 1; y++) {
        int64_t r0 = (y - 1) * IMG_WIDTH;
        int64_t r1 = y * IMG_WIDTH;
        int64_t r2 = (y + 1) * IMG_WIDTH;
        out[r1] = 0.0f;
        out[r1 + IMG_WIDTH - 1] = 0.0f;
        for (int64_t x = 1; x < IMG_WIDTH - 1; x++) {
            float tl = src[r0 + x - 1];
            float tc = src[r0 + x];
            float tr = src[r0 + x + 1];
            float ml = src[r1 + x - 1];
            float mr = src[r1 + x + 1];
            float bl = src[r2 + x - 1];
            float bc = src[r2 + x];
            float br = src[r2 + x + 1];
            float gx = ((tr - tl) + (2.0f * (mr - ml))) + (br - bl);
            float gy = ((bl - tl) + (2.0f * (bc - tc))) + (br - tr);
            float energy = (gx * gx) + (gy * gy);
            out[r1 + x] = hw_sqrtf(energy);
        }
    }
    memset(out + ((IMG_HEIGHT - 1) * IMG_WIDTH), 0,
           (size_t)IMG_WIDTH * sizeof(float));
}

static void feedback_step(const float *restrict blur,
                          const float *restrict mag,
                          float *restrict next,
                          float bias) {
    for (int64_t i = 0; i < IMG_PIXELS; i++) {
        next[i] = ((0.5f * blur[i]) + (0.0625f * mag[i])) + bias;
    }
}

static void run_pass(float *restrict in_buf,
                     float *restrict scratch,
                     float *restrict out,
                     int64_t pass_idx,
                     int has_next) {
    conv_horiz_5tap(in_buf, scratch);
    conv_vert_5tap(scratch, in_buf);
    sobel_mag(in_buf, out);
    if (has_next) {
        float bias = (float)((pass_idx & 7) + 1) * 0.0625f;
        feedback_step(in_buf, out, scratch, bias);
    }
}

static uint64_t hash_and_verify(const float *out) {
    uint64_t h = FNV_BASIS;
    for (int64_t i = 0; i < IMG_PIXELS; i++) {
        float v = out[i];
        uint32_t bits = 0;
        memcpy(&bits, &v, sizeof bits);
        if (((bits & 0x7F800000u) == 0x7F800000u) || (v < 0.0f)) {
            fprintf(stderr, "spmd_image_conv: non-finite or negative Sobel output\n");
            abort();
        }
        h = fnv_mix(h, (uint64_t)bits);
    }
    return h;
}

int main(int argc, char **argv) {
    (void)argv;
    static float plane_a[IMG_PIXELS];
    static float plane_b[IMG_PIXELS];
    static float plane_out[IMG_PIXELS];

    int64_t passes = (int64_t)BASE_PASSES + (int64_t)argc;
    init_image(plane_a);
    for (int64_t p = 0; p < passes; p++) {
        int has_next = (p + 1) < passes;
        if ((p & 1) == 0) {
            run_pass(plane_a, plane_b, plane_out, p, has_next);
        } else {
            run_pass(plane_b, plane_a, plane_out, p, has_next);
        }
    }

    uint64_t hash = hash_and_verify(plane_out);
    printf("%" PRIu64 "\n", hash);
    return (int)(hash & 127ULL);
}
