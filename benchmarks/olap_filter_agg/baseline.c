/* benchmarks/olap_filter_agg/baseline.c - clang C baseline for olap_filter_agg.
 *
 * Equivalent to benchmarks/olap_filter_agg/bench.tl: allocates a 100K-row SoA
 * table with u32 (group key), i32 (timestamp), i64 (quantity), u8 (status
 * flags), and f64 (unit price) columns plus batched selection vectors and an
 * open-addressing hash aggregation table. Each round runs a two-stage
 * multi-predicate filter into selection vectors, aggregates matching rows by
 * group key (count/sum/min/max over i64 quantities and f64 revenue/prices),
 * checks conservation and min/max/sum invariants, folds all occupied buckets
 * into a wrapping 64-bit FNV-1a checksum, and feeds the checksum back into
 * strided row updates and the next round's predicate window.
 */
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#pragma STDC FP_CONTRACT OFF

#define OLAP_HASH_BASIS 0xcbf29ce484222325ULL
#define OLAP_HASH_PRIME 1099511628211ULL
#define OLAP_BATCH_SIZE 4096
#define OLAP_HT_CAP 2048
#define OLAP_HT_MASK 2047U
#define OLAP_NUM_GROUPS 1152
#define OLAP_KEY_MUL 0x9e3779b1U
#define OLAP_KEY_XOR 0x5a5a1234U
#define OLAP_HASH_MUL 0x45d9f3bU

static uint64_t olap_mix(uint64_t h, uint64_t v) {
    return (h ^ v) * OLAP_HASH_PRIME;
}

static int64_t olap_min_i64(int64_t a, int64_t b) {
    return a < b ? a : b;
}

static uint64_t olap_f64_bits(double x) {
    uint64_t bits = 0;
    memcpy(&bits, &x, sizeof bits);
    return bits;
}

static uint32_t olap_key_from_gid(uint64_t gid) {
    uint32_t g = (uint32_t)gid;
    return (g * OLAP_KEY_MUL) ^ OLAP_KEY_XOR;
}

static int64_t olap_hash_key(uint32_t key) {
    uint32_t x = key;
    x = (x ^ (x >> 16)) * OLAP_HASH_MUL;
    x = (x ^ (x >> 16)) * OLAP_HASH_MUL;
    x = x ^ (x >> 16);
    return (int64_t)(x & OLAP_HT_MASK);
}

static uint64_t olap_gid_from_rand(uint64_t r) {
    if ((r & 7ULL) < 5ULL) {
        return (r >> 3) & 127ULL;
    }
    return 128ULL + ((r >> 3) % 1024ULL);
}

static uint8_t olap_flag_from_rand(uint64_t r) {
    uint64_t lo = (r >> 32) & 127ULL;
    uint64_t del = ((r >> 39) & 7ULL) == 0ULL ? 128ULL : 0ULL;
    return (uint8_t)(lo | del);
}

static void olap_init(
    uint32_t *col_key,
    int32_t *col_ts,
    int64_t *col_qty,
    uint8_t *col_flag,
    double *col_price,
    int64_t nrows
) {
    uint64_t state = 0x243f6a8885a308d3ULL;
    for (int64_t i = 0; i < nrows; i++) {
        state = (state * 6364136223846793005ULL) + 1442695040888963407ULL;
        uint64_t r0 = state >> 16;
        state = (state * 6364136223846793005ULL) + 1442695040888963407ULL;
        uint64_t r1 = state >> 16;
        uint64_t gid = olap_gid_from_rand(r0);
        int64_t ts_val = (int64_t)((r0 >> 14) % 100001ULL) - 10000;
        int64_t qty_val = (int64_t)(r1 % 241ULL) - 40;
        int64_t price_cents = 100 + (int64_t)((r1 >> 10) % 25000ULL);
        col_key[i] = olap_key_from_gid(gid);
        col_ts[i] = (int32_t)ts_val;
        col_qty[i] = qty_val;
        col_flag[i] = olap_flag_from_rand(r0);
        col_price[i] = (double)price_cents * 0.01;
    }
}

static int64_t olap_filter_stage1(
    const uint8_t *col_flag,
    const int32_t *col_ts,
    int64_t base,
    int64_t end,
    int32_t ts_lo,
    int32_t ts_hi,
    uint32_t *sel_a
) {
    int64_t out_len = 0;
    for (int64_t i = base; i < end; i++) {
        uint8_t f = col_flag[i];
        if ((f & 3U) != 0U && (f & 128U) == 0U) {
            int32_t t = col_ts[i];
            if (t >= ts_lo && t <= ts_hi) {
                sel_a[out_len] = (uint32_t)i;
                out_len++;
            }
        }
    }
    return out_len;
}

static int64_t olap_filter_stage2(
    const int64_t *col_qty,
    const double *col_price,
    const uint32_t *col_key,
    const uint32_t *sel_a,
    int64_t n_a,
    int64_t qty_lo,
    int64_t qty_hi,
    double price_lo,
    double price_hi,
    uint32_t key_exclude,
    uint32_t *sel_b
) {
    int64_t out_len = 0;
    for (int64_t k = 0; k < n_a; k++) {
        int64_t row = (int64_t)sel_a[k];
        int64_t q = col_qty[row];
        if (q >= qty_lo && q <= qty_hi) {
            double p = col_price[row];
            if (p >= price_lo && p <= price_hi) {
                uint32_t gk = col_key[row];
                if ((gk & 7U) != key_exclude) {
                    sel_b[out_len] = (uint32_t)row;
                    out_len++;
                }
            }
        }
    }
    return out_len;
}

static int64_t olap_hash_groupby(
    const uint32_t *col_key,
    const int64_t *col_qty,
    const double *col_price,
    const uint32_t *sel,
    int64_t sel_len,
    uint8_t *ht_used,
    uint32_t *ht_key,
    int64_t *ht_count,
    int64_t *ht_sum_qty,
    int64_t *ht_min_qty,
    int64_t *ht_max_qty,
    double *ht_sum_rev,
    double *ht_min_price,
    double *ht_max_price
) {
    int64_t batch_qty = 0;
    for (int64_t k = 0; k < sel_len; k++) {
        int64_t row = (int64_t)sel[k];
        uint32_t gk = col_key[row];
        int64_t q = col_qty[row];
        double p = col_price[row];
        double rev = (double)q * p;
        int64_t slot = olap_hash_key(gk);
        int64_t probes = 0;
        batch_qty += q;
        while (probes < OLAP_HT_CAP) {
            if (ht_used[slot] == 0) {
                ht_used[slot] = 1;
                ht_key[slot] = gk;
                ht_count[slot] = 1;
                ht_sum_qty[slot] = q;
                ht_min_qty[slot] = q;
                ht_max_qty[slot] = q;
                ht_sum_rev[slot] = rev;
                ht_min_price[slot] = p;
                ht_max_price[slot] = p;
                break;
            }
            if (ht_key[slot] == gk) {
                ht_count[slot] = ht_count[slot] + 1;
                ht_sum_qty[slot] = ht_sum_qty[slot] + q;
                if (q < ht_min_qty[slot]) ht_min_qty[slot] = q;
                if (q > ht_max_qty[slot]) ht_max_qty[slot] = q;
                ht_sum_rev[slot] = ht_sum_rev[slot] + rev;
                if (p < ht_min_price[slot]) ht_min_price[slot] = p;
                if (p > ht_max_price[slot]) ht_max_price[slot] = p;
                break;
            }
            slot = (slot + 1) & 2047;
            probes++;
        }
        if (probes >= OLAP_HT_CAP) {
            fprintf(stderr, "olap_filter_agg: hash table full\n");
            abort();
        }
    }
    return batch_qty;
}

static uint64_t olap_verify_and_hash(
    const uint8_t *ht_used,
    const uint32_t *ht_key,
    const int64_t *ht_count,
    const int64_t *ht_sum_qty,
    const int64_t *ht_min_qty,
    const int64_t *ht_max_qty,
    const double *ht_sum_rev,
    const double *ht_min_price,
    const double *ht_max_price,
    int64_t nrows,
    int64_t total_selected,
    int64_t total_qty,
    uint64_t acc
) {
    uint64_t h = acc;
    int64_t groups = 0;
    int64_t sum_counts = 0;
    int64_t sum_qtys = 0;
    for (int64_t s = 0; s < OLAP_HT_CAP; s++) {
        if (ht_used[s] != 0) {
            uint32_t gk = ht_key[s];
            int64_t cnt = ht_count[s];
            int64_t sq = ht_sum_qty[s];
            int64_t minq = ht_min_qty[s];
            int64_t maxq = ht_max_qty[s];
            double sr = ht_sum_rev[s];
            double minp = ht_min_price[s];
            double maxp = ht_max_price[s];
            double rev_lo = ((double)sq * minp) - 1.0e-5;
            double rev_hi = ((double)sq * maxp) + 1.0e-5;
            if (cnt <= 0 || minq > maxq || sq < minq * cnt || sq > maxq * cnt) {
                fprintf(stderr, "olap_filter_agg: integer group invariant failed\n");
                abort();
            }
            if (!(minp <= maxp) || !(sr >= rev_lo) || !(sr <= rev_hi)) {
                fprintf(stderr, "olap_filter_agg: float group invariant failed\n");
                abort();
            }
            groups++;
            sum_counts += cnt;
            sum_qtys += sq;
            h = olap_mix(h, (uint64_t)s);
            h = olap_mix(h, (uint64_t)gk);
            h = olap_mix(h, (uint64_t)cnt);
            h = olap_mix(h, (uint64_t)sq);
            h = olap_mix(h, (uint64_t)minq);
            h = olap_mix(h, (uint64_t)maxq);
            h = olap_mix(h, olap_f64_bits(sr));
            h = olap_mix(h, olap_f64_bits(minp));
            h = olap_mix(h, olap_f64_bits(maxp));
        }
    }
    if (total_selected <= 0 ||
        total_selected >= nrows ||
        groups <= 0 ||
        groups > OLAP_NUM_GROUPS ||
        sum_counts != total_selected ||
        sum_qtys != total_qty) {
        fprintf(stderr, "olap_filter_agg: round conservation invariant failed\n");
        abort();
    }
    h = olap_mix(h, (uint64_t)total_selected);
    h = olap_mix(h, (uint64_t)groups);
    return h;
}

static void olap_feedback(
    uint32_t *col_key,
    int32_t *col_ts,
    int64_t *col_qty,
    uint8_t *col_flag,
    double *col_price,
    int64_t nrows,
    uint64_t acc
) {
    for (int64_t i = (int64_t)(acc & 15ULL); i < nrows; i += 16) {
        uint64_t h0 = olap_mix(acc, (uint64_t)i);
        uint64_t h1 = olap_mix(h0, 0x9e3779b97f4a7c15ULL);
        uint64_t r0 = h0 >> 16;
        uint64_t r1 = h1 >> 16;
        uint64_t gid = olap_gid_from_rand(r0);
        int64_t ts_val = (int64_t)((r0 >> 14) % 100001ULL) - 10000;
        int64_t qty_val = (int64_t)(r1 % 241ULL) - 40;
        int64_t price_cents = 100 + (int64_t)((r1 >> 10) % 25000ULL);
        col_key[i] = olap_key_from_gid(gid);
        col_ts[i] = (int32_t)ts_val;
        col_qty[i] = qty_val;
        col_flag[i] = olap_flag_from_rand(r0);
        col_price[i] = (double)price_cents * 0.01;
    }
}

static void olap_clear_ht(uint8_t *ht_used) {
    for (int64_t s = 0; s < OLAP_HT_CAP; s++) {
        ht_used[s] = 0;
    }
}

static uint64_t olap_bench(int64_t nrows, int64_t rounds) {
    uint32_t *col_key = (uint32_t *)calloc((size_t)nrows, sizeof(uint32_t));
    int32_t *col_ts = (int32_t *)calloc((size_t)nrows, sizeof(int32_t));
    int64_t *col_qty = (int64_t *)calloc((size_t)nrows, sizeof(int64_t));
    uint8_t *col_flag = (uint8_t *)calloc((size_t)nrows, sizeof(uint8_t));
    double *col_price = (double *)calloc((size_t)nrows, sizeof(double));
    uint32_t *sel_a = (uint32_t *)calloc((size_t)OLAP_BATCH_SIZE, sizeof(uint32_t));
    uint32_t *sel_b = (uint32_t *)calloc((size_t)OLAP_BATCH_SIZE, sizeof(uint32_t));
    uint8_t *ht_used = (uint8_t *)calloc((size_t)OLAP_HT_CAP, sizeof(uint8_t));
    uint32_t *ht_key = (uint32_t *)calloc((size_t)OLAP_HT_CAP, sizeof(uint32_t));
    int64_t *ht_count = (int64_t *)calloc((size_t)OLAP_HT_CAP, sizeof(int64_t));
    int64_t *ht_sum_qty = (int64_t *)calloc((size_t)OLAP_HT_CAP, sizeof(int64_t));
    int64_t *ht_min_qty = (int64_t *)calloc((size_t)OLAP_HT_CAP, sizeof(int64_t));
    int64_t *ht_max_qty = (int64_t *)calloc((size_t)OLAP_HT_CAP, sizeof(int64_t));
    double *ht_sum_rev = (double *)calloc((size_t)OLAP_HT_CAP, sizeof(double));
    double *ht_min_price = (double *)calloc((size_t)OLAP_HT_CAP, sizeof(double));
    double *ht_max_price = (double *)calloc((size_t)OLAP_HT_CAP, sizeof(double));
    if (!col_key || !col_ts || !col_qty || !col_flag || !col_price ||
        !sel_a || !sel_b || !ht_used || !ht_key || !ht_count ||
        !ht_sum_qty || !ht_min_qty || !ht_max_qty ||
        !ht_sum_rev || !ht_min_price || !ht_max_price) {
        abort();
    }

    olap_init(col_key, col_ts, col_qty, col_flag, col_price, nrows);
    uint64_t acc = OLAP_HASH_BASIS;
    for (int64_t round = 0; round < rounds; round++) {
        uint64_t ru = (uint64_t)round;
        int64_t shift = (int64_t)(((ru * 1319ULL) + (acc & 1023ULL)) % 18000ULL);
        int32_t ts_lo = (int32_t)(-2000 + shift);
        int32_t ts_hi = (int32_t)((-2000 + shift) + 75000);
        int64_t qty_lo = 1 + (int64_t)(ru % 9ULL);
        int64_t qty_hi = 185 + (int64_t)(((acc >> 10) + ru) % 16ULL);
        double price_lo = (double)(10 + (int64_t)(ru % 20ULL));
        double price_hi = (double)(225 + (int64_t)(((acc >> 16) + ru) % 21ULL));
        uint32_t key_exclude = (uint32_t)((ru + (acc >> 24)) & 7ULL);
        int64_t total_selected = 0;
        int64_t total_qty = 0;

        olap_clear_ht(ht_used);
        for (int64_t base = 0; base < nrows; base += OLAP_BATCH_SIZE) {
            int64_t end = olap_min_i64(base + OLAP_BATCH_SIZE, nrows);
            int64_t n_a = olap_filter_stage1(
                col_flag, col_ts, base, end, ts_lo, ts_hi, sel_a);
            int64_t n_b = olap_filter_stage2(
                col_qty, col_price, col_key, sel_a, n_a,
                qty_lo, qty_hi, price_lo, price_hi, key_exclude, sel_b);
            int64_t batch_qty = olap_hash_groupby(
                col_key, col_qty, col_price, sel_b, n_b,
                ht_used, ht_key, ht_count, ht_sum_qty, ht_min_qty, ht_max_qty,
                ht_sum_rev, ht_min_price, ht_max_price);
            total_selected += n_b;
            total_qty += batch_qty;
        }
        acc = olap_verify_and_hash(
            ht_used, ht_key, ht_count, ht_sum_qty, ht_min_qty, ht_max_qty,
            ht_sum_rev, ht_min_price, ht_max_price,
            nrows, total_selected, total_qty, acc);
        olap_feedback(col_key, col_ts, col_qty, col_flag, col_price, nrows, acc);
    }

    free(col_key);
    free(col_ts);
    free(col_qty);
    free(col_flag);
    free(col_price);
    free(sel_a);
    free(sel_b);
    free(ht_used);
    free(ht_key);
    free(ht_count);
    free(ht_sum_qty);
    free(ht_min_qty);
    free(ht_max_qty);
    free(ht_sum_rev);
    free(ht_min_price);
    free(ht_max_price);
    return acc;
}

int main(int argc, char **argv) {
    int64_t nrows = argc > 1 ? strtoll(argv[1], 0, 10) : 0;
    int64_t rounds = argc > 2 ? strtoll(argv[2], 0, 10) : 0;
    printf("%" PRIu64 "\n", olap_bench(nrows, rounds));
    return 0;
}
