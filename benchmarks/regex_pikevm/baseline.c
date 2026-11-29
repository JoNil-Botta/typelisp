/* benchmarks/regex_pikevm/baseline.c - clang C baseline for regex_pikevm.
 *
 * Equivalent to benchmarks/regex_pikevm/bench.tl: deterministically generates
 * a ~64 KB multi-line structured log corpus, compiles 7 realistic regex
 * patterns (anchors, char/byte classes, alternation, quantifiers, groups) into
 * compact packed 64-bit NFA bytecode, runs a lockstep PikeVM with O(1)
 * sparse-set deduplication and undo-stack capture-group tracking across the
 * buffer in rounds, asserts exact match-count and span invariants per pattern,
 * and prints a wrapping 64-bit FNV-1a checksum.
 */
#include <inttypes.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define RX_HASH_BASIS 0xcbf29ce484222325ULL
#define RX_HASH_PRIME 1099511628211ULL

#define RX_MAX_PROG 256
#define RX_MAX_CLASSES 64
#define RX_MAX_GROUPS 4
#define RX_MAX_SLOTS 8
#define RX_MAX_STACK 1024

#define RX_OP_CHAR 0ULL
#define RX_OP_ANY 1ULL
#define RX_OP_CLASS 2ULL
#define RX_OP_SPLIT 3ULL
#define RX_OP_JMP 4ULL
#define RX_OP_SAVE 5ULL
#define RX_OP_BOL 6ULL
#define RX_OP_EOL 7ULL
#define RX_OP_MATCH 8ULL

#define RX_FRAME_EXPLORE 0
#define RX_FRAME_RESTORE 1

typedef struct {
    int64_t pos;
    int64_t plen;
    int64_t prog_len;
    int64_t class_count;
    int64_t num_groups;
    int64_t err;
} CompileState;

typedef struct {
    int64_t dst_len;
    int64_t vis_len;
} ListCounts;

typedef struct {
    int64_t cur_len;
    int64_t vis_len;
    bool matched;
} StepState;

typedef struct {
    int64_t type0;
    int64_t type1;
    int64_t type2;
    int64_t type3;
} CorpusCounts;

static uint64_t rx_mix(uint64_t h, uint64_t v) {
    return (h ^ v) * RX_HASH_PRIME;
}

static uint64_t rx_pack(uint64_t op, int64_t arg, int64_t out1, int64_t out2) {
    return (op & 255ULL) |
           ((((uint64_t)arg) & 65535ULL) << 8) |
           ((((uint64_t)out1) & 65535ULL) << 24) |
           ((((uint64_t)out2) & 65535ULL) << 40);
}

static uint64_t rx_inst_op(uint64_t ins) { return ins & 255ULL; }
static int64_t rx_inst_arg(uint64_t ins) { return (int64_t)((ins >> 8) & 65535ULL); }
static int64_t rx_inst_out1(uint64_t ins) { return (int64_t)((ins >> 24) & 65535ULL); }
static int64_t rx_inst_out2(uint64_t ins) { return (int64_t)((ins >> 40) & 65535ULL); }

static int64_t rx_emit(CompileState *st, uint64_t *prog, uint64_t op,
                       int64_t arg, int64_t out1, int64_t out2) {
    int64_t pc = st->prog_len;
    if (pc >= RX_MAX_PROG) {
        fprintf(stderr, "regex_pikevm: program overflow\n");
        abort();
    }
    prog[pc] = rx_pack(op, arg, out1, out2);
    st->prog_len = pc + 1;
    return pc;
}

static void rx_shift_slice(CompileState *st, uint64_t *prog, int64_t start,
                           int64_t end, int64_t delta) {
    if (end + delta > RX_MAX_PROG) {
        fprintf(stderr, "regex_pikevm: shift overflow\n");
        abort();
    }
    for (int64_t i = end - 1; i >= start; i--) {
        uint64_t ins = prog[i];
        uint64_t op = rx_inst_op(ins);
        int64_t arg = rx_inst_arg(ins);
        int64_t o1 = rx_inst_out1(ins);
        int64_t o2 = rx_inst_out2(ins);
        if (op != RX_OP_MATCH) o1 += delta;
        if (op == RX_OP_SPLIT) o2 += delta;
        prog[i + delta] = rx_pack(op, arg, o1, o2);
    }
    st->prog_len = end + delta;
}

static void rx_copy_slice(CompileState *st, uint64_t *prog, int64_t src_start,
                          int64_t src_end) {
    int64_t dst_start = st->prog_len;
    int64_t cnt = src_end - src_start;
    int64_t delta = dst_start - src_start;
    if (dst_start + cnt > RX_MAX_PROG) {
        fprintf(stderr, "regex_pikevm: copy overflow\n");
        abort();
    }
    for (int64_t i = 0; i < cnt; i++) {
        uint64_t ins = prog[src_start + i];
        uint64_t op = rx_inst_op(ins);
        int64_t arg = rx_inst_arg(ins);
        int64_t o1 = rx_inst_out1(ins);
        int64_t o2 = rx_inst_out2(ins);
        if (op != RX_OP_MATCH) o1 += delta;
        if (op == RX_OP_SPLIT) o2 += delta;
        prog[dst_start + i] = rx_pack(op, arg, o1, o2);
    }
    st->prog_len = dst_start + cnt;
}

static int64_t rx_class_new(CompileState *st, uint64_t *classes) {
    int64_t cid = st->class_count;
    if (cid >= RX_MAX_CLASSES) {
        fprintf(stderr, "regex_pikevm: class overflow\n");
        abort();
    }
    int64_t base = cid * 4;
    classes[base] = 0;
    classes[base + 1] = 0;
    classes[base + 2] = 0;
    classes[base + 3] = 0;
    st->class_count = cid + 1;
    return cid;
}

static void rx_class_set(uint64_t *classes, int64_t cid, int64_t b) {
    int64_t w = cid * 4 + (b >> 6);
    classes[w] |= (1ULL << (uint64_t)(b & 63));
}

static void rx_class_set_range(uint64_t *classes, int64_t cid, int64_t lo, int64_t hi) {
    for (int64_t b = lo; b <= hi; b++) rx_class_set(classes, cid, b);
}

static void rx_class_negate(uint64_t *classes, int64_t cid) {
    int64_t base = cid * 4;
    for (int64_t i = 0; i < 4; i++) classes[base + i] = ~classes[base + i];
}

static bool rx_class_test(const uint64_t *classes, int64_t cid, int64_t b) {
    int64_t w = cid * 4 + (b >> 6);
    return ((classes[w] >> (uint64_t)(b & 63)) & 1ULL) != 0ULL;
}

static void rx_class_add_digit(uint64_t *classes, int64_t cid) {
    rx_class_set_range(classes, cid, 48, 57);
}

static void rx_class_add_word(uint64_t *classes, int64_t cid) {
    rx_class_set_range(classes, cid, 48, 57);
    rx_class_set_range(classes, cid, 65, 90);
    rx_class_set_range(classes, cid, 97, 122);
    rx_class_set(classes, cid, 95);
}

static void rx_class_add_space(uint64_t *classes, int64_t cid) {
    rx_class_set(classes, cid, 32);
    rx_class_set(classes, cid, 9);
    rx_class_set(classes, cid, 13);
    rx_class_set(classes, cid, 10);
}

static int64_t rx_pat_byte(const char *pat, int64_t pos) {
    return (int64_t)(uint8_t)pat[pos];
}

static int64_t rx_parse_escape_byte(const char *pat, CompileState *st) {
    if (st->pos >= st->plen) {
        st->err = 1;
        return 0;
    }
    int64_t c = rx_pat_byte(pat, st->pos++);
    if (c == 110) return 10;
    if (c == 116) return 9;
    if (c == 114) return 13;
    return c;
}

static void rx_parse_alt(const char *pat, CompileState *st, uint64_t *prog, uint64_t *classes);

static void rx_parse_class(const char *pat, CompileState *st, uint64_t *prog, uint64_t *classes) {
    int64_t cid = rx_class_new(st, classes);
    bool negated = false;
    bool first = true;
    st->pos++;
    if (st->pos < st->plen && rx_pat_byte(pat, st->pos) == 94) {
        negated = true;
        st->pos++;
    }
    while (st->pos < st->plen && (first || rx_pat_byte(pat, st->pos) != 93)) {
        first = false;
        int64_t c = rx_pat_byte(pat, st->pos++);
        int64_t single = -1;
        if (c == 92) {
            if (st->pos < st->plen) {
                int64_t ec = rx_pat_byte(pat, st->pos);
                if (ec == 100) {
                    st->pos++;
                    rx_class_add_digit(classes, cid);
                } else if (ec == 119) {
                    st->pos++;
                    rx_class_add_word(classes, cid);
                } else if (ec == 115) {
                    st->pos++;
                    rx_class_add_space(classes, cid);
                } else {
                    single = rx_parse_escape_byte(pat, st);
                }
            } else {
                st->err = 1;
            }
        } else {
            single = c;
        }
        if (single >= 0) {
            if (st->pos + 1 < st->plen &&
                rx_pat_byte(pat, st->pos) == 45 &&
                rx_pat_byte(pat, st->pos + 1) != 93) {
                st->pos++;
                int64_t hi = 0;
                if (rx_pat_byte(pat, st->pos) == 92) {
                    st->pos++;
                    hi = rx_parse_escape_byte(pat, st);
                } else {
                    hi = rx_pat_byte(pat, st->pos++);
                }
                rx_class_set_range(classes, cid, single, hi);
            } else {
                rx_class_set(classes, cid, single);
            }
        }
    }
    if (st->pos < st->plen && rx_pat_byte(pat, st->pos) == 93) {
        st->pos++;
    } else {
        st->err = 1;
    }
    if (negated) rx_class_negate(classes, cid);
    rx_emit(st, prog, RX_OP_CLASS, cid, st->prog_len + 1, 0);
}

static int64_t rx_parse_uint(const char *pat, CompileState *st) {
    int64_t val = 0;
    int64_t digits = 0;
    while (st->pos < st->plen &&
           rx_pat_byte(pat, st->pos) >= 48 &&
           rx_pat_byte(pat, st->pos) <= 57) {
        val = val * 10 + (rx_pat_byte(pat, st->pos++) - 48);
        digits++;
    }
    if (digits == 0) st->err = 1;
    return val;
}

static void rx_parse_atom(const char *pat, CompileState *st, uint64_t *prog, uint64_t *classes) {
    if (st->pos >= st->plen) {
        st->err = 1;
        return;
    }
    int64_t c = rx_pat_byte(pat, st->pos);
    if (c == 40) {
        st->pos++;
        if (st->pos + 1 < st->plen &&
            rx_pat_byte(pat, st->pos) == 63 &&
            rx_pat_byte(pat, st->pos + 1) == 58) {
            st->pos += 2;
            rx_parse_alt(pat, st, prog, classes);
            if (st->pos < st->plen && rx_pat_byte(pat, st->pos) == 41) st->pos++;
            else st->err = 1;
        } else {
            int64_t gid = st->num_groups;
            if (gid >= RX_MAX_GROUPS) {
                fprintf(stderr, "regex_pikevm: too many capture groups\n");
                abort();
            }
            st->num_groups = gid + 1;
            rx_emit(st, prog, RX_OP_SAVE, gid * 2, st->prog_len + 1, 0);
            rx_parse_alt(pat, st, prog, classes);
            if (st->pos < st->plen && rx_pat_byte(pat, st->pos) == 41) st->pos++;
            else st->err = 1;
            rx_emit(st, prog, RX_OP_SAVE, gid * 2 + 1, st->prog_len + 1, 0);
        }
    } else if (c == 91) {
        rx_parse_class(pat, st, prog, classes);
    } else if (c == 94) {
        st->pos++;
        rx_emit(st, prog, RX_OP_BOL, 0, st->prog_len + 1, 0);
    } else if (c == 36) {
        st->pos++;
        rx_emit(st, prog, RX_OP_EOL, 0, st->prog_len + 1, 0);
    } else if (c == 46) {
        st->pos++;
        rx_emit(st, prog, RX_OP_ANY, 0, st->prog_len + 1, 0);
    } else if (c == 92) {
        st->pos++;
        if (st->pos < st->plen) {
            int64_t ec = rx_pat_byte(pat, st->pos);
            if (ec == 100) {
                int64_t cid = rx_class_new(st, classes);
                st->pos++;
                rx_class_add_digit(classes, cid);
                rx_emit(st, prog, RX_OP_CLASS, cid, st->prog_len + 1, 0);
            } else if (ec == 119) {
                int64_t cid = rx_class_new(st, classes);
                st->pos++;
                rx_class_add_word(classes, cid);
                rx_emit(st, prog, RX_OP_CLASS, cid, st->prog_len + 1, 0);
            } else if (ec == 115) {
                int64_t cid = rx_class_new(st, classes);
                st->pos++;
                rx_class_add_space(classes, cid);
                rx_emit(st, prog, RX_OP_CLASS, cid, st->prog_len + 1, 0);
            } else {
                int64_t eb = rx_parse_escape_byte(pat, st);
                rx_emit(st, prog, RX_OP_CHAR, eb, st->prog_len + 1, 0);
            }
        } else {
            st->err = 1;
        }
    } else {
        st->pos++;
        rx_emit(st, prog, RX_OP_CHAR, c, st->prog_len + 1, 0);
    }
}

static void rx_parse_quant(const char *pat, CompileState *st, uint64_t *prog, uint64_t *classes) {
    int64_t a_start = st->prog_len;
    rx_parse_atom(pat, st, prog, classes);
    int64_t a_end = st->prog_len;
    if (st->err != 0 || st->pos >= st->plen) return;
    int64_t q = rx_pat_byte(pat, st->pos);
    if (q == 42) {
        bool lazy = false;
        st->pos++;
        if (st->pos < st->plen && rx_pat_byte(pat, st->pos) == 63) {
            lazy = true;
            st->pos++;
        }
        rx_shift_slice(st, prog, a_start, a_end, 1);
        rx_emit(st, prog, RX_OP_JMP, 0, a_start, 0);
        if (lazy) prog[a_start] = rx_pack(RX_OP_SPLIT, 0, a_end + 2, a_start + 1);
        else prog[a_start] = rx_pack(RX_OP_SPLIT, 0, a_start + 1, a_end + 2);
    } else if (q == 43) {
        bool lazy = false;
        st->pos++;
        if (st->pos < st->plen && rx_pat_byte(pat, st->pos) == 63) {
            lazy = true;
            st->pos++;
        }
        if (lazy) rx_emit(st, prog, RX_OP_SPLIT, 0, a_end + 1, a_start);
        else rx_emit(st, prog, RX_OP_SPLIT, 0, a_start, a_end + 1);
    } else if (q == 63) {
        bool lazy = false;
        st->pos++;
        if (st->pos < st->plen && rx_pat_byte(pat, st->pos) == 63) {
            lazy = true;
            st->pos++;
        }
        rx_shift_slice(st, prog, a_start, a_end, 1);
        if (lazy) prog[a_start] = rx_pack(RX_OP_SPLIT, 0, a_end + 1, a_start + 1);
        else prog[a_start] = rx_pack(RX_OP_SPLIT, 0, a_start + 1, a_end + 1);
    } else if (q == 123) {
        st->pos++;
        int64_t min_rep = rx_parse_uint(pat, st);
        int64_t max_rep = min_rep;
        if (st->pos < st->plen && rx_pat_byte(pat, st->pos) == 44) {
            st->pos++;
            max_rep = rx_parse_uint(pat, st);
        }
        if (st->pos < st->plen && rx_pat_byte(pat, st->pos) == 125) st->pos++;
        else st->err = 1;
        if (min_rep < 1 || max_rep < min_rep) st->err = 1;
        if (st->err == 0) {
            int64_t k = 1;
            for (; k < min_rep; k++) rx_copy_slice(st, prog, a_start, a_end);
            for (; k < max_rep; k++) {
                int64_t sp_pc = rx_emit(st, prog, RX_OP_SPLIT, 0, st->prog_len + 1, 0);
                rx_copy_slice(st, prog, a_start, a_end);
                prog[sp_pc] = rx_pack(RX_OP_SPLIT, 0, sp_pc + 1, st->prog_len);
            }
        }
    }
}

static void rx_parse_concat(const char *pat, CompileState *st, uint64_t *prog, uint64_t *classes) {
    while (st->err == 0 && st->pos < st->plen &&
           rx_pat_byte(pat, st->pos) != 124 &&
           rx_pat_byte(pat, st->pos) != 41) {
        rx_parse_quant(pat, st, prog, classes);
    }
}

static void rx_parse_alt(const char *pat, CompileState *st, uint64_t *prog, uint64_t *classes) {
    int64_t start = st->prog_len;
    rx_parse_concat(pat, st, prog, classes);
    while (st->err == 0 && st->pos < st->plen && rx_pat_byte(pat, st->pos) == 124) {
        st->pos++;
        rx_shift_slice(st, prog, start, st->prog_len, 1);
        int64_t jmp_pc = rx_emit(st, prog, RX_OP_JMP, 0, 0, 0);
        int64_t rhs_start = st->prog_len;
        prog[start] = rx_pack(RX_OP_SPLIT, 0, start + 1, rhs_start);
        rx_parse_concat(pat, st, prog, classes);
        prog[jmp_pc] = rx_pack(RX_OP_JMP, 0, st->prog_len, 0);
    }
}

static void rx_compile(const char *pat, CompileState *st, uint64_t *prog, uint64_t *classes) {
    st->pos = 0;
    st->plen = (int64_t)strlen(pat);
    st->prog_len = 0;
    st->class_count = 0;
    st->num_groups = 1;
    st->err = 0;
    rx_emit(st, prog, RX_OP_SAVE, 0, 1, 0);
    rx_parse_alt(pat, st, prog, classes);
    rx_emit(st, prog, RX_OP_SAVE, 1, st->prog_len + 1, 0);
    rx_emit(st, prog, RX_OP_MATCH, 0, 0, 0);
    if (st->err != 0 || st->pos != st->plen || st->prog_len <= 0) {
        fprintf(stderr, "regex_pikevm: pattern compile failed\n");
        abort();
    }
}

static void rx_add_thread(const uint64_t *prog, const uint8_t *text, int64_t text_len,
                          int64_t pc0, int64_t sp, int64_t num_slots,
                          const int32_t *src_slots, int64_t src_base,
                          int32_t *tmp_slots, int32_t *dst_dense, int32_t *dst_slots,
                          int32_t *vis_dense, int32_t *vis_sparse,
                          int32_t *stk_kind, int32_t *stk_a, int32_t *stk_b,
                          ListCounts *counts) {
    for (int64_t k = 0; k < num_slots; k++) tmp_slots[k] = src_slots[src_base + k];
    int64_t top = 1;
    stk_kind[0] = RX_FRAME_EXPLORE;
    stk_a[0] = (int32_t)pc0;
    stk_b[0] = 0;

    while (top > 0) {
        top--;
        int32_t kind = stk_kind[top];
        int64_t fa = (int64_t)stk_a[top];
        int32_t fb = stk_b[top];
        if (kind == RX_FRAME_RESTORE) {
            tmp_slots[fa] = fb;
            continue;
        }
        int64_t pc = fa;
        int64_t vidx = (int64_t)vis_sparse[pc];
        if (vidx < counts->vis_len && (int64_t)vis_dense[vidx] == pc) continue;

        vis_dense[counts->vis_len] = (int32_t)pc;
        vis_sparse[pc] = (int32_t)counts->vis_len;
        counts->vis_len++;

        uint64_t ins = prog[pc];
        uint64_t op = rx_inst_op(ins);
        if (op == RX_OP_JMP) {
            if (top >= RX_MAX_STACK) abort();
            stk_kind[top] = RX_FRAME_EXPLORE;
            stk_a[top] = (int32_t)rx_inst_out1(ins);
            stk_b[top] = 0;
            top++;
        } else if (op == RX_OP_SPLIT) {
            if (top + 1 >= RX_MAX_STACK) abort();
            stk_kind[top] = RX_FRAME_EXPLORE;
            stk_a[top] = (int32_t)rx_inst_out2(ins);
            stk_b[top] = 0;
            top++;
            stk_kind[top] = RX_FRAME_EXPLORE;
            stk_a[top] = (int32_t)rx_inst_out1(ins);
            stk_b[top] = 0;
            top++;
        } else if (op == RX_OP_SAVE) {
            int64_t slot = rx_inst_arg(ins);
            int32_t old_val = tmp_slots[slot];
            if (top + 1 >= RX_MAX_STACK) abort();
            stk_kind[top] = RX_FRAME_RESTORE;
            stk_a[top] = (int32_t)slot;
            stk_b[top] = old_val;
            top++;
            tmp_slots[slot] = (int32_t)sp;
            stk_kind[top] = RX_FRAME_EXPLORE;
            stk_a[top] = (int32_t)rx_inst_out1(ins);
            stk_b[top] = 0;
            top++;
        } else if (op == RX_OP_BOL) {
            if (sp == 0 || text[sp - 1] == 10) {
                if (top >= RX_MAX_STACK) abort();
                stk_kind[top] = RX_FRAME_EXPLORE;
                stk_a[top] = (int32_t)rx_inst_out1(ins);
                stk_b[top] = 0;
                top++;
            }
        } else if (op == RX_OP_EOL) {
            if (sp == text_len || text[sp] == 10) {
                if (top >= RX_MAX_STACK) abort();
                stk_kind[top] = RX_FRAME_EXPLORE;
                stk_a[top] = (int32_t)rx_inst_out1(ins);
                stk_b[top] = 0;
                top++;
            }
        } else {
            int64_t didx = counts->dst_len;
            int64_t dbase = didx * RX_MAX_SLOTS;
            dst_dense[didx] = (int32_t)pc;
            for (int64_t s = 0; s < num_slots; s++) dst_slots[dbase + s] = tmp_slots[s];
            counts->dst_len = didx + 1;
        }
    }
}

static void rx_pikevm_step(const uint64_t *prog, const uint64_t *classes,
                           const uint8_t *text, int64_t text_len, int64_t sp,
                           int64_t num_slots, const int32_t *init_slots,
                           int32_t *tmp_slots, int32_t *best_slots,
                           int32_t *cur_dense, int32_t *cur_slots,
                           int32_t *nxt_dense, int32_t *nxt_slots,
                           int32_t *vis_dense, int32_t *vis_sparse,
                           int32_t *stk_kind, int32_t *stk_a, int32_t *stk_b,
                           StepState *step) {
    ListCounts counts = {step->cur_len, step->vis_len};
    if (!step->matched) {
        rx_add_thread(prog, text, text_len, 0, sp, num_slots, init_slots, 0,
                      tmp_slots, cur_dense, cur_slots, vis_dense, vis_sparse,
                      stk_kind, stk_a, stk_b, &counts);
    }
    int64_t cur_len = counts.dst_len;
    counts.dst_len = 0;
    counts.vis_len = 0;

    for (int64_t i = 0; i < cur_len; i++) {
        int64_t pc = (int64_t)cur_dense[i];
        uint64_t ins = prog[pc];
        uint64_t op = rx_inst_op(ins);
        int64_t cbase = i * RX_MAX_SLOTS;
        if (op == RX_OP_MATCH) {
            for (int64_t s = 0; s < num_slots; s++) best_slots[s] = cur_slots[cbase + s];
            step->matched = true;
            break;
        } else if (sp < text_len) {
            int64_t ch = (int64_t)text[sp];
            bool ok = false;
            if (op == RX_OP_CHAR) ok = (ch == rx_inst_arg(ins));
            else if (op == RX_OP_ANY) ok = (ch != 10);
            else if (op == RX_OP_CLASS) ok = rx_class_test(classes, rx_inst_arg(ins), ch);
            if (ok) {
                rx_add_thread(prog, text, text_len, rx_inst_out1(ins), sp + 1,
                              num_slots, cur_slots, cbase, tmp_slots, nxt_dense,
                              nxt_slots, vis_dense, vis_sparse, stk_kind, stk_a,
                              stk_b, &counts);
            }
        }
    }
    step->cur_len = counts.dst_len;
    step->vis_len = counts.vis_len;
}

static bool rx_mask_test(const uint64_t *mask, int64_t b) {
    uint64_t word = mask[b >> 6];
    return ((word >> (uint64_t)(b & 63)) & 1ULL) != 0ULL;
}

static void rx_compute_start_mask(const uint64_t *prog, const uint64_t *classes,
                                  int32_t *vis_dense, int32_t *vis_sparse,
                                  int32_t *stk_a, uint64_t *mask) {
    int64_t vis_len = 0;
    int64_t top = 1;
    uint64_t all_bits = ~0ULL;
    mask[0] = 0;
    mask[1] = 0;
    mask[2] = 0;
    mask[3] = 0;
    stk_a[0] = 0;
    while (top > 0) {
        top--;
        int64_t pc = (int64_t)stk_a[top];
        int64_t vidx = (int64_t)vis_sparse[pc];
        if (vidx < vis_len && (int64_t)vis_dense[vidx] == pc) continue;
        vis_dense[vis_len] = (int32_t)pc;
        vis_sparse[pc] = (int32_t)vis_len;
        vis_len++;
        uint64_t ins = prog[pc];
        uint64_t op = rx_inst_op(ins);
        if (op == RX_OP_JMP || op == RX_OP_SAVE || op == RX_OP_BOL) {
            stk_a[top++] = (int32_t)rx_inst_out1(ins);
        } else if (op == RX_OP_SPLIT) {
            stk_a[top++] = (int32_t)rx_inst_out2(ins);
            stk_a[top++] = (int32_t)rx_inst_out1(ins);
        } else if (op == RX_OP_CHAR) {
            int64_t b = rx_inst_arg(ins);
            mask[b >> 6] |= (1ULL << (uint64_t)(b & 63));
        } else if (op == RX_OP_ANY) {
            mask[0] |= all_bits & ~(1ULL << 10);
            mask[1] = all_bits;
            mask[2] = all_bits;
            mask[3] = all_bits;
        } else if (op == RX_OP_CLASS) {
            int64_t cbase = rx_inst_arg(ins) * 4;
            mask[0] |= classes[cbase];
            mask[1] |= classes[cbase + 1];
            mask[2] |= classes[cbase + 2];
            mask[3] |= classes[cbase + 3];
        } else {
            mask[0] = all_bits;
            mask[1] = all_bits;
            mask[2] = all_bits;
            mask[3] = all_bits;
        }
    }
}

static bool rx_pikevm_find_next(const uint64_t *prog, const uint64_t *classes,
                                const uint64_t *start_mask,
                                const uint8_t *text, int64_t text_len,
                                int64_t start_pos, int64_t num_slots,
                                const int32_t *init_slots, int32_t *tmp_slots,
                                int32_t *best_slots, int32_t *dense_a,
                                int32_t *slots_a, int32_t *dense_b,
                                int32_t *slots_b, int32_t *vis_dense,
                                int32_t *vis_sparse, int32_t *stk_kind,
                                int32_t *stk_a, int32_t *stk_b) {
    StepState step = {0, 0, false};
    int64_t parity = 0;
    for (int64_t sp = start_pos; sp <= text_len; sp++) {
        if (!step.matched && step.cur_len == 0) {
            while (sp < text_len && !rx_mask_test(start_mask, (int64_t)text[sp])) {
                sp++;
            }
        }
        if (parity == 0) {
            rx_pikevm_step(prog, classes, text, text_len, sp, num_slots,
                           init_slots, tmp_slots, best_slots, dense_a, slots_a,
                           dense_b, slots_b, vis_dense, vis_sparse, stk_kind,
                           stk_a, stk_b, &step);
            parity = 1;
        } else {
            rx_pikevm_step(prog, classes, text, text_len, sp, num_slots,
                           init_slots, tmp_slots, best_slots, dense_b, slots_b,
                           dense_a, slots_a, vis_dense, vis_sparse, stk_kind,
                           stk_a, stk_b, &step);
            parity = 0;
        }
        if (step.matched && step.cur_len == 0) break;
    }
    return step.matched;
}

static int64_t rx_push_str(uint8_t *dst, int64_t pos, const char *s) {
    int64_t slen = (int64_t)strlen(s);
    for (int64_t i = 0; i < slen; i++) dst[pos++] = (uint8_t)s[i];
    return pos;
}

static int64_t rx_push_u64_fixed(uint8_t *dst, int64_t pos, uint64_t val, int64_t width) {
    uint64_t v = val;
    for (int64_t i = width - 1; i >= 0; i--) {
        dst[pos + i] = (uint8_t)(48ULL + (v % 10ULL));
        v /= 10ULL;
    }
    return pos + width;
}

static int64_t rx_push_u64(uint8_t *dst, int64_t pos, uint64_t val) {
    if (val == 0) {
        dst[pos] = 48;
        return pos + 1;
    }
    uint8_t digits[24];
    uint64_t v = val;
    int64_t cnt = 0;
    while (v > 0) {
        digits[cnt++] = (uint8_t)(48ULL + (v % 10ULL));
        v /= 10ULL;
    }
    while (cnt > 0) dst[pos++] = digits[--cnt];
    return pos;
}

static int64_t rx_push_hex(uint8_t *dst, int64_t pos, uint64_t val, int64_t width) {
    uint64_t v = val;
    for (int64_t i = width - 1; i >= 0; i--) {
        uint64_t nib = v & 15ULL;
        dst[pos + i] = (uint8_t)(nib < 10ULL ? (48ULL + nib) : (87ULL + nib));
        v >>= 4;
    }
    return pos + width;
}

static void rx_fill_corpus(uint8_t *dst, int64_t n, CorpusCounts *cc) {
    static const char *methods[4] = {"GET", "POST", "PUT", "DELETE"};
    static const char *paths[4] = {
        "/api/v2/orders/", "/api/v2/users/", "/v1/billing/inv-", "/v2/metrics/node-"
    };
    static const char *queries[4] = {"?fmt=json&v=2", "?limit=50", "?dry_run=1", ""};
    static const char *users[4] = {"alice.smith", "bob_j9", "carol-ops", "dave.k2"};
    static const char *domains[4] = {
        "corp.example.org", "cloud-svc.com", "edge.internal.net", "app.io"
    };
    static const char *errs[4] = {
        "token_expired", "invalid_scope", "mfa_required", "session_revoked"
    };
    static const char *msgs[4] = {
        "timeout after 250ms", "disk flush retry 3",
        "peer reset connection", "wal checksum mismatch"
    };
    static const char *tags[4] = {
        "prod,us-east,v2", "stage,eu-west,v1", "canary,ap-1,v3", "prod,core,v4"
    };

    uint64_t state = 0x9e3779b97f4a7c15ULL;
    int64_t pos = 0;
    int64_t rec = 0;
    cc->type0 = 0;
    cc->type1 = 0;
    cc->type2 = 0;
    cc->type3 = 0;

    while (pos + 160 <= n) {
        state = state * 6364136223846793005ULL + 1442695040888963407ULL;
        uint64_t r = state >> 16;
        int64_t kind = rec & 3;
        uint64_t sec = r % 60ULL;
        uint64_t min = (r >> 6) % 60ULL;
        uint64_t hr = (r >> 12) % 24ULL;
        uint64_t day = 1ULL + ((r >> 17) % 28ULL);

        pos = rx_push_str(dst, pos, "2026-11-");
        pos = rx_push_u64_fixed(dst, pos, day, 2);
        dst[pos++] = 84;
        pos = rx_push_u64_fixed(dst, pos, hr, 2);
        dst[pos++] = 58;
        pos = rx_push_u64_fixed(dst, pos, min, 2);
        dst[pos++] = 58;
        pos = rx_push_u64_fixed(dst, pos, sec, 2);
        dst[pos++] = 90;

        if (kind == 0) {
            int64_t mi = (int64_t)((r >> 22) & 3ULL);
            int64_t pi = (int64_t)((r >> 24) & 3ULL);
            int64_t qi = (int64_t)((r >> 26) & 3ULL);
            uint64_t st_code = (((r >> 28) & 3ULL) == 0ULL) ? 503ULL : 200ULL;
            pos = rx_push_str(dst, pos, " INFO host=api-0");
            dst[pos++] = (uint8_t)(48 + (rec & 7));
            pos = rx_push_str(dst, pos, " ip=10.");
            pos = rx_push_u64(dst, pos, (r >> 20) & 255ULL);
            dst[pos++] = 46;
            pos = rx_push_u64(dst, pos, (r >> 28) & 255ULL);
            dst[pos++] = 46;
            pos = rx_push_u64(dst, pos, 1ULL + ((r >> 36) & 254ULL));
            pos = rx_push_str(dst, pos, " req=\"");
            pos = rx_push_str(dst, pos, methods[mi]);
            dst[pos++] = 32;
            pos = rx_push_str(dst, pos, paths[pi]);
            pos = rx_push_u64(dst, pos, 1000ULL + ((r >> 30) % 9000ULL));
            pos = rx_push_str(dst, pos, queries[qi]);
            pos = rx_push_str(dst, pos, "\" status=");
            pos = rx_push_u64(dst, pos, st_code);
            pos = rx_push_str(dst, pos, " ms=");
            pos = rx_push_u64(dst, pos, 1ULL + ((r >> 34) % 240ULL));
            dst[pos++] = 46;
            pos = rx_push_u64(dst, pos, (r >> 40) % 10ULL);
            dst[pos++] = 10;
            cc->type0++;
        } else if (kind == 1) {
            state = state * 6364136223846793005ULL + 1442695040888963407ULL;
            uint64_t u2 = state;
            int64_t ui = (int64_t)((r >> 22) & 3ULL);
            int64_t di = (int64_t)((r >> 24) & 3ULL);
            int64_t ei = (int64_t)((r >> 26) & 3ULL);
            pos = rx_push_str(dst, pos, " WARN host=auth-0");
            dst[pos++] = (uint8_t)(48 + (rec & 7));
            pos = rx_push_str(dst, pos, " user=");
            pos = rx_push_str(dst, pos, users[ui]);
            dst[pos++] = 64;
            pos = rx_push_str(dst, pos, domains[di]);
            pos = rx_push_str(dst, pos, " trace=");
            pos = rx_push_hex(dst, pos, r >> 16, 8);
            dst[pos++] = 45;
            pos = rx_push_hex(dst, pos, r >> 32, 4);
            dst[pos++] = 45;
            pos = rx_push_hex(dst, pos, u2 >> 48, 4);
            dst[pos++] = 45;
            pos = rx_push_hex(dst, pos, u2 >> 32, 4);
            dst[pos++] = 45;
            pos = rx_push_hex(dst, pos, u2, 12);
            pos = rx_push_str(dst, pos, " err=\"");
            pos = rx_push_str(dst, pos, errs[ei]);
            dst[pos++] = 34;
            dst[pos++] = 10;
            cc->type1++;
        } else if (kind == 2) {
            int64_t mi = (int64_t)((r >> 22) & 3ULL);
            pos = rx_push_str(dst, pos, " ERROR host=db-0");
            dst[pos++] = (uint8_t)(48 + (rec & 7));
            pos = rx_push_str(dst, pos, " ip=192.168.");
            pos = rx_push_u64(dst, pos, (r >> 24) & 63ULL);
            dst[pos++] = 46;
            pos = rx_push_u64(dst, pos, 1ULL + ((r >> 30) & 254ULL));
            pos = rx_push_str(dst, pos, " op=write_wal retries=");
            pos = rx_push_u64(dst, pos, 1ULL + ((r >> 38) & 7ULL));
            pos = rx_push_str(dst, pos, " msg=\"");
            pos = rx_push_str(dst, pos, msgs[mi]);
            dst[pos++] = 34;
            dst[pos++] = 10;
            cc->type2++;
        } else {
            int64_t ti = (int64_t)((r >> 22) & 3ULL);
            pos = rx_push_str(dst, pos, " DEBUG host=worker-0");
            dst[pos++] = (uint8_t)(48 + (rec & 7));
            pos = rx_push_str(dst, pos, " metric=cache.hit_rate val=0.");
            pos = rx_push_u64_fixed(dst, pos, 1000ULL + ((r >> 24) % 9000ULL), 4);
            pos = rx_push_str(dst, pos, " tags=[");
            pos = rx_push_str(dst, pos, tags[ti]);
            dst[pos++] = 93;
            dst[pos++] = 10;
            cc->type3++;
        }
        rec++;
    }
    if (pos < n) {
        dst[pos++] = 35;
        while (pos + 1 < n) dst[pos++] = 120;
        if (pos < n) dst[pos++] = 10;
    }
}

static uint64_t rx_bench(int64_t n, int64_t rounds) {
    static const char *patterns[7] = {
        "^(\\d{4}-\\d{2}-\\d{2}T\\d{2}:\\d{2}:\\d{2}Z) (INFO|WARN|ERROR|DEBUG)",
        "ip=(\\d{1,3}\\.\\d{1,3}\\.\\d{1,3}\\.\\d{1,3})",
        "([a-z][a-z0-9._-]*)@([a-z0-9-]+(?:\\.[a-z0-9-]+)*\\.(?:org|com|net|io))",
        "\"(GET|POST|PUT|DELETE) (/[a-z0-9_/-]*)(\\?[a-z0-9_=&-]+)?\"",
        "trace=([0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12})",
        "(?:err|msg)=\"([^\"\\n]+)\"|tags=\\[([a-z0-9,-]+)\\]$",
        "(status|ms|val)=(\\d+(?:\\.\\d+)?)"
    };

    uint8_t *text = (uint8_t *)calloc((size_t)n, sizeof(uint8_t));
    uint64_t *prog = (uint64_t *)calloc(RX_MAX_PROG, sizeof(uint64_t));
    uint64_t *classes = (uint64_t *)calloc(RX_MAX_CLASSES * 4, sizeof(uint64_t));
    int32_t *dense_a = (int32_t *)calloc(RX_MAX_PROG, sizeof(int32_t));
    int32_t *slots_a = (int32_t *)calloc(RX_MAX_PROG * RX_MAX_SLOTS, sizeof(int32_t));
    int32_t *dense_b = (int32_t *)calloc(RX_MAX_PROG, sizeof(int32_t));
    int32_t *slots_b = (int32_t *)calloc(RX_MAX_PROG * RX_MAX_SLOTS, sizeof(int32_t));
    int32_t *vis_dense = (int32_t *)calloc(RX_MAX_PROG, sizeof(int32_t));
    int32_t *vis_sparse = (int32_t *)calloc(RX_MAX_PROG, sizeof(int32_t));
    int32_t *stk_kind = (int32_t *)calloc(RX_MAX_STACK, sizeof(int32_t));
    int32_t *stk_a = (int32_t *)calloc(RX_MAX_STACK, sizeof(int32_t));
    int32_t *stk_b = (int32_t *)calloc(RX_MAX_STACK, sizeof(int32_t));
    if (!text || !prog || !classes || !dense_a || !slots_a || !dense_b ||
        !slots_b || !vis_dense || !vis_sparse || !stk_kind || !stk_a || !stk_b) {
        abort();
    }

    const int32_t init_slots[8] = {-1, -1, -1, -1, -1, -1, -1, -1};
    int32_t tmp_slots[8] = {0};
    int32_t best_slots[8] = {0};
    uint64_t start_mask[4] = {0};
    CorpusCounts cc = {0, 0, 0, 0};
    rx_fill_corpus(text, n, &cc);

    int64_t expected[7];
    expected[0] = cc.type0 + cc.type1 + cc.type2 + cc.type3;
    expected[1] = cc.type0 + cc.type2;
    expected[2] = cc.type1;
    expected[3] = cc.type0;
    expected[4] = cc.type1;
    expected[5] = cc.type1 + cc.type2 + cc.type3;
    expected[6] = 2 * cc.type0 + cc.type3;

    uint64_t acc = RX_HASH_BASIS;
    for (int64_t round = 0; round < rounds; round++) {
        for (int64_t p = (round * 17) & 31; p < n; p += 32) {
            int64_t b = (int64_t)text[p];
            if (b >= 48 && b <= 57) text[p] = (uint8_t)(48 + (((b - 48) + 1) % 10));
        }
        CompileState cst = {0, 0, 0, 0, 0, 0};
        for (int64_t pidx = 0; pidx < 7; pidx++) {
            rx_compile(patterns[pidx], &cst, prog, classes);
            rx_compute_start_mask(prog, classes, vis_dense, vis_sparse, stk_a, start_mask);
            acc = rx_mix(acc, (uint64_t)cst.prog_len);
            int64_t num_slots = cst.num_groups * 2;
            int64_t pos = 0;
            int64_t matches = 0;
            while (pos <= n) {
                bool found = rx_pikevm_find_next(
                    prog, classes, start_mask, text, n, pos, num_slots, init_slots,
                    tmp_slots, best_slots, dense_a, slots_a, dense_b, slots_b,
                    vis_dense, vis_sparse, stk_kind, stk_a, stk_b);
                if (!found) break;
                int64_t s0 = (int64_t)best_slots[0];
                int64_t e0 = (int64_t)best_slots[1];
                if (s0 < pos || e0 < s0 || e0 > n) {
                    fprintf(stderr, "regex_pikevm: invalid match span\n");
                    abort();
                }
                matches++;
                acc = rx_mix(acc, (uint64_t)s0);
                acc = rx_mix(acc, (uint64_t)e0);
                if (s0 < e0) {
                    acc = rx_mix(acc, (uint64_t)text[s0]);
                    acc = rx_mix(acc, (uint64_t)text[(s0 + e0) >> 1]);
                    acc = rx_mix(acc, (uint64_t)text[e0 - 1]);
                }
                for (int64_t g = 1; g < cst.num_groups; g++) {
                    int64_t gs = (int64_t)best_slots[g * 2];
                    int64_t ge = (int64_t)best_slots[g * 2 + 1];
                    if (!(gs == -1 && ge == -1) && (gs < s0 || ge < gs || ge > e0)) {
                        fprintf(stderr, "regex_pikevm: invalid capture group span\n");
                        abort();
                    }
                    acc = rx_mix(acc, (uint64_t)(gs + 1));
                    acc = rx_mix(acc, (uint64_t)(ge + 1));
                }
                pos = (e0 > s0) ? e0 : (e0 + 1);
            }
            if (matches != expected[pidx]) {
                fprintf(stderr, "regex_pikevm: match count invariant failed\n");
                abort();
            }
            acc = rx_mix(acc, (uint64_t)matches);
        }
    }

    free(text);
    free(prog);
    free(classes);
    free(dense_a);
    free(slots_a);
    free(dense_b);
    free(slots_b);
    free(vis_dense);
    free(vis_sparse);
    free(stk_kind);
    free(stk_a);
    free(stk_b);
    return acc;
}

int main(int argc, char **argv) {
    int64_t n = argc > 1 ? strtoll(argv[1], 0, 10) : 0;
    int64_t rounds = argc > 2 ? strtoll(argv[2], 0, 10) : 0;
    printf("%" PRIu64 "\n", rx_bench(n, rounds));
    return 0;
}
