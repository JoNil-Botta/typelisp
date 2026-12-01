/* benchmarks/fp_spmv_cg/baseline.c - clang C baseline for fp_spmv_cg.
 *
 * Equivalent to benchmarks/fp_spmv_cg/bench.tl: builds a symmetric positive
 * definite (SPD) 7-point 3D anisotropic diffusion matrix on an nx x ny x nz
 * grid in canonical sorted-column CSR format (row_ptr, col_idx, val) and
 * solves A * x = b over rounds coupled right-hand sides using unpreconditioned
 * Conjugate Gradient (spmv, dot, axpy, xpby). Each round verifies
 * max_i |(A * x)_i - b_i| < 1e-9 via an explicit CSR SpMV, folds the iteration
 * count and IEEE-754 binary64 bit patterns of x into a wrapping 64-bit FNV-1a
 * checksum, and couples x into the next round's right-hand side b.
 */
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#pragma STDC FP_CONTRACT OFF

#define CG_HASH_BASIS 0xcbf29ce484222325ULL
#define CG_HASH_PRIME 1099511628211ULL
#define CG_MAX_ITERS 160
#define CG_TOL_SQ 1.0e-22
#define CG_RES_LIMIT 1.0e-9

static uint64_t cg_mix(uint64_t h, uint64_t v) {
    return (h ^ v) * CG_HASH_PRIME;
}

static double cg_abs(double x) {
    return x < 0.0 ? -x : x;
}

static uint64_t cg_f64_bits(double x) {
    uint64_t bits = 0;
    memcpy(&bits, &x, sizeof bits);
    return bits;
}

static double cg_edge_x(int64_t ix, int64_t iy, int64_t iz) {
    return 0.5 + (0.0625 * (double)((ix * 3 + iy * 5 + iz * 7) % 8));
}

static double cg_edge_y(int64_t ix, int64_t iy, int64_t iz) {
    return 0.5 + (0.0625 * (double)((ix * 7 + iy * 3 + iz * 5) % 8));
}

static double cg_edge_z(int64_t ix, int64_t iy, int64_t iz) {
    return 0.5 + (0.0625 * (double)((ix * 5 + iy * 7 + iz * 3) % 8));
}

static double cg_mass(int64_t ix, int64_t iy, int64_t iz) {
    return 0.75 + (0.0625 * (double)((ix + iy * 3 + iz * 5) % 8));
}

static void cg_build_csr(
    int64_t nx,
    int64_t ny,
    int64_t nz,
    int32_t *row_ptr,
    int32_t *col_idx,
    double *val
) {
    int64_t plane = nx * ny;
    int64_t n = plane * nz;
    int64_t expected_nnz = (7 * n) - (2 * (plane + (ny * nz) + (nz * nx)));
    int64_t nnz = 0;
    for (int64_t iz = 0; iz < nz; iz++) {
        for (int64_t iy = 0; iy < ny; iy++) {
            for (int64_t ix = 0; ix < nx; ix++) {
                int64_t row = (iz * plane) + (iy * nx) + ix;
                double diag = cg_mass(ix, iy, iz);
                row_ptr[row] = (int32_t)nnz;
                if (iz > 0) {
                    double w = cg_edge_z(ix, iy, iz - 1);
                    col_idx[nnz] = (int32_t)(row - plane);
                    val[nnz] = -w;
                    diag = diag + w;
                    nnz++;
                }
                if (iy > 0) {
                    double w = cg_edge_y(ix, iy - 1, iz);
                    col_idx[nnz] = (int32_t)(row - nx);
                    val[nnz] = -w;
                    diag = diag + w;
                    nnz++;
                }
                if (ix > 0) {
                    double w = cg_edge_x(ix - 1, iy, iz);
                    col_idx[nnz] = (int32_t)(row - 1);
                    val[nnz] = -w;
                    diag = diag + w;
                    nnz++;
                }
                int64_t diag_slot = nnz;
                col_idx[nnz] = (int32_t)row;
                val[nnz] = 0.0;
                nnz++;
                if (ix + 1 < nx) {
                    double w = cg_edge_x(ix, iy, iz);
                    col_idx[nnz] = (int32_t)(row + 1);
                    val[nnz] = -w;
                    diag = diag + w;
                    nnz++;
                }
                if (iy + 1 < ny) {
                    double w = cg_edge_y(ix, iy, iz);
                    col_idx[nnz] = (int32_t)(row + nx);
                    val[nnz] = -w;
                    diag = diag + w;
                    nnz++;
                }
                if (iz + 1 < nz) {
                    double w = cg_edge_z(ix, iy, iz);
                    col_idx[nnz] = (int32_t)(row + plane);
                    val[nnz] = -w;
                    diag = diag + w;
                    nnz++;
                }
                val[diag_slot] = diag;
            }
        }
    }
    row_ptr[n] = (int32_t)nnz;
    if (nnz != expected_nnz) {
        fprintf(stderr, "fp_spmv_cg: csr nnz mismatch\n");
        abort();
    }
}

static void cg_init_rhs(double *rhs, int64_t n) {
    for (int64_t i = 0; i < n; i++) {
        rhs[i] = (double)(((i * 19 + 37) % 101) - 50) * 0.025;
    }
}

static void cg_spmv(
    const int32_t *row_ptr,
    const int32_t *col_idx,
    const double *val,
    const double *x,
    double *y,
    int64_t n
) {
    for (int64_t i = 0; i < n; i++) {
        int64_t start = (int64_t)row_ptr[i];
        int64_t end = (int64_t)row_ptr[i + 1];
        double sum = 0.0;
        for (int64_t k = start; k < end; k++) {
            sum = sum + (val[k] * x[(int64_t)col_idx[k]]);
        }
        y[i] = sum;
    }
}

static double cg_dot(const double *a, const double *b, int64_t n) {
    double sum = 0.0;
    for (int64_t i = 0; i < n; i++) {
        sum = sum + (a[i] * b[i]);
    }
    return sum;
}

static void cg_axpy(double *y, const double *x, double alpha, int64_t n) {
    for (int64_t i = 0; i < n; i++) {
        y[i] = y[i] + (alpha * x[i]);
    }
}

static void cg_xpby(double *p, const double *r, double beta, int64_t n) {
    for (int64_t i = 0; i < n; i++) {
        p[i] = r[i] + (beta * p[i]);
    }
}

static int64_t cg_solve(
    const int32_t *row_ptr,
    const int32_t *col_idx,
    const double *val,
    const double *rhs,
    double *x,
    double *r,
    double *p,
    double *ap,
    int64_t n
) {
    for (int64_t i = 0; i < n; i++) {
        double bi = rhs[i];
        x[i] = 0.0;
        r[i] = bi;
        p[i] = bi;
    }
    double rs_old = cg_dot(r, r, n);
    if (rs_old < CG_TOL_SQ) {
        return 0;
    }
    int64_t iters = 0;
    while (iters < CG_MAX_ITERS) {
        cg_spmv(row_ptr, col_idx, val, p, ap, n);
        double p_ap = cg_dot(p, ap, n);
        if (!(p_ap > 0.0)) {
            fprintf(stderr, "fp_spmv_cg: non-positive curvature\n");
            abort();
        }
        double alpha = rs_old / p_ap;
        cg_axpy(x, p, alpha, n);
        cg_axpy(r, ap, -alpha, n);
        double rs_new = cg_dot(r, r, n);
        iters++;
        if (rs_new < CG_TOL_SQ) {
            break;
        }
        double beta = rs_new / rs_old;
        cg_xpby(p, r, beta, n);
        rs_old = rs_new;
    }
    return iters;
}

static uint64_t cg_check_and_feedback(
    const int32_t *row_ptr,
    const int32_t *col_idx,
    const double *val,
    double *rhs,
    const double *x,
    double *ap,
    int64_t n,
    int64_t round,
    int64_t iters,
    uint64_t acc
) {
    cg_spmv(row_ptr, col_idx, val, x, ap, n);
    double max_res = 0.0;
    for (int64_t i = 0; i < n; i++) {
        double res = cg_abs(ap[i] - rhs[i]);
        if (!(res <= max_res)) {
            max_res = res;
        }
    }
    if (iters <= 0 || iters > CG_MAX_ITERS || !(max_res < CG_RES_LIMIT)) {
        fprintf(stderr, "fp_spmv_cg: residual exceeded 1e-9\n");
        abort();
    }
    uint64_t h = cg_mix(acc, (uint64_t)iters);
    for (int64_t k = 0; k < n; k++) {
        double xk = x[k];
        double x_next = x[(k + 1) % n];
        double bias = (double)(((k + (round * 13)) % 23) - 11) * 0.02;
        h = cg_mix(h, cg_f64_bits(xk));
        rhs[k] = ((0.5 * rhs[k]) + (0.5 * x_next)) + bias;
    }
    return h;
}

static uint64_t cg_bench(int64_t nx, int64_t ny, int64_t nz, int64_t rounds) {
    int64_t plane = nx * ny;
    int64_t n = plane * nz;
    int64_t nnz = (7 * n) - (2 * (plane + (ny * nz) + (nz * nx)));
    int32_t *row_ptr = (int32_t *)calloc((size_t)(n + 1), sizeof(int32_t));
    int32_t *col_idx = (int32_t *)calloc((size_t)nnz, sizeof(int32_t));
    double *val = (double *)calloc((size_t)nnz, sizeof(double));
    double *rhs = (double *)calloc((size_t)n, sizeof(double));
    double *x = (double *)calloc((size_t)n, sizeof(double));
    double *r = (double *)calloc((size_t)n, sizeof(double));
    double *p = (double *)calloc((size_t)n, sizeof(double));
    double *ap = (double *)calloc((size_t)n, sizeof(double));
    if (!row_ptr || !col_idx || !val || !rhs || !x || !r || !p || !ap) {
        abort();
    }

    cg_build_csr(nx, ny, nz, row_ptr, col_idx, val);
    cg_init_rhs(rhs, n);
    uint64_t acc = CG_HASH_BASIS;
    for (int64_t round = 0; round < rounds; round++) {
        int64_t iters = cg_solve(row_ptr, col_idx, val, rhs, x, r, p, ap, n);
        acc = cg_check_and_feedback(
            row_ptr, col_idx, val, rhs, x, ap, n, round, iters, acc);
    }

    free(row_ptr);
    free(col_idx);
    free(val);
    free(rhs);
    free(x);
    free(r);
    free(p);
    free(ap);
    return acc;
}

int main(int argc, char **argv) {
    int64_t nx = argc > 1 ? strtoll(argv[1], 0, 10) : 0;
    int64_t ny = argc > 2 ? strtoll(argv[2], 0, 10) : 0;
    int64_t nz = argc > 3 ? strtoll(argv[3], 0, 10) : 0;
    int64_t rounds = argc > 4 ? strtoll(argv[4], 0, 10) : 0;
    printf("%" PRIu64 "\n", cg_bench(nx, ny, nz, rounds));
    return 0;
}
