/* benchmarks/ownership_worklist_dfa/baseline.c - clang C11 baseline for
 * ownership_worklist_dfa.
 *
 * Equivalent to benchmarks/ownership_worklist_dfa/bench.tl: builds a
 * deterministic structured CFG with 18 ownership/borrow IR opcodes and runs an
 * iterative monotone worklist dataflow solver with a fair bump arena, 5-arm
 * tag classification chains, disjoint 64-256 B arm-local scratch structs, and
 * 9-parameter transfer helpers.
 */
#include <inttypes.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define DFA_HASH_BASIS 0xcbf29ce484222325ULL
#define DFA_HASH_PRIME 1099511628211ULL
#define DFA_INSTS_PER_BLOCK 12
#define DFA_MAX_PREDS 4
#define DFA_PHASE_BATCH 32
#define DFA_ARENA_CAP (1024 * 1024)

typedef struct {
    uint64_t live;
    uint64_t moved;
    uint64_t loans;
    uint64_t mut_loans;
    int64_t conflicts;
    int64_t events;
} DfaBlockState;

typedef struct {
    uint64_t words[8];
} Scratch64;

typedef struct {
    uint64_t words[16];
} Scratch128;

typedef struct {
    uint64_t words[24];
} Scratch192;

typedef struct {
    uint64_t words[32];
} Scratch256;

typedef struct {
    uint8_t *base;
    size_t pos;
    size_t high_water;
    size_t cap;
} DfaBumpArena;

static uint64_t dfa_mix(uint64_t h, uint64_t v) {
    return (h ^ v) * DFA_HASH_PRIME;
}

static int64_t dfa_min_i64(int64_t a, int64_t b) {
    return a < b ? a : b;
}

static uint64_t dfa_bit(int64_t idx) {
    return 1ULL << (uint64_t)(idx & 63);
}

static DfaBumpArena dfa_arena_make(size_t cap) {
    DfaBumpArena a;
    a.base = (uint8_t *)calloc(cap, 1);
    if (!a.base) {
        abort();
    }
    a.pos = 0;
    a.high_water = 0;
    a.cap = cap;
    return a;
}

static size_t dfa_arena_phase(const DfaBumpArena *a) {
    return a->pos;
}

static void dfa_arena_rewind(DfaBumpArena *a, size_t mark) {
    a->pos = mark;
}

static void dfa_arena_destroy(DfaBumpArena *a) {
    free(a->base);
    a->base = NULL;
    a->pos = 0;
    a->high_water = 0;
    a->cap = 0;
}

static void *dfa_arena_alloc_zeroed(DfaBumpArena *a, size_t bytes) {
    size_t aligned = (bytes + 7u) & ~(size_t)7u;
    if (aligned > a->cap - a->pos) {
        abort();
    }
    size_t start = a->pos;
    size_t end = start + aligned;
    a->pos = end;
    uint8_t *ptr = a->base + start;
    if (start < a->high_water) {
        memset(ptr, 0, aligned);
    }
    if (end > a->high_water) {
        a->high_water = end;
    }
    return ptr;
}

/* Four 5-arm opcode tag classification chains. */
static bool dfa_op_writes_place(int64_t op) {
    return op == 0 || op == 6 || op == 7 || op == 9 || op == 14;
}

static bool dfa_op_creates_loan(int64_t op) {
    return op == 2 || op == 3 || op == 4 || op == 12 || op == 13;
}

static bool dfa_op_kills_loan(int64_t op) {
    return op == 0 || op == 5 || op == 8 || op == 11 || op == 16;
}

static bool dfa_op_cfg_barrier(int64_t op) {
    return op == 1 || op == 4 || op == 10 || op == 14 || op == 17;
}

static uint64_t dfa_apply_transfer_64(
    int64_t blk,
    int64_t inst_idx,
    int64_t op,
    int64_t dst,
    int64_t src_a,
    int64_t src_b,
    int64_t loan,
    Scratch64 *sc,
    DfaBlockState *st
) {
    uint64_t dbit = dfa_bit(dst);
    uint64_t abit = dfa_bit(src_a);
    uint64_t bbit = dfa_bit(src_b);
    uint64_t lbit = dfa_bit(loan);
    uint64_t fold = (uint64_t)blk ^ (uint64_t)inst_idx;
    for (int64_t i = 0; i < 8; i++) {
        uint64_t w = sc->words[i];
        uint64_t mix = w ^ ((uint64_t)(op + i) << 3);
        sc->words[i] = mix + dbit;
        fold ^= sc->words[i];
    }
    st->live |= dbit | abit | bbit;
    if ((op & 3) == 0) {
        st->moved |= abit;
    }
    if ((st->mut_loans & (abit | lbit)) != 0) {
        st->conflicts += 1;
    }
    st->events += 1;
    return fold;
}

static uint64_t dfa_apply_transfer_128(
    int64_t blk,
    int64_t inst_idx,
    int64_t op,
    int64_t dst,
    int64_t src_a,
    int64_t src_b,
    int64_t loan,
    Scratch128 *sc,
    DfaBlockState *st
) {
    uint64_t dbit = dfa_bit(dst);
    uint64_t abit = dfa_bit(src_a);
    uint64_t bbit = dfa_bit(src_b);
    uint64_t lbit = dfa_bit(loan);
    uint64_t fold = (uint64_t)(blk + inst_idx);
    for (int64_t i = 0; i < 16; i++) {
        uint64_t w = sc->words[i];
        uint64_t tag = (uint64_t)(op + i * 5) ^ lbit;
        sc->words[i] = w | tag;
        fold += sc->words[i] & 0xffffffffULL;
    }
    st->live |= dbit | abit;
    st->loans |= lbit;
    if ((op & 1) == 1) {
        st->mut_loans |= lbit;
    }
    if ((st->moved & (abit | bbit)) != 0) {
        st->conflicts += 1;
    }
    st->events += 2;
    return fold;
}

static uint64_t dfa_apply_transfer_192(
    int64_t blk,
    int64_t inst_idx,
    int64_t op,
    int64_t dst,
    int64_t src_a,
    int64_t src_b,
    int64_t loan,
    Scratch192 *sc,
    DfaBlockState *st
) {
    uint64_t dbit = dfa_bit(dst);
    uint64_t abit = dfa_bit(src_a);
    uint64_t bbit = dfa_bit(src_b);
    uint64_t lbit = dfa_bit(loan);
    uint64_t fold = (uint64_t)(blk + inst_idx) ^ lbit;
    for (int64_t i = 0; i < 24; i++) {
        uint64_t prev = sc->words[i];
        uint64_t next = prev ^ (abit | (uint64_t)(op + i));
        sc->words[i] = next;
        fold ^= next >> 1;
    }
    st->live |= dbit | abit | bbit;
    st->loans |= lbit;
    if (op == 13 || op == 3) {
        st->mut_loans |= lbit;
    }
    if ((st->loans & dbit) != 0) {
        st->conflicts += 1;
    }
    st->events += 3;
    return fold;
}

static uint64_t dfa_apply_transfer_256(
    int64_t blk,
    int64_t inst_idx,
    int64_t op,
    int64_t dst,
    int64_t src_a,
    int64_t src_b,
    int64_t loan,
    Scratch256 *sc,
    DfaBlockState *st
) {
    uint64_t dbit = dfa_bit(dst);
    uint64_t abit = dfa_bit(src_a);
    uint64_t bbit = dfa_bit(src_b);
    uint64_t lbit = dfa_bit(loan);
    uint64_t fold = (uint64_t)(blk * 7 + inst_idx);
    for (int64_t i = 0; i < 32; i++) {
        uint64_t slot = sc->words[i];
        uint64_t val = slot ^ (uint64_t)(i * 3 + op);
        sc->words[i] = val;
        fold += val & 0xffffULL;
    }
    st->live |= dbit | abit | bbit;
    if (op == 14 || op == 4) {
        st->loans |= lbit;
    }
    if ((st->mut_loans & (dbit | abit)) != 0) {
        st->conflicts += 1;
    }
    st->events += 4;
    return fold;
}

static uint64_t dfa_dispatch_inst(
    int64_t blk,
    int64_t inst_idx,
    int64_t op,
    int64_t dst,
    int64_t src_a,
    int64_t src_b,
    int64_t loan,
    uint32_t flags,
    DfaBlockState *st
) {
    uint64_t f64 = (uint64_t)flags;
    uint64_t extra = 0;
    if (dfa_op_writes_place(op)) {
        extra ^= dfa_bit(dst);
        st->events += 1;
    }
    if (dfa_op_creates_loan(op)) {
        extra ^= dfa_bit(loan);
        st->loans |= dfa_bit(loan);
    }
    if (dfa_op_kills_loan(op)) {
        if ((st->mut_loans & dfa_bit(dst)) != 0) {
            st->conflicts += 1;
        }
        extra ^= f64 << 1;
    }
    if (dfa_op_cfg_barrier(op)) {
        extra += (uint64_t)(blk + op);
    }
    uint64_t res = 0;
    switch (op) {
        case 0: {
            Scratch64 sc = {{0}};
            sc.words[0] = st->live | f64;
            sc.words[3] = dfa_bit(src_a);
            res = dfa_apply_transfer_64(blk, inst_idx, op, dst, src_a, src_b, loan, &sc, st);
            break;
        }
        case 1: {
            Scratch64 sc = {{0}};
            sc.words[1] = st->moved ^ f64;
            sc.words[5] = dfa_bit(dst);
            res = dfa_apply_transfer_64(blk, inst_idx, op, dst, src_a, src_b, loan, &sc, st);
            break;
        }
        case 2: {
            Scratch128 sc = {{0}};
            sc.words[0] = st->loans;
            sc.words[7] = dfa_bit(loan);
            res = dfa_apply_transfer_128(blk, inst_idx, op, dst, src_a, src_b, loan, &sc, st);
            break;
        }
        case 3: {
            Scratch128 sc = {{0}};
            sc.words[2] = st->mut_loans;
            sc.words[9] = dfa_bit(loan) | f64;
            res = dfa_apply_transfer_128(blk, inst_idx, op, dst, src_a, src_b, loan, &sc, st);
            break;
        }
        case 4: {
            Scratch256 sc = {{0}};
            sc.words[0] = st->loans;
            sc.words[15] = dfa_bit(src_a);
            sc.words[31] = dfa_bit(loan);
            res = dfa_apply_transfer_256(blk, inst_idx, op, dst, src_a, src_b, loan, &sc, st);
            break;
        }
        case 5: {
            Scratch64 sc = {{0}};
            sc.words[2] = st->live | dfa_bit(src_a);
            sc.words[6] = f64;
            res = dfa_apply_transfer_64(blk, inst_idx, op, dst, src_a, src_b, loan, &sc, st);
            break;
        }
        case 6: {
            Scratch128 sc = {{0}};
            sc.words[3] = dfa_bit(dst);
            sc.words[11] = st->loans ^ f64;
            res = dfa_apply_transfer_128(blk, inst_idx, op, dst, src_a, src_b, loan, &sc, st);
            break;
        }
        case 7: {
            Scratch192 sc = {{0}};
            sc.words[1] = dfa_bit(dst);
            sc.words[12] = st->mut_loans;
            sc.words[23] = f64;
            res = dfa_apply_transfer_192(blk, inst_idx, op, dst, src_a, src_b, loan, &sc, st);
            break;
        }
        case 8: {
            Scratch64 sc = {{0}};
            sc.words[4] = dfa_bit(src_a);
            sc.words[7] = st->moved;
            res = dfa_apply_transfer_64(blk, inst_idx, op, dst, src_a, src_b, loan, &sc, st);
            break;
        }
        case 9: {
            Scratch128 sc = {{0}};
            sc.words[4] = dfa_bit(dst);
            sc.words[14] = f64;
            res = dfa_apply_transfer_128(blk, inst_idx, op, dst, src_a, src_b, loan, &sc, st);
            break;
        }
        case 10: {
            Scratch192 sc = {{0}};
            sc.words[0] = st->live;
            sc.words[10] = st->loans;
            sc.words[20] = f64;
            res = dfa_apply_transfer_192(blk, inst_idx, op, dst, src_a, src_b, loan, &sc, st);
            break;
        }
        case 11: {
            Scratch256 sc = {{0}};
            sc.words[2] = st->loans;
            sc.words[18] = st->mut_loans;
            sc.words[30] = f64;
            res = dfa_apply_transfer_256(blk, inst_idx, op, dst, src_a, src_b, loan, &sc, st);
            break;
        }
        case 12: {
            Scratch192 sc = {{0}};
            sc.words[3] = dfa_bit(src_a);
            sc.words[13] = dfa_bit(src_b);
            sc.words[21] = st->loans;
            res = dfa_apply_transfer_192(blk, inst_idx, op, dst, src_a, src_b, loan, &sc, st);
            break;
        }
        case 13: {
            Scratch256 sc = {{0}};
            sc.words[1] = dfa_bit(src_a);
            sc.words[16] = st->mut_loans;
            sc.words[29] = dfa_bit(loan);
            res = dfa_apply_transfer_256(blk, inst_idx, op, dst, src_a, src_b, loan, &sc, st);
            break;
        }
        case 14: {
            Scratch256 sc = {{0}};
            sc.words[5] = st->live;
            sc.words[17] = st->moved;
            sc.words[28] = dfa_bit(dst);
            res = dfa_apply_transfer_256(blk, inst_idx, op, dst, src_a, src_b, loan, &sc, st);
            break;
        }
        case 15: {
            Scratch128 sc = {{0}};
            sc.words[6] = dfa_bit(src_a);
            sc.words[15] = f64;
            res = dfa_apply_transfer_128(blk, inst_idx, op, dst, src_a, src_b, loan, &sc, st);
            break;
        }
        case 16: {
            Scratch192 sc = {{0}};
            sc.words[7] = st->live;
            sc.words[19] = dfa_bit(src_a);
            res = dfa_apply_transfer_192(blk, inst_idx, op, dst, src_a, src_b, loan, &sc, st);
            break;
        }
        default: {
            Scratch64 sc = {{0}};
            sc.words[0] = dfa_bit(dst);
            sc.words[7] = dfa_bit(src_a) ^ f64;
            res = dfa_apply_transfer_64(blk, inst_idx, op, dst, src_a, src_b, loan, &sc, st);
            break;
        }
    }
    return res ^ extra;
}

static DfaBlockState dfa_meet_preds(
    int64_t blk,
    const int64_t *pred_off,
    const int64_t *pred_len,
    const int64_t *pred_list,
    const uint64_t *out_live,
    const uint64_t *out_moved,
    const uint64_t *out_loans,
    const uint64_t *out_mut,
    uint64_t entry_live,
    uint64_t entry_moved,
    uint64_t entry_loans,
    uint64_t entry_mut
) {
    int64_t p = 0;
    int64_t end = 0;
    uint64_t live = 0;
    uint64_t moved = 0;
    uint64_t loans = 0;
    uint64_t mut_loans = 0;
    if (blk == 0) {
        p = 0;
        end = 0;
        live = entry_live;
        moved = entry_moved;
        loans = entry_loans;
        mut_loans = entry_mut;
    } else {
        p = pred_off[blk];
        end = p + pred_len[blk];
        live = 0;
        moved = 0;
        loans = 0;
        mut_loans = 0;
    }
    while (p < end) {
        int64_t pb = pred_list[p];
        live |= out_live[pb];
        moved |= out_moved[pb];
        loans |= out_loans[pb];
        mut_loans |= out_mut[pb];
        p++;
    }
    DfaBlockState st = {live, moved, loans, mut_loans, 0, 0};
    return st;
}

static uint64_t dfa_transfer_block(
    int64_t blk,
    int64_t pass_mode,
    const uint8_t *inst_op,
    const uint8_t *inst_dst,
    const uint8_t *inst_src_a,
    const uint8_t *inst_src_b,
    const uint8_t *inst_loan,
    const uint32_t *inst_flags,
    DfaBlockState *st,
    DfaBumpArena *scratch
) {
    int64_t nbuckets = 4 + (blk & 3);
    int64_t ntrace = 3 + ((blk + pass_mode) & 3);
    uint32_t *loan_buckets =
        (uint32_t *)dfa_arena_alloc_zeroed(scratch, (size_t)nbuckets * sizeof(uint32_t));
    uint64_t *def_trace =
        (uint64_t *)dfa_arena_alloc_zeroed(scratch, (size_t)ntrace * sizeof(uint64_t));
    int64_t base = blk * DFA_INSTS_PER_BLOCK;
    int64_t idx = 0;
    int64_t step = 1;
    int64_t rem = DFA_INSTS_PER_BLOCK;
    uint64_t digest = (uint64_t)(blk * 31 + pass_mode);
    if ((pass_mode & 1) == 0) {
        idx = base;
        step = 1;
    } else {
        idx = base + DFA_INSTS_PER_BLOCK - 1;
        step = -1;
    }
    while (rem > 0) {
        int64_t op = (int64_t)inst_op[idx];
        int64_t dst = (int64_t)inst_dst[idx];
        int64_t src_a = (int64_t)inst_src_a[idx];
        int64_t src_b = (int64_t)inst_src_b[idx];
        int64_t loan = (int64_t)inst_loan[idx];
        uint32_t flags = inst_flags[idx];
        int64_t b_slot = loan % nbuckets;
        int64_t t_slot = dst % ntrace;
        uint32_t prev_cnt = loan_buckets[b_slot];
        uint64_t step_h =
            dfa_dispatch_inst(blk, idx, op, dst, src_a, src_b, loan, flags, st);
        loan_buckets[b_slot] = prev_cnt + 1U;
        def_trace[t_slot] ^= (step_h | dfa_bit(dst));
        if (prev_cnt >= 2U) {
            st->conflicts += 1;
        }
        digest = dfa_mix(digest, step_h);
        idx += step;
        rem -= 1;
    }
    for (int64_t bi = 0; bi < nbuckets; bi++) {
        digest = dfa_mix(digest, (uint64_t)loan_buckets[bi]);
    }
    for (int64_t ti = 0; ti < ntrace; ti++) {
        digest = dfa_mix(digest, def_trace[ti]);
    }
    return digest;
}

static void dfa_build_cfg(
    int64_t nblocks,
    int64_t *succ0,
    int64_t *succ1,
    int64_t *pred_off,
    int64_t *pred_len,
    int64_t *pred_list,
    uint8_t *inst_op,
    uint8_t *inst_dst,
    uint8_t *inst_src_a,
    uint8_t *inst_src_b,
    uint8_t *inst_loan,
    uint32_t *inst_flags
) {
    for (int64_t b = 0; b < nblocks; b++) {
        int64_t local = b & 7;
        int64_t s0 = -1;
        int64_t s1 = -1;
        if (b == nblocks - 1) {
            s0 = -1;
            s1 = -1;
        } else if (local == 0) {
            s0 = b + 1;
            s1 = (b + 2 < nblocks) ? (b + 2) : -1;
        } else if (local == 1) {
            s0 = (b + 2 < nblocks) ? (b + 2) : (nblocks - 1);
            s1 = -1;
        } else if (local == 2) {
            s0 = b + 1;
            s1 = -1;
        } else if (local == 3) {
            s0 = b + 1;
            s1 = (b + 3 < nblocks) ? (b + 3) : -1;
        } else if (local == 4) {
            s0 = b + 1;
            s1 = b - 1;
        } else if (local == 5) {
            s0 = b + 1;
            s1 = b - 2;
        } else if (local == 6) {
            s0 = b + 1;
            s1 = (b + 2 < nblocks) ? (b + 2) : -1;
        } else {
            s0 = b + 1;
            s1 = (b >= 6) ? (b - 4) : -1;
        }
        succ0[b] = s0;
        succ1[b] = s1;
        pred_len[b] = 0;
    }
    for (int64_t b = 0; b < nblocks; b++) {
        int64_t s0 = succ0[b];
        int64_t s1 = succ1[b];
        if (s0 >= 0) {
            pred_len[s0] += 1;
        }
        if (s1 >= 0 && s1 != s0) {
            pred_len[s1] += 1;
        }
    }
    int64_t off = 0;
    for (int64_t b = 0; b < nblocks; b++) {
        pred_off[b] = off;
        off += pred_len[b];
        pred_len[b] = 0;
    }
    for (int64_t b = 0; b < nblocks; b++) {
        int64_t s0 = succ0[b];
        int64_t s1 = succ1[b];
        if (s0 >= 0) {
            int64_t pos = pred_off[s0] + pred_len[s0];
            pred_list[pos] = b;
            pred_len[s0] += 1;
        }
        if (s1 >= 0 && s1 != s0) {
            int64_t pos = pred_off[s1] + pred_len[s1];
            pred_list[pos] = b;
            pred_len[s1] += 1;
        }
    }
    uint64_t state = 0x9e3779b97f4a7c15ULL;
    int64_t total = nblocks * DFA_INSTS_PER_BLOCK;
    for (int64_t i = 0; i < total; i++) {
        state = (state * 6364136223846793005ULL) + 1442695040888963407ULL;
        uint64_t r0 = state >> 16;
        state = (state * 6364136223846793005ULL) + 1442695040888963407ULL;
        uint64_t r1 = state >> 16;
        inst_op[i] = (uint8_t)(r0 % 18ULL);
        inst_dst[i] = (uint8_t)((r0 >> 8) & 63ULL);
        inst_src_a[i] = (uint8_t)((r0 >> 16) & 63ULL);
        inst_src_b[i] = (uint8_t)(r1 & 63ULL);
        inst_loan[i] = (uint8_t)((r1 >> 8) & 31ULL);
        inst_flags[i] = (uint32_t)((r1 >> 16) & 0xffffULL);
    }
}

static void dfa_feedback(
    int64_t nblocks,
    uint8_t *inst_op,
    uint8_t *inst_dst,
    uint8_t *inst_src_a,
    uint8_t *inst_loan,
    uint64_t acc
) {
    int64_t total = nblocks * DFA_INSTS_PER_BLOCK;
    for (int64_t i = (int64_t)(acc & 7ULL); i < total; i += 8) {
        uint64_t h = dfa_mix(acc, (uint64_t)i);
        inst_op[i] = (uint8_t)((h >> 16) % 18ULL);
        inst_dst[i] = (uint8_t)((h >> 24) & 63ULL);
        inst_src_a[i] = (uint8_t)((h >> 32) & 63ULL);
        inst_loan[i] = (uint8_t)((h >> 40) & 31ULL);
    }
}

static uint64_t dfa_verify_and_hash(
    int64_t nblocks,
    int64_t round,
    const int64_t *pred_off,
    const int64_t *pred_len,
    const int64_t *pred_list,
    const uint64_t *in_live,
    const uint64_t *in_loans,
    const uint64_t *out_live,
    const uint64_t *out_moved,
    const uint64_t *out_loans,
    const uint64_t *out_mut,
    const uint64_t *blk_digest,
    int64_t total_pops,
    int64_t total_conflicts,
    uint64_t acc
) {
    uint64_t h = acc;
    int64_t b = 0;
    int64_t limit = nblocks;
    if ((round & 1) == 0) {
        b = 0;
        h = dfa_mix(h, (uint64_t)total_pops);
    } else {
        b = 0;
        h = dfa_mix(h, (uint64_t)(total_pops + 1));
    }
    while (b < limit) {
        uint64_t ol = out_live[b];
        uint64_t om = out_moved[b];
        uint64_t olo = out_loans[b];
        uint64_t omu = out_mut[b];
        uint64_t il = in_live[b];
        uint64_t ilo = in_loans[b];
        if ((omu & ~olo) != 0) {
            fprintf(stderr, "ownership_worklist_dfa: mut-loan not subset of loans\n");
            abort();
        }
        if ((il & ~ol) != 0) {
            fprintf(stderr, "ownership_worklist_dfa: live transfer not monotone\n");
            abort();
        }
        if ((ilo & ~olo) != 0) {
            fprintf(stderr, "ownership_worklist_dfa: loan transfer not monotone\n");
            abort();
        }
        int64_t p = pred_off[b];
        int64_t pe = p + pred_len[b];
        while (p < pe) {
            int64_t pb = pred_list[p];
            if ((out_live[pb] & ~il) != 0) {
                fprintf(stderr, "ownership_worklist_dfa: live meet fixed-point violated\n");
                abort();
            }
            if ((out_loans[pb] & ~ilo) != 0) {
                fprintf(stderr, "ownership_worklist_dfa: loan meet fixed-point violated\n");
                abort();
            }
            p++;
        }
        h = dfa_mix(h, ol);
        h = dfa_mix(h, om);
        h = dfa_mix(h, olo);
        h = dfa_mix(h, omu);
        h = dfa_mix(h, blk_digest[b]);
        b++;
    }
    if (total_pops < nblocks || total_conflicts < 0) {
        fprintf(stderr, "ownership_worklist_dfa: worklist pop/conflict invariant failed\n");
        abort();
    }
    return dfa_mix(h, (uint64_t)total_conflicts);
}

static uint64_t dfa_bench(int64_t nblocks, int64_t rounds) {
    int64_t total_insts = nblocks * DFA_INSTS_PER_BLOCK;
    int64_t wl_cap = nblocks * 8;
    int64_t *succ0 = (int64_t *)calloc((size_t)nblocks, sizeof(int64_t));
    int64_t *succ1 = (int64_t *)calloc((size_t)nblocks, sizeof(int64_t));
    int64_t *pred_off = (int64_t *)calloc((size_t)nblocks, sizeof(int64_t));
    int64_t *pred_len = (int64_t *)calloc((size_t)nblocks, sizeof(int64_t));
    int64_t *pred_list = (int64_t *)calloc((size_t)(nblocks * DFA_MAX_PREDS), sizeof(int64_t));
    uint8_t *inst_op = (uint8_t *)calloc((size_t)total_insts, sizeof(uint8_t));
    uint8_t *inst_dst = (uint8_t *)calloc((size_t)total_insts, sizeof(uint8_t));
    uint8_t *inst_src_a = (uint8_t *)calloc((size_t)total_insts, sizeof(uint8_t));
    uint8_t *inst_src_b = (uint8_t *)calloc((size_t)total_insts, sizeof(uint8_t));
    uint8_t *inst_loan = (uint8_t *)calloc((size_t)total_insts, sizeof(uint8_t));
    uint32_t *inst_flags = (uint32_t *)calloc((size_t)total_insts, sizeof(uint32_t));
    uint64_t *in_live = (uint64_t *)calloc((size_t)nblocks, sizeof(uint64_t));
    uint64_t *in_moved = (uint64_t *)calloc((size_t)nblocks, sizeof(uint64_t));
    uint64_t *in_loans = (uint64_t *)calloc((size_t)nblocks, sizeof(uint64_t));
    uint64_t *in_mut = (uint64_t *)calloc((size_t)nblocks, sizeof(uint64_t));
    uint64_t *out_live = (uint64_t *)calloc((size_t)nblocks, sizeof(uint64_t));
    uint64_t *out_moved = (uint64_t *)calloc((size_t)nblocks, sizeof(uint64_t));
    uint64_t *out_loans = (uint64_t *)calloc((size_t)nblocks, sizeof(uint64_t));
    uint64_t *out_mut = (uint64_t *)calloc((size_t)nblocks, sizeof(uint64_t));
    uint64_t *blk_digest = (uint64_t *)calloc((size_t)nblocks, sizeof(uint64_t));
    int64_t *wl_buf = (int64_t *)calloc((size_t)wl_cap, sizeof(int64_t));
    uint8_t *in_wl = (uint8_t *)calloc((size_t)nblocks, sizeof(uint8_t));
    if (!succ0 || !succ1 || !pred_off || !pred_len || !pred_list ||
        !inst_op || !inst_dst || !inst_src_a || !inst_src_b || !inst_loan ||
        !inst_flags || !in_live || !in_moved || !in_loans || !in_mut ||
        !out_live || !out_moved || !out_loans || !out_mut || !blk_digest ||
        !wl_buf || !in_wl) {
        abort();
    }

    DfaBumpArena scratch = dfa_arena_make(DFA_ARENA_CAP);
    dfa_build_cfg(
        nblocks, succ0, succ1, pred_off, pred_len, pred_list,
        inst_op, inst_dst, inst_src_a, inst_src_b, inst_loan, inst_flags);

    uint64_t acc = DFA_HASH_BASIS;
    for (int64_t round = 0; round < rounds; round++) {
        uint64_t entry_live = 1ULL | (acc & 0xffULL);
        uint64_t entry_moved = (acc >> 8) & 0xfULL;
        uint64_t entry_loans = 1ULL | ((acc >> 16) & 0x3fULL);
        uint64_t entry_mut = entry_loans & (acc >> 24);
        int64_t wl_head = 0;
        int64_t wl_tail = 0;
        int64_t total_pops = 0;
        int64_t total_conflicts = 0;

        for (int64_t i = 0; i < nblocks; i++) {
            in_live[i] = 0;
            in_moved[i] = 0;
            in_loans[i] = 0;
            in_mut[i] = 0;
            out_live[i] = 0;
            out_moved[i] = 0;
            out_loans[i] = 0;
            out_mut[i] = 0;
            blk_digest[i] = 0;
            wl_buf[wl_tail] = i;
            wl_tail++;
            in_wl[i] = 1;
        }

        while (wl_head < wl_tail) {
            size_t phase = dfa_arena_phase(&scratch);
            int64_t batch_limit = dfa_min_i64(wl_head + DFA_PHASE_BATCH, wl_tail);
            while (wl_head < batch_limit) {
                int64_t blk = wl_buf[wl_head % wl_cap];
                wl_head++;
                in_wl[blk] = 0;
                total_pops++;
                DfaBlockState st = dfa_meet_preds(
                    blk, pred_off, pred_len, pred_list,
                    out_live, out_moved, out_loans, out_mut,
                    entry_live, entry_moved, entry_loans, entry_mut);
                int64_t pass_mode = round + total_pops;
                in_live[blk] = st.live;
                in_moved[blk] = st.moved;
                in_loans[blk] = st.loans;
                in_mut[blk] = st.mut_loans;
                uint64_t digest = dfa_transfer_block(
                    blk, pass_mode,
                    inst_op, inst_dst, inst_src_a, inst_src_b, inst_loan, inst_flags,
                    &st, &scratch);
                bool changed =
                    st.live != out_live[blk] ||
                    st.moved != out_moved[blk] ||
                    st.loans != out_loans[blk] ||
                    st.mut_loans != out_mut[blk];
                total_conflicts += st.conflicts;
                blk_digest[blk] = digest;
                if (changed) {
                    out_live[blk] = st.live;
                    out_moved[blk] = st.moved;
                    out_loans[blk] = st.loans;
                    out_mut[blk] = st.mut_loans;
                    int64_t s0 = succ0[blk];
                    int64_t s1 = succ1[blk];
                    if (s0 >= 0 && in_wl[s0] == 0) {
                        in_wl[s0] = 1;
                        wl_buf[wl_tail % wl_cap] = s0;
                        wl_tail++;
                    }
                    if (s1 >= 0 && in_wl[s1] == 0) {
                        in_wl[s1] = 1;
                        wl_buf[wl_tail % wl_cap] = s1;
                        wl_tail++;
                    }
                }
            }
            dfa_arena_rewind(&scratch, phase);
        }

        acc = dfa_verify_and_hash(
            nblocks, round, pred_off, pred_len, pred_list,
            in_live, in_loans, out_live, out_moved, out_loans, out_mut, blk_digest,
            total_pops, total_conflicts, acc);
        dfa_feedback(nblocks, inst_op, inst_dst, inst_src_a, inst_loan, acc);
    }

    dfa_arena_destroy(&scratch);
    free(succ0);
    free(succ1);
    free(pred_off);
    free(pred_len);
    free(pred_list);
    free(inst_op);
    free(inst_dst);
    free(inst_src_a);
    free(inst_src_b);
    free(inst_loan);
    free(inst_flags);
    free(in_live);
    free(in_moved);
    free(in_loans);
    free(in_mut);
    free(out_live);
    free(out_moved);
    free(out_loans);
    free(out_mut);
    free(blk_digest);
    free(wl_buf);
    free(in_wl);
    return acc;
}

int main(int argc, char **argv) {
    int64_t nblocks = argc > 1 ? strtoll(argv[1], 0, 10) : 0;
    int64_t rounds = argc > 2 ? strtoll(argv[2], 0, 10) : 0;
    printf("%" PRIu64 "\n", dfa_bench(nblocks, rounds));
    return 0;
}
