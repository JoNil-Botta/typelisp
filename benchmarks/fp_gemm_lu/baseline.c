/* benchmarks/fp_gemm_lu/baseline.c - clang C baseline for fp_gemm_lu.
 *
 * Equivalent to benchmarks/fp_gemm_lu/bench.tl: allocates n x n double
 * matrices A, B, C, LU and n-element vectors b, y, x, piv. Each round computes
 * a tile-16 blocked C += A * B GEMM, shifts C into a row-permuted strictly
 * diagonally dominant linear system and copies it into LU, runs in-place
 * partial-pivoting LU factorization P * C = L * U and triangular solves
 * L * y = P * b, U * x = y, asserts max_i |(C * x)_i - b_i| < 1e-9, and folds
 * IEEE-754 binary64 bit patterns of x and diag(C) into a wrapping FNV-1a hash.
 */
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#pragma STDC FP_CONTRACT OFF

#define FG_HASH_BASIS 0xcbf29ce484222325ULL
#define FG_HASH_PRIME 1099511628211ULL
#define FG_TILE 16

static uint64_t fg_mix(uint64_t h, uint64_t v) {
    return (h ^ v) * FG_HASH_PRIME;
}

static double fg_abs(double x) {
    return x < 0.0 ? -x : x;
}

static int64_t fg_min(int64_t a, int64_t b) {
    return a < b ? a : b;
}

static uint64_t fg_f64_bits(double x) {
    uint64_t bits = 0;
    memcpy(&bits, &x, sizeof bits);
    return bits;
}

static void fg_init(double *a, double *b_mat, double *rhs, int64_t n) {
    for (int64_t i = 0; i < n; i++) {
        int64_t row = i * n;
        rhs[i] = (double)(((i * 17 + 29) % 81) - 40) * 0.025;
        for (int64_t j = 0; j < n; j++) {
            a[row + j] = (double)(((i * 31 + j * 13 + 7) % 101) - 50) * 0.005;
            b_mat[row + j] = (double)(((i * 19 + j * 23 + 11) % 97) - 48) * 0.005;
        }
    }
}

static void fg_gemm_blocked(const double *a, const double *b_mat, double *c, int64_t n) {
    int64_t total = n * n;
    for (int64_t idx = 0; idx < total; idx++) {
        c[idx] = 0.0;
    }
    for (int64_t ii = 0; ii < n; ii += FG_TILE) {
        int64_t i_end = fg_min(ii + FG_TILE, n);
        for (int64_t kk = 0; kk < n; kk += FG_TILE) {
            int64_t k_end = fg_min(kk + FG_TILE, n);
            for (int64_t jj = 0; jj < n; jj += FG_TILE) {
                int64_t j_end = fg_min(jj + FG_TILE, n);
                for (int64_t i = ii; i < i_end; i++) {
                    int64_t row_i = i * n;
                    for (int64_t k = kk; k < k_end; k++) {
                        double aik = a[row_i + k];
                        int64_t row_k = k * n;
                        for (int64_t j = jj; j < j_end; j++) {
                            int64_t cj = row_i + j;
                            c[cj] = c[cj] + (aik * b_mat[row_k + j]);
                        }
                    }
                }
            }
        }
    }
}

static void fg_prepare_system(double *c, double *lu, int64_t n) {
    for (int64_t i = 0; i < n; i++) {
        int64_t row = i * n;
        double row_sum = 0.0;
        for (int64_t j = 0; j < n; j++) {
            if (j != i) {
                row_sum = row_sum + fg_abs(c[row + j]);
            }
        }
        c[row + i] = (row_sum + 4.0) + (0.125 * c[row + i]);
    }
    int64_t pairs = n / 4;
    for (int64_t p = 0; p < pairs; p++) {
        int64_t r0 = (p * 2) * n;
        int64_t r1 = r0 + n;
        for (int64_t j = 0; j < n; j++) {
            double tmp = c[r0 + j];
            c[r0 + j] = c[r1 + j];
            c[r1 + j] = tmp;
        }
    }
    int64_t total = n * n;
    for (int64_t idx = 0; idx < total; idx++) {
        lu[idx] = c[idx];
    }
}

static void fg_lu_factor(double *lu, int64_t *piv, int64_t n) {
    for (int64_t i = 0; i < n; i++) {
        piv[i] = i;
    }
    for (int64_t k = 0; k < n; k++) {
        int64_t piv_row = k;
        double max_val = fg_abs(lu[k * n + k]);
        for (int64_t r = k + 1; r < n; r++) {
            double cand = fg_abs(lu[r * n + k]);
            if (cand > max_val) {
                max_val = cand;
                piv_row = r;
            }
        }
        if (max_val < 1.0e-12) {
            fprintf(stderr, "fp_gemm_lu: singular pivot\n");
            abort();
        }
        if (piv_row != k) {
            int64_t tmp_p = piv[k];
            piv[k] = piv[piv_row];
            piv[piv_row] = tmp_p;
            int64_t row_k = k * n;
            int64_t row_p = piv_row * n;
            for (int64_t col = 0; col < n; col++) {
                double tmp_v = lu[row_k + col];
                lu[row_k + col] = lu[row_p + col];
                lu[row_p + col] = tmp_v;
            }
        }
        int64_t row_k = k * n;
        double diag = lu[row_k + k];
        for (int64_t ir = k + 1; ir < n; ir++) {
            int64_t row_i = ir * n;
            double factor = lu[row_i + k] / diag;
            lu[row_i + k] = factor;
            for (int64_t j = k + 1; j < n; j++) {
                int64_t ij = row_i + j;
                lu[ij] = lu[ij] - (factor * lu[row_k + j]);
            }
        }
    }
}

static void fg_lu_solve(
    const double *lu,
    const int64_t *piv,
    const double *rhs,
    double *y,
    double *x,
    int64_t n
) {
    for (int64_t i = 0; i < n; i++) {
        int64_t row_i = i * n;
        double sum = rhs[piv[i]];
        for (int64_t j = 0; j < i; j++) {
            sum = sum - (lu[row_i + j] * y[j]);
        }
        y[i] = sum;
    }
    for (int64_t i = n - 1; i >= 0; i--) {
        int64_t row_i = i * n;
        double sum = y[i];
        for (int64_t j = i + 1; j < n; j++) {
            sum = sum - (lu[row_i + j] * x[j]);
        }
        x[i] = sum / lu[row_i + i];
    }
}

static uint64_t fg_check_and_feedback(
    double *a,
    double *b_mat,
    const double *c,
    double *rhs,
    const double *x,
    int64_t n,
    int64_t round,
    uint64_t acc
) {
    double max_res = 0.0;
    for (int64_t i = 0; i < n; i++) {
        int64_t row_i = i * n;
        double sum = 0.0;
        for (int64_t j = 0; j < n; j++) {
            sum = sum + (c[row_i + j] * x[j]);
        }
        double res = fg_abs(sum - rhs[i]);
        if (!(res <= max_res)) {
            max_res = res;
        }
    }
    if (!(max_res < 1.0e-9)) {
        fprintf(stderr, "fp_gemm_lu: residual exceeded 1e-9\n");
        abort();
    }
    uint64_t h = acc;
    for (int64_t k = 0; k < n; k++) {
        double xk = x[k];
        double x_next = x[(k + 1) % n];
        int64_t col = (k + round) % n;
        int64_t a_idx = k * n + col;
        int64_t b_idx = col * n + k;
        double bias = (double)(((k + round) % 17) - 8) * 0.01;
        h = fg_mix(h, fg_f64_bits(xk));
        h = fg_mix(h, fg_f64_bits(c[k * n + k]));
        rhs[k] = ((0.5 * rhs[k]) + (0.5 * x_next)) + bias;
        a[a_idx] = (0.5 * a[a_idx]) + (0.125 * xk);
        b_mat[b_idx] = (0.5 * b_mat[b_idx]) - (0.125 * xk);
    }
    return h;
}

static uint64_t fg_bench(int64_t n, int64_t rounds) {
    int64_t total = n * n;
    double *a = (double *)calloc((size_t)total, sizeof(double));
    double *b_mat = (double *)calloc((size_t)total, sizeof(double));
    double *c = (double *)calloc((size_t)total, sizeof(double));
    double *lu = (double *)calloc((size_t)total, sizeof(double));
    double *rhs = (double *)calloc((size_t)n, sizeof(double));
    double *y = (double *)calloc((size_t)n, sizeof(double));
    double *x = (double *)calloc((size_t)n, sizeof(double));
    int64_t *piv = (int64_t *)calloc((size_t)n, sizeof(int64_t));
    if (!a || !b_mat || !c || !lu || !rhs || !y || !x || !piv) abort();

    fg_init(a, b_mat, rhs, n);
    uint64_t acc = FG_HASH_BASIS;
    for (int64_t round = 0; round < rounds; round++) {
        fg_gemm_blocked(a, b_mat, c, n);
        fg_prepare_system(c, lu, n);
        fg_lu_factor(lu, piv, n);
        fg_lu_solve(lu, piv, rhs, y, x, n);
        acc = fg_check_and_feedback(a, b_mat, c, rhs, x, n, round, acc);
    }

    free(a);
    free(b_mat);
    free(c);
    free(lu);
    free(rhs);
    free(y);
    free(x);
    free(piv);
    return acc;
}

int main(int argc, char **argv) {
    int64_t n = argc > 1 ? strtoll(argv[1], 0, 10) : 0;
    int64_t rounds = argc > 2 ? strtoll(argv[2], 0, 10) : 0;
    printf("%" PRIu64 "\n", fg_bench(n, rounds));
    return 0;
}
