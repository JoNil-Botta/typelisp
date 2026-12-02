/* benchmarks/search_bitboard_ab/baseline.c - clang C baseline for search_bitboard_ab.
 *
 * Equivalent to benchmarks/search_bitboard_ab/bench.tl: runs fixed-depth
 * negamax alpha-beta search with a power-of-2 Zobrist transposition table
 * (exact/lower/upper bounds + TT best-move ordering) on 64-bit bitboard 8x8
 * Othello midgame positions across deterministic test positions and rounds.
 * Uses fixed uint8_t[64] per-ply move stacks and portable u64 SWAR popcount +
 * LSB/De Bruijn tzcnt bit-scanning helpers, verifies bitboard/legal-move/
 * Zobrist/bound/TT invariants, and prints a wrapping 64-bit FNV-1a checksum.
 */
#include <inttypes.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define AB_HASH_BASIS 0xcbf29ce484222325ULL
#define AB_HASH_PRIME 1099511628211ULL
#define AB_DEBRUIJN_MUL 0x03f79d71b4cb0a89ULL

#define AB_TT_SIZE 32768
#define AB_TT_MASK 32767ULL

#define AB_TT_NONE 0U
#define AB_TT_EXACT 1U
#define AB_TT_LOWER 2U
#define AB_TT_UPPER 3U

#define AB_MOVE_PASS 64U
#define AB_MOVE_NONE 255U

#define AB_SCORE_INF 200000
#define AB_SCORE_MAX 110000
#define AB_SCORE_WIN 100000

#define AB_NOT_A 0xfefefefefefefefeULL
#define AB_NOT_H 0x7f7f7f7f7f7f7f7fULL
#define AB_INNER_H 0x7e7e7e7e7e7e7e7eULL
#define AB_INNER_V 0x00ffffffffffff00ULL
#define AB_INNER_D 0x007e7e7e7e7e7e00ULL

#define AB_MASK_CORNER 0x8100000000000081ULL
#define AB_MASK_XSQ 0x0042000000004200ULL
#define AB_MASK_CSQ 0x4281000000008142ULL
#define AB_MASK_OUTER_EDGE 0x2400810000810024ULL
#define AB_MASK_CENTER_EDGE 0x1800008181000018ULL
#define AB_MASK_INNER_CENTER 0x0000001818000000ULL
#define AB_MASK_INNER_RING 0x00003c24243c0000ULL
#define AB_MASK_BUFFER_RING 0x003c424242423c00ULL

static const uint8_t AB_DEBRUIJN_TABLE[64] = {
     0,  1, 48,  2, 57, 49, 28,  3,
    61, 58, 50, 42, 38, 29, 17,  4,
    62, 55, 59, 36, 53, 51, 43, 22,
    45, 39, 33, 30, 24, 18, 12,  5,
    63, 47, 56, 27, 60, 41, 37, 16,
    54, 35, 52, 21, 44, 32, 23, 11,
    46, 26, 40, 15, 34, 20, 31, 10,
    25, 14, 19,  9, 13,  8,  7,  6
};

static const uint8_t AB_SQ_ORDER[64] = {
    220,  50, 160, 130, 130, 160,  50, 220,
     50,  20,  90, 100, 100,  90,  20,  50,
    160,  90, 140, 115, 115, 140,  90, 160,
    130, 100, 115, 120, 120, 115, 100, 130,
    130, 100, 115, 120, 120, 115, 100, 130,
    160,  90, 140, 115, 115, 140,  90, 160,
     50,  20,  90, 100, 100,  90,  20,  50,
    220,  50, 160, 130, 130, 160,  50, 220
};

static const int64_t AB_DIR_DR[8] = {-1, -1, -1, 0, 0, 1, 1, 1};
static const int64_t AB_DIR_DC[8] = {-1, 0, 1, -1, 1, -1, 0, 1};

typedef struct {
    uint64_t key;
    int32_t score;
    int16_t depth;
    uint8_t flag;
    uint8_t best_move;
} TTEntry;

typedef struct {
    uint64_t my;
    uint64_t opp;
    uint64_t hash;
    int32_t side;
    int32_t ply;
} Position;

typedef struct {
    uint64_t nodes;
    uint64_t tt_probes;
    uint64_t tt_hits;
    uint64_t tt_cutoffs;
    uint64_t beta_cutoffs;
    uint64_t pass_nodes;
} SearchStats;

typedef struct {
    int32_t score;
    int32_t best_move;
} RootResult;

static void ab_fail(const char *msg) {
    fprintf(stderr, "%s\n", msg);
    abort();
}

static uint64_t ab_mix(uint64_t h, uint64_t v) {
    return (h ^ v) * AB_HASH_PRIME;
}

static uint64_t ab_splitmix(uint64_t x) {
    uint64_t z = x + 0x9e3779b97f4a7c15ULL;
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9ULL;
    z = (z ^ (z >> 27)) * 0x94d049bb133111ebULL;
    return z ^ (z >> 31);
}

static int64_t ab_popcount(uint64_t x) {
    uint64_t a = x - ((x >> 1) & 0x5555555555555555ULL);
    uint64_t b = (a & 0x3333333333333333ULL) + ((a >> 2) & 0x3333333333333333ULL);
    uint64_t c = (b + (b >> 4)) & 0x0f0f0f0f0f0f0f0fULL;
    return (int64_t)((c * 0x0101010101010101ULL) >> 56);
}

static int64_t ab_tzcnt_lsb(uint64_t lsb) {
    uint64_t idx = (lsb * AB_DEBRUIJN_MUL) >> 58;
    return (int64_t)AB_DEBRUIJN_TABLE[idx];
}

static uint64_t ab_gen_moves(uint64_t my, uint64_t opp) {
    uint64_t empty = ~(my | opp);
    uint64_t mh = opp & AB_INNER_H;
    uint64_t mv = opp & AB_INNER_V;
    uint64_t md = opp & AB_INNER_D;
    uint64_t moves = 0ULL;
    uint64_t t;

    /* East (+1) */
    t = (my << 1) & mh;
    t |= (t << 1) & mh;
    t |= (t << 1) & mh;
    t |= (t << 1) & mh;
    t |= (t << 1) & mh;
    t |= (t << 1) & mh;
    moves |= (t << 1) & empty;

    /* West (-1) */
    t = (my >> 1) & mh;
    t |= (t >> 1) & mh;
    t |= (t >> 1) & mh;
    t |= (t >> 1) & mh;
    t |= (t >> 1) & mh;
    t |= (t >> 1) & mh;
    moves |= (t >> 1) & empty;

    /* South (+8) */
    t = (my << 8) & mv;
    t |= (t << 8) & mv;
    t |= (t << 8) & mv;
    t |= (t << 8) & mv;
    t |= (t << 8) & mv;
    t |= (t << 8) & mv;
    moves |= (t << 8) & empty;

    /* North (-8) */
    t = (my >> 8) & mv;
    t |= (t >> 8) & mv;
    t |= (t >> 8) & mv;
    t |= (t >> 8) & mv;
    t |= (t >> 8) & mv;
    t |= (t >> 8) & mv;
    moves |= (t >> 8) & empty;

    /* South-East (+9) */
    t = (my << 9) & md;
    t |= (t << 9) & md;
    t |= (t << 9) & md;
    t |= (t << 9) & md;
    t |= (t << 9) & md;
    t |= (t << 9) & md;
    moves |= (t << 9) & empty;

    /* South-West (+7) */
    t = (my << 7) & md;
    t |= (t << 7) & md;
    t |= (t << 7) & md;
    t |= (t << 7) & md;
    t |= (t << 7) & md;
    t |= (t << 7) & md;
    moves |= (t << 7) & empty;

    /* North-East (-7) */
    t = (my >> 7) & md;
    t |= (t >> 7) & md;
    t |= (t >> 7) & md;
    t |= (t >> 7) & md;
    t |= (t >> 7) & md;
    t |= (t >> 7) & md;
    moves |= (t >> 7) & empty;

    /* North-West (-9) */
    t = (my >> 9) & md;
    t |= (t >> 9) & md;
    t |= (t >> 9) & md;
    t |= (t >> 9) & md;
    t |= (t >> 9) & md;
    t |= (t >> 9) & md;
    moves |= (t >> 9) & empty;

    return moves;
}

static uint64_t ab_gen_moves_ref(uint64_t my, uint64_t opp) {
    uint64_t occ = my | opp;
    uint64_t res = 0ULL;
    for (int64_t r = 0; r < 8; r++) {
        for (int64_t c = 0; c < 8; c++) {
            int64_t sq = r * 8 + c;
            uint64_t bit = 1ULL << (uint64_t)sq;
            if ((occ & bit) != 0ULL) continue;
            bool legal = false;
            for (int64_t d = 0; d < 8; d++) {
                int64_t dr = AB_DIR_DR[d];
                int64_t dc = AB_DIR_DC[d];
                int64_t nr = r + dr;
                int64_t nc = c + dc;
                int64_t seen = 0;
                while (nr >= 0 && nr < 8 && nc >= 0 && nc < 8) {
                    int64_t nsq = nr * 8 + nc;
                    uint64_t nbit = 1ULL << (uint64_t)nsq;
                    if ((opp & nbit) != 0ULL) {
                        seen++;
                        nr += dr;
                        nc += dc;
                    } else {
                        if (seen > 0 && (my & nbit) != 0ULL) {
                            legal = true;
                        }
                        break;
                    }
                }
                if (legal) break;
            }
            if (legal) res |= bit;
        }
    }
    return res;
}

static uint64_t ab_compute_flips(uint64_t my, uint64_t opp, int64_t sq) {
    uint64_t bit = 1ULL << (uint64_t)sq;
    uint64_t mh = opp & AB_INNER_H;
    uint64_t mv = opp & AB_INNER_V;
    uint64_t md = opp & AB_INNER_D;
    uint64_t flips = 0ULL;
    uint64_t t;

    /* East (+1) */
    t = (bit << 1) & mh;
    t |= (t << 1) & mh;
    t |= (t << 1) & mh;
    t |= (t << 1) & mh;
    t |= (t << 1) & mh;
    t |= (t << 1) & mh;
    if (((t << 1) & my) != 0ULL) flips |= t;

    /* West (-1) */
    t = (bit >> 1) & mh;
    t |= (t >> 1) & mh;
    t |= (t >> 1) & mh;
    t |= (t >> 1) & mh;
    t |= (t >> 1) & mh;
    t |= (t >> 1) & mh;
    if (((t >> 1) & my) != 0ULL) flips |= t;

    /* South (+8) */
    t = (bit << 8) & mv;
    t |= (t << 8) & mv;
    t |= (t << 8) & mv;
    t |= (t << 8) & mv;
    t |= (t << 8) & mv;
    t |= (t << 8) & mv;
    if (((t << 8) & my) != 0ULL) flips |= t;

    /* North (-8) */
    t = (bit >> 8) & mv;
    t |= (t >> 8) & mv;
    t |= (t >> 8) & mv;
    t |= (t >> 8) & mv;
    t |= (t >> 8) & mv;
    t |= (t >> 8) & mv;
    if (((t >> 8) & my) != 0ULL) flips |= t;

    /* South-East (+9) */
    t = (bit << 9) & md;
    t |= (t << 9) & md;
    t |= (t << 9) & md;
    t |= (t << 9) & md;
    t |= (t << 9) & md;
    t |= (t << 9) & md;
    if (((t << 9) & my) != 0ULL) flips |= t;

    /* South-West (+7) */
    t = (bit << 7) & md;
    t |= (t << 7) & md;
    t |= (t << 7) & md;
    t |= (t << 7) & md;
    t |= (t << 7) & md;
    t |= (t << 7) & md;
    if (((t << 7) & my) != 0ULL) flips |= t;

    /* North-East (-7) */
    t = (bit >> 7) & md;
    t |= (t >> 7) & md;
    t |= (t >> 7) & md;
    t |= (t >> 7) & md;
    t |= (t >> 7) & md;
    t |= (t >> 7) & md;
    if (((t >> 7) & my) != 0ULL) flips |= t;

    /* North-West (-9) */
    t = (bit >> 9) & md;
    t |= (t >> 9) & md;
    t |= (t >> 9) & md;
    t |= (t >> 9) & md;
    t |= (t >> 9) & md;
    t |= (t >> 9) & md;
    if (((t >> 9) & my) != 0ULL) flips |= t;

    return flips;
}

static uint64_t ab_compute_zobrist(uint64_t my, uint64_t opp, int32_t side,
                                   const uint64_t *zob_piece, uint64_t zob_side) {
    uint64_t black = (side == 0) ? my : opp;
    uint64_t white = (side == 0) ? opp : my;
    uint64_t h = (side == 0) ? 0ULL : zob_side;
    uint64_t rem = black;
    while (rem != 0ULL) {
        uint64_t lsb = rem & (0ULL - rem);
        int64_t sq = ab_tzcnt_lsb(lsb);
        rem = rem & (rem - 1ULL);
        h ^= zob_piece[sq];
    }
    rem = white;
    while (rem != 0ULL) {
        uint64_t lsb = rem & (0ULL - rem);
        int64_t sq = ab_tzcnt_lsb(lsb);
        rem = rem & (rem - 1ULL);
        h ^= zob_piece[64 + sq];
    }
    return h;
}

static uint64_t ab_apply_move_hash(uint64_t hash, int32_t side, int64_t sq,
                                   uint64_t flips, const uint64_t *zob_piece,
                                   const uint64_t *zob_flip, uint64_t zob_side) {
    int64_t base = (side == 0) ? 0 : 64;
    uint64_t h = hash ^ zob_piece[base + sq] ^ zob_side;
    uint64_t rem = flips;
    while (rem != 0ULL) {
        uint64_t lsb = rem & (0ULL - rem);
        int64_t fsq = ab_tzcnt_lsb(lsb);
        rem = rem & (rem - 1ULL);
        h ^= zob_flip[fsq];
    }
    return h;
}

static int32_t ab_terminal_score(uint64_t my, uint64_t opp) {
    int64_t diff = ab_popcount(my) - ab_popcount(opp);
    if (diff > 0) return (int32_t)(AB_SCORE_WIN + diff);
    if (diff < 0) return (int32_t)(-AB_SCORE_WIN + diff);
    return 0;
}

static int32_t ab_eval_board(uint64_t my, uint64_t opp) {
    uint64_t my_moves = ab_gen_moves(my, opp);
    uint64_t opp_moves = ab_gen_moves(opp, my);
    if (my_moves == 0ULL && opp_moves == 0ULL) {
        return ab_terminal_score(my, opp);
    }

    int64_t score = 0;
    score += 120 * (ab_popcount(my & AB_MASK_CORNER) - ab_popcount(opp & AB_MASK_CORNER));
    score -= 45 * (ab_popcount(my & AB_MASK_XSQ) - ab_popcount(opp & AB_MASK_XSQ));
    score -= 25 * (ab_popcount(my & AB_MASK_CSQ) - ab_popcount(opp & AB_MASK_CSQ));
    score += 18 * (ab_popcount(my & AB_MASK_OUTER_EDGE) - ab_popcount(opp & AB_MASK_OUTER_EDGE));
    score += 10 * (ab_popcount(my & AB_MASK_CENTER_EDGE) - ab_popcount(opp & AB_MASK_CENTER_EDGE));
    score += 6 * (ab_popcount(my & AB_MASK_INNER_CENTER) - ab_popcount(opp & AB_MASK_INNER_CENTER));
    score += 4 * (ab_popcount(my & AB_MASK_INNER_RING) - ab_popcount(opp & AB_MASK_INNER_RING));
    score -= 6 * (ab_popcount(my & AB_MASK_BUFFER_RING) - ab_popcount(opp & AB_MASK_BUFFER_RING));

    /* Occupied corners neutralize penalty on their adjacent C/X squares. */
    uint64_t occ = my | opp;
    if ((occ & 0x0000000000000001ULL) != 0ULL) {
        uint64_t m = 0x0000000000000302ULL;
        score += 40 * (ab_popcount(my & m) - ab_popcount(opp & m));
    }
    if ((occ & 0x0000000000000080ULL) != 0ULL) {
        uint64_t m = 0x000000000000c040ULL;
        score += 40 * (ab_popcount(my & m) - ab_popcount(opp & m));
    }
    if ((occ & 0x0100000000000000ULL) != 0ULL) {
        uint64_t m = 0x0203000000000000ULL;
        score += 40 * (ab_popcount(my & m) - ab_popcount(opp & m));
    }
    if ((occ & 0x8000000000000000ULL) != 0ULL) {
        uint64_t m = 0x40c0000000000000ULL;
        score += 40 * (ab_popcount(my & m) - ab_popcount(opp & m));
    }

    score += 14 * (ab_popcount(my_moves) - ab_popcount(opp_moves));

    uint64_t empty = ~occ;
    uint64_t empty_adj =
        ((empty & AB_NOT_H) << 1) |
        ((empty & AB_NOT_A) >> 1) |
        (empty << 8) |
        (empty >> 8) |
        ((empty & AB_NOT_H) << 9) |
        ((empty & AB_NOT_A) << 7) |
        ((empty & AB_NOT_H) >> 7) |
        ((empty & AB_NOT_A) >> 9);
    score -= 5 * (ab_popcount(my & empty_adj) - ab_popcount(opp & empty_adj));

    int64_t my_cnt = ab_popcount(my);
    int64_t opp_cnt = ab_popcount(opp);
    int64_t total = my_cnt + opp_cnt;
    int64_t disc_w = (total >= 44) ? 6 : 2;
    score += disc_w * (my_cnt - opp_cnt);

    return (int32_t)score;
}

static int32_t ab_negamax(uint64_t my, uint64_t opp, int32_t side, uint64_t hash,
                          int64_t depth, int32_t alpha, int32_t beta,
                          TTEntry *tt, const uint64_t *zob_piece,
                          const uint64_t *zob_flip, uint64_t zob_side,
                          SearchStats *stats) {
    stats->nodes += 1ULL;
    if (depth <= 0) {
        return ab_eval_board(my, opp);
    }

    int32_t alpha_orig = alpha;
    int32_t beta_orig = beta;
    uint8_t tt_move = (uint8_t)AB_MOVE_NONE;

    stats->tt_probes += 1ULL;
    int64_t tt_idx = (int64_t)(hash & AB_TT_MASK);
    const TTEntry *probe = &tt[tt_idx];
    if (probe->flag != (uint8_t)AB_TT_NONE && probe->key == hash) {
        stats->tt_hits += 1ULL;
        tt_move = probe->best_move;
        if ((int64_t)probe->depth >= depth) {
            int32_t s = probe->score;
            if (probe->flag == (uint8_t)AB_TT_EXACT) {
                stats->tt_cutoffs += 1ULL;
                return s;
            }
            if (probe->flag == (uint8_t)AB_TT_LOWER && s >= beta) {
                stats->tt_cutoffs += 1ULL;
                return s;
            }
            if (probe->flag == (uint8_t)AB_TT_UPPER && s <= alpha) {
                stats->tt_cutoffs += 1ULL;
                return s;
            }
        }
    }

    uint64_t moves_bb = ab_gen_moves(my, opp);
    if (moves_bb == 0ULL) {
        uint64_t opp_moves = ab_gen_moves(opp, my);
        if (opp_moves == 0ULL) {
            int32_t term = ab_terminal_score(my, opp);
            TTEntry *slot = &tt[tt_idx];
            if (slot->flag == (uint8_t)AB_TT_NONE || slot->key == hash ||
                (int64_t)slot->depth <= depth) {
                slot->key = hash;
                slot->score = term;
                slot->depth = (int16_t)depth;
                slot->flag = (uint8_t)AB_TT_EXACT;
                slot->best_move = (uint8_t)AB_MOVE_NONE;
            }
            return term;
        }
        stats->pass_nodes += 1ULL;
        int32_t pscore = -ab_negamax(
            opp, my, 1 - side, hash ^ zob_side, depth - 1,
            -beta, -alpha, tt, zob_piece, zob_flip, zob_side, stats);
        uint8_t pflag = (uint8_t)AB_TT_EXACT;
        if (pscore <= alpha_orig) {
            pflag = (uint8_t)AB_TT_UPPER;
        } else if (pscore >= beta_orig) {
            pflag = (uint8_t)AB_TT_LOWER;
        }
        TTEntry *slot = &tt[tt_idx];
        if (slot->flag == (uint8_t)AB_TT_NONE || slot->key == hash ||
            (int64_t)slot->depth <= depth) {
            slot->key = hash;
            slot->score = pscore;
            slot->depth = (int16_t)depth;
            slot->flag = pflag;
            slot->best_move = (uint8_t)AB_MOVE_PASS;
        }
        return pscore;
    }

    uint8_t moves[64];
    int64_t count = 0;
    uint64_t rem = moves_bb;
    bool has_tt_move = false;
    if (tt_move < 64U) {
        uint64_t tbit = 1ULL << (uint64_t)tt_move;
        if ((rem & tbit) == 0ULL) {
            ab_fail("search_bitboard_ab: illegal tt move");
        }
        moves[0] = tt_move;
        count = 1;
        rem = rem & (~tbit);
        has_tt_move = true;
    }
    while (rem != 0ULL) {
        uint64_t lsb = rem & (0ULL - rem);
        int64_t sq = ab_tzcnt_lsb(lsb);
        rem = rem & (rem - 1ULL);
        moves[count] = (uint8_t)sq;
        count++;
    }
    if (count != ab_popcount(moves_bb) || count <= 0 || count > 60) {
        ab_fail("search_bitboard_ab: move count invariant failed");
    }

    int32_t best_score = -AB_SCORE_INF;
    uint8_t best_move = moves[0];
    for (int64_t i = 0; i < count; i++) {
        if (!(i == 0 && has_tt_move)) {
            int64_t best_j = i;
            uint8_t best_p = AB_SQ_ORDER[moves[i]];
            for (int64_t j = i + 1; j < count; j++) {
                uint8_t p = AB_SQ_ORDER[moves[j]];
                if (p > best_p) {
                    best_p = p;
                    best_j = j;
                }
            }
            if (best_j != i) {
                uint8_t tmp = moves[i];
                moves[i] = moves[best_j];
                moves[best_j] = tmp;
            }
        }

        int64_t sq = (int64_t)moves[i];
        uint64_t bit = 1ULL << (uint64_t)sq;
        uint64_t flips = ab_compute_flips(my, opp, sq);
        if (flips == 0ULL || (flips & opp) != flips || (flips & my) != 0ULL) {
            ab_fail("search_bitboard_ab: illegal move flips");
        }
        uint64_t next_my = opp ^ flips;
        uint64_t next_opp = my | bit | flips;
        if ((next_my & next_opp) != 0ULL) {
            ab_fail("search_bitboard_ab: overlapping bitboards");
        }
        uint64_t next_hash = ab_apply_move_hash(
            hash, side, sq, flips, zob_piece, zob_flip, zob_side);

        int32_t score = -ab_negamax(
            next_my, next_opp, 1 - side, next_hash, depth - 1,
            -beta, -alpha, tt, zob_piece, zob_flip, zob_side, stats);
        if (score > best_score) {
            best_score = score;
            best_move = (uint8_t)sq;
        }
        if (score > alpha) {
            alpha = score;
        }
        if (alpha >= beta) {
            stats->beta_cutoffs += 1ULL;
            break;
        }
    }

    if (best_score < -AB_SCORE_MAX || best_score > AB_SCORE_MAX) {
        ab_fail("search_bitboard_ab: score out of bounds");
    }

    uint8_t flag = (uint8_t)AB_TT_EXACT;
    if (best_score <= alpha_orig) {
        flag = (uint8_t)AB_TT_UPPER;
    } else if (best_score >= beta_orig) {
        flag = (uint8_t)AB_TT_LOWER;
    }
    if (flag == (uint8_t)AB_TT_EXACT &&
        !(best_score > alpha_orig && best_score < beta_orig)) {
        ab_fail("search_bitboard_ab: exact bound invariant failed");
    }
    if (flag == (uint8_t)AB_TT_LOWER && best_score < beta_orig) {
        ab_fail("search_bitboard_ab: lower bound invariant failed");
    }
    if (flag == (uint8_t)AB_TT_UPPER && best_score > alpha_orig) {
        ab_fail("search_bitboard_ab: upper bound invariant failed");
    }

    TTEntry *slot = &tt[tt_idx];
    if (slot->flag == (uint8_t)AB_TT_NONE || slot->key == hash ||
        (int64_t)slot->depth <= depth) {
        slot->key = hash;
        slot->score = best_score;
        slot->depth = (int16_t)depth;
        slot->flag = flag;
        slot->best_move = best_move;
    }

    return best_score;
}

static int32_t ab_negamax_no_tt(uint64_t my, uint64_t opp, int64_t depth,
                                int32_t alpha, int32_t beta) {
    if (depth <= 0) {
        return ab_eval_board(my, opp);
    }
    uint64_t moves_bb = ab_gen_moves(my, opp);
    if (moves_bb == 0ULL) {
        if (ab_gen_moves(opp, my) == 0ULL) {
            return ab_terminal_score(my, opp);
        }
        return -ab_negamax_no_tt(opp, my, depth - 1, -beta, -alpha);
    }

    uint8_t moves[64];
    int64_t count = 0;
    uint64_t rem = moves_bb;
    while (rem != 0ULL) {
        uint64_t lsb = rem & (0ULL - rem);
        int64_t sq = ab_tzcnt_lsb(lsb);
        rem = rem & (rem - 1ULL);
        moves[count] = (uint8_t)sq;
        count++;
    }

    int32_t best_score = -AB_SCORE_INF;
    for (int64_t i = 0; i < count; i++) {
        int64_t sq = (int64_t)moves[i];
        uint64_t bit = 1ULL << (uint64_t)sq;
        uint64_t flips = ab_compute_flips(my, opp, sq);
        uint64_t next_my = opp ^ flips;
        uint64_t next_opp = my | bit | flips;
        int32_t score = -ab_negamax_no_tt(next_my, next_opp, depth - 1, -beta, -alpha);
        if (score > best_score) best_score = score;
        if (score > alpha) alpha = score;
        if (alpha >= beta) break;
    }
    return best_score;
}

static RootResult ab_search_root(const Position *pos, int64_t depth,
                                 TTEntry *tt, const uint64_t *zob_piece,
                                 const uint64_t *zob_flip, uint64_t zob_side,
                                 SearchStats *stats) {
    uint64_t my = pos->my;
    uint64_t opp = pos->opp;
    int32_t side = pos->side;
    uint64_t hash = pos->hash;
    stats->nodes += 1ULL;

    uint64_t moves_bb = ab_gen_moves(my, opp);
    if (moves_bb == 0ULL) {
        if (ab_gen_moves(opp, my) == 0ULL) {
            RootResult res = {ab_terminal_score(my, opp), (int32_t)AB_MOVE_NONE};
            return res;
        }
        stats->pass_nodes += 1ULL;
        int32_t pscore = -ab_negamax(
            opp, my, 1 - side, hash ^ zob_side, depth - 1,
            -AB_SCORE_INF, AB_SCORE_INF, tt, zob_piece, zob_flip, zob_side, stats);
        int64_t tt_idx = (int64_t)(hash & AB_TT_MASK);
        tt[tt_idx].key = hash;
        tt[tt_idx].score = pscore;
        tt[tt_idx].depth = (int16_t)depth;
        tt[tt_idx].flag = (uint8_t)AB_TT_EXACT;
        tt[tt_idx].best_move = (uint8_t)AB_MOVE_PASS;
        RootResult res = {pscore, (int32_t)AB_MOVE_PASS};
        return res;
    }

    uint8_t tt_move = (uint8_t)AB_MOVE_NONE;
    stats->tt_probes += 1ULL;
    int64_t tt_idx = (int64_t)(hash & AB_TT_MASK);
    if (tt[tt_idx].flag != (uint8_t)AB_TT_NONE && tt[tt_idx].key == hash) {
        stats->tt_hits += 1ULL;
        tt_move = tt[tt_idx].best_move;
    }

    uint8_t moves[64];
    int64_t count = 0;
    uint64_t rem = moves_bb;
    bool has_tt_move = false;
    if (tt_move < 64U) {
        uint64_t tbit = 1ULL << (uint64_t)tt_move;
        if ((rem & tbit) == 0ULL) {
            ab_fail("search_bitboard_ab: illegal root tt move");
        }
        moves[0] = tt_move;
        count = 1;
        rem = rem & (~tbit);
        has_tt_move = true;
    }
    while (rem != 0ULL) {
        uint64_t lsb = rem & (0ULL - rem);
        int64_t sq = ab_tzcnt_lsb(lsb);
        rem = rem & (rem - 1ULL);
        moves[count] = (uint8_t)sq;
        count++;
    }

    int32_t alpha = -AB_SCORE_INF;
    int32_t beta = AB_SCORE_INF;
    int32_t best_score = -AB_SCORE_INF;
    uint8_t best_move = moves[0];

    for (int64_t i = 0; i < count; i++) {
        if (!(i == 0 && has_tt_move)) {
            int64_t best_j = i;
            uint8_t best_p = AB_SQ_ORDER[moves[i]];
            for (int64_t j = i + 1; j < count; j++) {
                uint8_t p = AB_SQ_ORDER[moves[j]];
                if (p > best_p) {
                    best_p = p;
                    best_j = j;
                }
            }
            if (best_j != i) {
                uint8_t tmp = moves[i];
                moves[i] = moves[best_j];
                moves[best_j] = tmp;
            }
        }

        int64_t sq = (int64_t)moves[i];
        uint64_t bit = 1ULL << (uint64_t)sq;
        uint64_t flips = ab_compute_flips(my, opp, sq);
        if (flips == 0ULL || (flips & opp) != flips || (flips & my) != 0ULL) {
            ab_fail("search_bitboard_ab: illegal root move flips");
        }
        uint64_t next_my = opp ^ flips;
        uint64_t next_opp = my | bit | flips;
        uint64_t next_hash = ab_apply_move_hash(
            hash, side, sq, flips, zob_piece, zob_flip, zob_side);

        int32_t score = -ab_negamax(
            next_my, next_opp, 1 - side, next_hash, depth - 1,
            -beta, -alpha, tt, zob_piece, zob_flip, zob_side, stats);
        if (score > best_score) {
            best_score = score;
            best_move = (uint8_t)sq;
        }
        if (score > alpha) {
            alpha = score;
        }
    }

    if (best_score < -AB_SCORE_MAX || best_score > AB_SCORE_MAX) {
        ab_fail("search_bitboard_ab: root score out of bounds");
    }
    if ((moves_bb & (1ULL << (uint64_t)best_move)) == 0ULL) {
        ab_fail("search_bitboard_ab: root best move not legal");
    }

    tt[tt_idx].key = hash;
    tt[tt_idx].score = best_score;
    tt[tt_idx].depth = (int16_t)depth;
    tt[tt_idx].flag = (uint8_t)AB_TT_EXACT;
    tt[tt_idx].best_move = best_move;

    /* Verify root TT post-condition. */
    if (tt[tt_idx].key != hash || tt[tt_idx].flag != (uint8_t)AB_TT_EXACT ||
        tt[tt_idx].score != best_score || tt[tt_idx].best_move != best_move ||
        (int64_t)tt[tt_idx].depth != depth) {
        ab_fail("search_bitboard_ab: root tt post-condition failed");
    }

    RootResult res = {best_score, (int32_t)best_move};
    return res;
}

static void ab_self_check_bitops(void) {
    if (ab_popcount(0ULL) != 0 ||
        ab_popcount(0xffffffffffffffffULL) != 64 ||
        ab_popcount(0x5555555555555555ULL) != 32 ||
        ab_popcount(AB_MASK_CORNER) != 4) {
        ab_fail("search_bitboard_ab: popcount self-check failed");
    }
    for (int64_t sq = 0; sq < 64; sq++) {
        uint64_t bit = 1ULL << (uint64_t)sq;
        if (ab_popcount(bit) != 1 || ab_tzcnt_lsb(bit) != sq) {
            ab_fail("search_bitboard_ab: tzcnt self-check failed");
        }
    }
    uint64_t masks[8] = {
        AB_MASK_CORNER,
        AB_MASK_XSQ,
        AB_MASK_CSQ,
        AB_MASK_OUTER_EDGE,
        AB_MASK_CENTER_EDGE,
        AB_MASK_INNER_CENTER,
        AB_MASK_INNER_RING,
        AB_MASK_BUFFER_RING
    };
    uint64_t cover = 0ULL;
    for (int64_t i = 0; i < 8; i++) {
        if ((cover & masks[i]) != 0ULL) {
            ab_fail("search_bitboard_ab: eval mask overlap");
        }
        cover |= masks[i];
    }
    if (cover != 0xffffffffffffffffULL) {
        ab_fail("search_bitboard_ab: eval mask incomplete");
    }
}

static void ab_clear_tt(TTEntry *tt) {
    for (int64_t i = 0; i < AB_TT_SIZE; i++) {
        tt[i].key = 0ULL;
        tt[i].score = 0;
        tt[i].depth = 0;
        tt[i].flag = (uint8_t)AB_TT_NONE;
        tt[i].best_move = (uint8_t)AB_MOVE_NONE;
    }
}

static Position ab_generate_position(uint64_t seed, int64_t target_plies,
                                     const uint64_t *zob_piece,
                                     const uint64_t *zob_flip,
                                     uint64_t zob_side) {
    uint64_t my = (1ULL << 28) | (1ULL << 35);
    uint64_t opp = (1ULL << 27) | (1ULL << 36);
    int32_t side = 0;
    uint64_t hash = ab_compute_zobrist(my, opp, side, zob_piece, zob_side);
    uint64_t rng = ab_splitmix(seed);
    int32_t ply = 0;

    for (int64_t step = 0; step < target_plies; step++) {
        uint64_t moves_bb = ab_gen_moves(my, opp);
        uint64_t ref_bb = ab_gen_moves_ref(my, opp);
        if (moves_bb != ref_bb) {
            ab_fail("search_bitboard_ab: gen_moves mismatch during generation");
        }
        if (moves_bb == 0ULL) {
            if (ab_gen_moves(opp, my) == 0ULL) break;
            uint64_t tmp = my;
            my = opp;
            opp = tmp;
            side = 1 - side;
            hash ^= zob_side;
            ply++;
            continue;
        }
        uint8_t moves[64];
        int64_t count = 0;
        uint64_t rem = moves_bb;
        while (rem != 0ULL) {
            uint64_t lsb = rem & (0ULL - rem);
            int64_t sq = ab_tzcnt_lsb(lsb);
            rem = rem & (rem - 1ULL);
            moves[count] = (uint8_t)sq;
            count++;
        }
        rng = ab_splitmix(rng);
        int64_t pick = (int64_t)(rng % (uint64_t)count);
        int64_t sq = (int64_t)moves[pick];
        uint64_t bit = 1ULL << (uint64_t)sq;
        uint64_t flips = ab_compute_flips(my, opp, sq);
        if (flips == 0ULL || (flips & opp) != flips || (flips & my) != 0ULL) {
            ab_fail("search_bitboard_ab: invalid flips during generation");
        }
        int64_t before_discs = ab_popcount(my | opp);
        uint64_t next_my = opp ^ flips;
        uint64_t next_opp = my | bit | flips;
        uint64_t next_hash = ab_apply_move_hash(
            hash, side, sq, flips, zob_piece, zob_flip, zob_side);
        if ((next_my & next_opp) != 0ULL ||
            ab_popcount(next_my | next_opp) != before_discs + 1) {
            ab_fail("search_bitboard_ab: disc count invariant failed");
        }
        my = next_my;
        opp = next_opp;
        side = 1 - side;
        hash = next_hash;
        ply++;
        if (hash != ab_compute_zobrist(my, opp, side, zob_piece, zob_side)) {
            ab_fail("search_bitboard_ab: incremental zobrist mismatch");
        }
    }

    Position pos = {my, opp, hash, side, ply};
    return pos;
}

static Position ab_advance_position(const Position *pos, int32_t best_move,
                                    uint64_t fallback_seed, int64_t fallback_plies,
                                    const uint64_t *zob_piece,
                                    const uint64_t *zob_flip,
                                    uint64_t zob_side) {
    if (best_move == (int32_t)AB_MOVE_NONE) {
        return ab_generate_position(
            fallback_seed, fallback_plies, zob_piece, zob_flip, zob_side);
    }
    if (best_move == (int32_t)AB_MOVE_PASS) {
        uint64_t next_hash = pos->hash ^ zob_side;
        int32_t next_side = 1 - pos->side;
        if (next_hash != ab_compute_zobrist(
                pos->opp, pos->my, next_side, zob_piece, zob_side)) {
            ab_fail("search_bitboard_ab: pass zobrist mismatch");
        }
        Position next = {pos->opp, pos->my, next_hash, next_side, pos->ply + 1};
        return next;
    }
    int64_t sq = (int64_t)best_move;
    uint64_t bit = 1ULL << (uint64_t)sq;
    uint64_t flips = ab_compute_flips(pos->my, pos->opp, sq);
    if (flips == 0ULL || (flips & pos->opp) != flips || (flips & pos->my) != 0ULL) {
        ab_fail("search_bitboard_ab: illegal advance move");
    }
    uint64_t next_my = pos->opp ^ flips;
    uint64_t next_opp = pos->my | bit | flips;
    int32_t next_side = 1 - pos->side;
    uint64_t next_hash = ab_apply_move_hash(
        pos->hash, pos->side, sq, flips, zob_piece, zob_flip, zob_side);
    if (next_hash != ab_compute_zobrist(next_my, next_opp, next_side, zob_piece, zob_side)) {
        ab_fail("search_bitboard_ab: advance zobrist mismatch");
    }
    if (ab_popcount(next_my | next_opp) >= 54) {
        return ab_generate_position(
            fallback_seed, fallback_plies, zob_piece, zob_flip, zob_side);
    }
    Position next = {next_my, next_opp, next_hash, next_side, pos->ply + 1};
    return next;
}

static uint64_t ab_bench(int64_t num_positions, int64_t depth, int64_t rounds) {
    if (num_positions <= 0 || depth <= 0 || rounds <= 0) {
        return AB_HASH_BASIS;
    }
    if (depth > 12) {
        ab_fail("search_bitboard_ab: depth exceeds limit");
    }

    ab_self_check_bitops();

    TTEntry *tt = (TTEntry *)calloc(AB_TT_SIZE, sizeof(TTEntry));
    uint64_t *zob_piece = (uint64_t *)calloc(128, sizeof(uint64_t));
    uint64_t *zob_flip = (uint64_t *)calloc(64, sizeof(uint64_t));
    Position *positions = (Position *)calloc((size_t)num_positions, sizeof(Position));
    if (!tt || !zob_piece || !zob_flip || !positions) {
        ab_fail("search_bitboard_ab: allocation failed");
    }

    uint64_t zseed = 0x243f6a8885a308d3ULL;
    for (int64_t i = 0; i < 128; i++) {
        zseed = ab_splitmix(zseed);
        zob_piece[i] = zseed;
    }
    for (int64_t i = 0; i < 64; i++) {
        zob_flip[i] = zob_piece[i] ^ zob_piece[64 + i];
    }
    uint64_t zob_side = ab_splitmix(zseed);

    for (int64_t p = 0; p < num_positions; p++) {
        uint64_t seed = 0x517cc1b727220a95ULL + (uint64_t)(p + 1) * 0x9e3779b97f4a7c15ULL;
        int64_t target_plies = 14 + (p % 13);
        positions[p] = ab_generate_position(
            seed, target_plies, zob_piece, zob_flip, zob_side);
    }

    /* Cross-check TT alpha-beta against no-TT alpha-beta on position 0. */
    int64_t vdepth = depth < 4 ? depth : 4;
    ab_clear_tt(tt);
    SearchStats cold_stats = {0, 0, 0, 0, 0, 0};
    RootResult cold_res = ab_search_root(
        &positions[0], vdepth, tt, zob_piece, zob_flip, zob_side, &cold_stats);
    SearchStats warm_stats = {0, 0, 0, 0, 0, 0};
    RootResult warm_res = ab_search_root(
        &positions[0], vdepth, tt, zob_piece, zob_flip, zob_side, &warm_stats);
    int32_t ref_score = ab_negamax_no_tt(
        positions[0].my, positions[0].opp, vdepth, -AB_SCORE_INF, AB_SCORE_INF);
    if (cold_res.score != ref_score || warm_res.score != ref_score) {
        ab_fail("search_bitboard_ab: tt score mismatch vs no-tt reference");
    }
    if (vdepth >= 2 && (warm_stats.tt_cutoffs == 0ULL || warm_stats.nodes > cold_stats.nodes)) {
        ab_fail("search_bitboard_ab: warm tt invariant failed");
    }

    ab_clear_tt(tt);
    uint64_t acc = AB_HASH_BASIS;
    acc = ab_mix(acc, (uint64_t)(int64_t)ref_score);

    for (int64_t round = 0; round < rounds; round++) {
        for (int64_t p = 0; p < num_positions; p++) {
            const Position *pos = &positions[p];
            if (ab_gen_moves(pos->my, pos->opp) != ab_gen_moves_ref(pos->my, pos->opp)) {
                ab_fail("search_bitboard_ab: root gen_moves mismatch");
            }
            if (pos->hash != ab_compute_zobrist(
                    pos->my, pos->opp, pos->side, zob_piece, zob_side)) {
                ab_fail("search_bitboard_ab: root zobrist mismatch");
            }

            SearchStats stats = {0, 0, 0, 0, 0, 0};
            RootResult res = ab_search_root(
                pos, depth, tt, zob_piece, zob_flip, zob_side, &stats);
            if (stats.nodes == 0ULL ||
                stats.tt_hits > stats.tt_probes ||
                stats.tt_cutoffs > stats.tt_hits ||
                stats.beta_cutoffs > stats.nodes ||
                stats.pass_nodes > stats.nodes) {
                ab_fail("search_bitboard_ab: search stats invariant failed");
            }

            acc = ab_mix(acc, pos->hash);
            acc = ab_mix(acc, (uint64_t)(int64_t)res.score);
            acc = ab_mix(acc, (uint64_t)(int64_t)res.best_move);
            acc = ab_mix(acc, stats.nodes);
            acc = ab_mix(acc, stats.tt_hits);
            acc = ab_mix(acc, stats.tt_cutoffs);
            acc = ab_mix(acc, stats.beta_cutoffs);
            acc = ab_mix(acc, stats.pass_nodes);

            uint64_t fb_seed =
                0xa0761d6478bd642fULL +
                (uint64_t)(round * num_positions + p + 1) * 0x9e3779b97f4a7c15ULL;
            int64_t fb_plies = 16 + ((round + p) % 11);
            positions[p] = ab_advance_position(
                pos, res.best_move, fb_seed, fb_plies,
                zob_piece, zob_flip, zob_side);
        }
    }

    free(tt);
    free(zob_piece);
    free(zob_flip);
    free(positions);
    return acc;
}

int main(int argc, char **argv) {
    int64_t num_positions = argc > 1 ? strtoll(argv[1], 0, 10) : 0;
    int64_t depth = argc > 2 ? strtoll(argv[2], 0, 10) : 0;
    int64_t rounds = argc > 3 ? strtoll(argv[3], 0, 10) : 0;
    printf("%" PRIu64 "\n", ab_bench(num_positions, depth, rounds));
    return 0;
}
