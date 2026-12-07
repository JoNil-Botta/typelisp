/* benchmarks/asm_stream_rewrite/baseline.c - clang C11 baseline for
 * asm_stream_rewrite.
 *
 * Equivalent to benchmarks/asm_stream_rewrite/bench.tl: synthesizes a
 * deterministic in-memory x86-64 AT&T assembly stream per round, scans and
 * parses each line into value-returned records (OperandDesc 48 B, ParsedLine
 * 80 B, RewrittenLine 240 B), applies single-line and pair peephole rewrites
 * with a 16-register stack-slot owner map, emits rewritten text into a
 * growable AsmBuf via asm_buf_reserve, checks exact line conservation and
 * newline framing invariants, and folds the emitted bytes into a 64-bit FNV-1a
 * checksum.
 */
#include <inttypes.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define ASR_HASH_BASIS 0xcbf29ce484222325ULL
#define ASR_HASH_PRIME 1099511628211ULL

#define OP_NONE 0
#define OP_REG 1
#define OP_STACK_MEM 2
#define OP_IMM 3
#define OP_SYM 4
#define OP_REG_MEM 5

#define LK_OTHER 0
#define LK_LABEL 1
#define LK_MOVQ 2
#define LK_MOVL 3
#define LK_XORL 4
#define LK_LEAQ 5
#define LK_ALU 6
#define LK_JMP 7
#define LK_JCC 8
#define LK_CALL 9
#define LK_RET 10

#define ACT_EMIT_ORIG 0
#define ACT_DROP 1
#define ACT_MOV_REG_REG 2
#define ACT_MOV_SLOT_REG 3


typedef struct {
    const char *data;
    int64_t len;
} StrView;

/* 48 bytes (6 x int64_t) */
typedef struct {
    int64_t start;
    int64_t len;
    int64_t kind;
    int64_t reg_id;
    int64_t disp;
    int64_t flags;
} OperandDesc;

/* 80 bytes (10 x int64_t) */
typedef struct {
    int64_t line_start;
    int64_t line_len;
    int64_t mn_start;
    int64_t mn_len;
    int64_t op1_start;
    int64_t op1_len;
    int64_t op2_start;
    int64_t op2_len;
    int64_t kind;
    int64_t flags;
} ParsedLine;

/* 240 bytes (80 + 48 + 48 + 64) */
typedef struct {
    ParsedLine parsed;
    OperandDesc src;
    OperandDesc dst;
    int64_t action;
    int64_t out_op_kind;
    int64_t new_src_reg;
    int64_t new_dst_reg;
    int64_t slot_key;
    int64_t owner_mask;
    int64_t line_index;
    int64_t digest;
} RewrittenLine;

typedef struct {
    uint8_t *base;
    size_t pos;
    size_t cap;
} AsrArena;

typedef struct {
    uint8_t *slots;
    int64_t cap;
    int64_t len;
} AsmBuf;

typedef struct {
    int64_t total_lines;
    int64_t emitted_lines;
    int64_t dropped_lines;
    int64_t rewritten_lines;
    int64_t r10_base_slot;
    int64_t r10_valid;
} RewriteStats;

static uint64_t asr_mix(uint64_t h, uint64_t v) {
    return (h ^ v) * ASR_HASH_PRIME;
}

static uint64_t asr_next_rng(uint64_t state) {
    return (state * 6364136223846793005ULL) + 1442695040888963407ULL;
}

static AsrArena asr_arena_make(size_t cap) {
    AsrArena a;
    a.base = (uint8_t *)calloc(cap, 1);
    if (!a.base) {
        abort();
    }
    a.pos = 0;
    a.cap = cap;
    return a;
}

static size_t asr_arena_phase(const AsrArena *a) {
    return a->pos;
}

static void asr_arena_rewind(AsrArena *a, size_t mark) {
    a->pos = mark;
}

static void asr_arena_destroy(AsrArena *a) {
    free(a->base);
    a->base = NULL;
    a->pos = 0;
    a->cap = 0;
}

static uint8_t *asr_arena_alloc(AsrArena *a, size_t bytes) {
    size_t aligned = (bytes + 7u) & ~(size_t)7u;
    if (aligned > a->cap - a->pos) {
        abort();
    }
    uint8_t *p = a->base + a->pos;
    a->pos += aligned;
    return p;
}

static StrView sv_from_cstr(const char *s) {
    StrView v = {s, (int64_t)strlen(s)};
    return v;
}

static bool sv_eq(StrView a, StrView b) {
    if (a.len != b.len) {
        return false;
    }
    return a.len == 0 || memcmp(a.data, b.data, (size_t)a.len) == 0;
}

static bool sv_eq_cstr(StrView a, const char *lit) {
    int64_t n = (int64_t)strlen(lit);
    if (a.len != n) {
        return false;
    }
    return n == 0 || memcmp(a.data, lit, (size_t)n) == 0;
}

static StrView sv_substring_view(StrView text, int64_t start, int64_t len) {
    if (start < 0 || len < 0 || start > text.len || len > text.len - start) {
        abort();
    }
    StrView v = {text.data + start, len};
    return v;
}

static StrView sv_substring_copy(AsrArena *arena, StrView text, int64_t start, int64_t len) {
    if (start < 0 || len < 0 || start > text.len || len > text.len - start) {
        abort();
    }
    uint8_t *dst = asr_arena_alloc(arena, (size_t)len);
    if (len > 0) {
        memcpy(dst, text.data + start, (size_t)len);
    }
    StrView v = {(const char *)dst, len};
    return v;
}

static StrView asr_reg_name(int64_t reg) {
    switch (reg) {
        case 0: return sv_from_cstr("%rax");
        case 1: return sv_from_cstr("%rcx");
        case 2: return sv_from_cstr("%rdx");
        case 3: return sv_from_cstr("%rbx");
        case 4: return sv_from_cstr("%rsp");
        case 5: return sv_from_cstr("%rbp");
        case 6: return sv_from_cstr("%rsi");
        case 7: return sv_from_cstr("%rdi");
        case 8: return sv_from_cstr("%r8");
        case 9: return sv_from_cstr("%r9");
        case 10: return sv_from_cstr("%r10");
        case 11: return sv_from_cstr("%r11");
        case 12: return sv_from_cstr("%r12");
        case 13: return sv_from_cstr("%r13");
        case 14: return sv_from_cstr("%r14");
        default: return sv_from_cstr("%r15");
    }
}

static AsmBuf asm_buf_with_capacity(AsrArena *arena, int64_t capacity) {
    int64_t cap = capacity < 64 ? 64 : capacity;
    AsmBuf b;
    b.slots = asr_arena_alloc(arena, (size_t)cap);
    b.cap = cap;
    b.len = 0;
    return b;
}

static void asm_buf_grow(AsrArena *arena, AsmBuf *buf, int64_t needed) {
    int64_t doubled = buf->cap * 2;
    int64_t next_cap = doubled < needed ? needed : doubled;
    uint8_t *bigger = asr_arena_alloc(arena, (size_t)next_cap);
    if (buf->len > 0) {
        memcpy(bigger, buf->slots, (size_t)buf->len);
    }
    buf->slots = bigger;
    buf->cap = next_cap;
}

static void asm_buf_reserve(AsrArena *arena, AsmBuf *buf, int64_t needed) {
    if (needed > buf->cap) {
        asm_buf_grow(arena, buf, needed);
    }
}

static void asm_buf_copy_str(AsmBuf *buf, int64_t off, StrView s, int64_t n) {
    for (int64_t i = 0; i < n; i++) {
        buf->slots[off + i] = (uint8_t)s.data[i];
    }
}

static void asm_buf_append_byte(AsrArena *arena, AsmBuf *buf, uint8_t b) {
    int64_t off = buf->len;
    asm_buf_reserve(arena, buf, off + 1);
    buf->slots[off] = b;
    buf->len = off + 1;
}

static void asm_buf_append_str(AsrArena *arena, AsmBuf *buf, StrView s) {
    int64_t n = s.len;
    int64_t off = buf->len;
    if (n > 0) {
        asm_buf_reserve(arena, buf, off + n);
        asm_buf_copy_str(buf, off, s, n);
        buf->len = off + n;
    }
}

static void asm_buf_append_2(AsrArena *arena, AsmBuf *buf, StrView a, StrView b) {
    int64_t na = a.len;
    int64_t nb = b.len;
    int64_t off = buf->len;
    int64_t total = na + nb;
    asm_buf_reserve(arena, buf, off + total);
    asm_buf_copy_str(buf, off, a, na);
    asm_buf_copy_str(buf, off + na, b, nb);
    buf->len = off + total;
}

static void asm_buf_append_3(
    AsrArena *arena, AsmBuf *buf, StrView a, StrView b, StrView c
) {
    int64_t na = a.len;
    int64_t nb = b.len;
    int64_t nc = c.len;
    int64_t off = buf->len;
    int64_t total = na + nb + nc;
    asm_buf_reserve(arena, buf, off + total);
    asm_buf_copy_str(buf, off, a, na);
    asm_buf_copy_str(buf, off + na, b, nb);
    asm_buf_copy_str(buf, off + na + nb, c, nc);
    buf->len = off + total;
}

static void asm_buf_append_4(
    AsrArena *arena, AsmBuf *buf, StrView a, StrView b, StrView c, StrView d
) {
    int64_t na = a.len;
    int64_t nb = b.len;
    int64_t nc = c.len;
    int64_t nd = d.len;
    int64_t off = buf->len;
    int64_t total = na + nb + nc + nd;
    asm_buf_reserve(arena, buf, off + total);
    asm_buf_copy_str(buf, off, a, na);
    asm_buf_copy_str(buf, off + na, b, nb);
    asm_buf_copy_str(buf, off + na + nb, c, nc);
    asm_buf_copy_str(buf, off + na + nb + nc, d, nd);
    buf->len = off + total;
}

static void asm_buf_append_5(
    AsrArena *arena,
    AsmBuf *buf,
    StrView a,
    StrView b,
    StrView c,
    StrView d,
    StrView e
) {
    int64_t na = a.len;
    int64_t nb = b.len;
    int64_t nc = c.len;
    int64_t nd = d.len;
    int64_t ne = e.len;
    int64_t off = buf->len;
    int64_t total = na + nb + nc + nd + ne;
    asm_buf_reserve(arena, buf, off + total);
    asm_buf_copy_str(buf, off, a, na);
    asm_buf_copy_str(buf, off + na, b, nb);
    asm_buf_copy_str(buf, off + na + nb, c, nc);
    asm_buf_copy_str(buf, off + na + nb + nc, d, nd);
    asm_buf_copy_str(buf, off + na + nb + nc + nd, e, ne);
    buf->len = off + total;
}

static void asm_buf_append_uint(AsrArena *arena, AsmBuf *buf, int64_t val) {
    uint8_t digits[24];
    int64_t n = 0;
    int64_t x = val;
    if (x == 0) {
        digits[0] = (uint8_t)'0';
        n = 1;
    } else {
        while (x > 0) {
            int64_t q = x / 10;
            int64_t r = x - (q * 10);
            digits[n] = (uint8_t)(48 + r);
            n++;
            x = q;
        }
    }
    int64_t off = buf->len;
    asm_buf_reserve(arena, buf, off + n);
    for (int64_t i = 0; i < n; i++) {
        buf->slots[off + i] = digits[n - 1 - i];
    }
    buf->len = off + n;
}

static void asm_buf_append_reg(AsrArena *arena, AsmBuf *buf, int64_t reg) {
    StrView name = asr_reg_name(reg);
    int64_t off = buf->len;
    asm_buf_reserve(arena, buf, off + name.len);
    asm_buf_copy_str(buf, off, name, name.len);
    buf->len = off + name.len;
}

static void asm_buf_append_slot(AsrArena *arena, AsmBuf *buf, int64_t slot) {
    int64_t off = buf->len;
    asm_buf_reserve(arena, buf, off + 16);
    asm_buf_append_byte(arena, buf, (uint8_t)'-');
    asm_buf_append_uint(arena, buf, slot);
    asm_buf_append_str(arena, buf, sv_from_cstr("(%rbp)"));
}

static StrView asm_buf_to_string(AsrArena *arena, const AsmBuf *buf) {
    uint8_t *out = asr_arena_alloc(arena, (size_t)buf->len);
    if (buf->len > 0) {
        memcpy(out, buf->slots, (size_t)buf->len);
    }
    StrView v = {(const char *)out, buf->len};
    return v;
}

static StrView asr_generate_stream(AsrArena *arena, int64_t nfuncs, uint64_t seed) {
    AsmBuf buf = asm_buf_with_capacity(arena, 2048);
    uint64_t rng = seed;
    for (int64_t f = 0; f < nfuncs; f++) {
        asm_buf_append_str(arena, &buf, sv_from_cstr("    .globl fn_"));
        asm_buf_append_uint(arena, &buf, f);
        asm_buf_append_byte(arena, &buf, (uint8_t)'\n');
        asm_buf_append_str(arena, &buf, sv_from_cstr("fn_"));
        asm_buf_append_uint(arena, &buf, f);
        asm_buf_append_str(arena, &buf, sv_from_cstr(":\n"));
        asm_buf_append_str(arena, &buf, sv_from_cstr("    pushq %rbp\n"));
        asm_buf_append_str(arena, &buf, sv_from_cstr("    movq %rsp, %rbp\n"));
        asm_buf_append_str(arena, &buf, sv_from_cstr("    subq $"));
        asm_buf_append_uint(arena, &buf, (4 + (f & 7)) * 16);
        asm_buf_append_str(arena, &buf, sv_from_cstr(", %rsp\n"));
        for (int64_t k = 0; k < 14; k++) {
            rng = asr_next_rng(rng);
            uint64_t r = rng >> 16;
            int64_t pat = (int64_t)(r % 8ULL);
            int64_t ra = (int64_t)((r >> 4) % 12ULL);
            int64_t rb = (int64_t)((r >> 9) % 12ULL);
            int64_t r1 = (ra == 4 || ra == 5 || ra == 10) ? ((ra & 3) + 6) : ra;
            int64_t r2 = (rb == 4 || rb == 5 || rb == 10) ? ((rb & 3) + 8) : rb;
            int64_t slot = (1 + (int64_t)((r >> 14) & 7ULL)) * 8;
            if (pat == 0) {
                asm_buf_append_str(arena, &buf, sv_from_cstr("    movq "));
                asm_buf_append_reg(arena, &buf, r1);
                asm_buf_append_str(arena, &buf, sv_from_cstr(", "));
                asm_buf_append_slot(arena, &buf, slot);
                asm_buf_append_byte(arena, &buf, (uint8_t)'\n');
                asm_buf_append_str(arena, &buf, sv_from_cstr("    movq "));
                asm_buf_append_slot(arena, &buf, slot);
                asm_buf_append_str(arena, &buf, sv_from_cstr(", "));
                asm_buf_append_reg(arena, &buf, r2);
                asm_buf_append_byte(arena, &buf, (uint8_t)'\n');
            } else if (pat == 1) {
                asm_buf_append_4(
                    arena, &buf,
                    sv_from_cstr("    movq "), asr_reg_name(r1),
                    sv_from_cstr(", "), asr_reg_name(r1));
                asm_buf_append_byte(arena, &buf, (uint8_t)'\n');
            } else if (pat == 2) {
                asm_buf_append_str(arena, &buf, sv_from_cstr("    xorl %eax, %eax\n"));
                asm_buf_append_str(arena, &buf, sv_from_cstr("    movl %eax, %eax\n"));
            } else if (pat == 3) {
                asm_buf_append_str(arena, &buf, sv_from_cstr("    leaq "));
                asm_buf_append_slot(arena, &buf, slot);
                asm_buf_append_str(arena, &buf, sv_from_cstr(", %r10\n"));
                asm_buf_append_str(arena, &buf, sv_from_cstr("    movq (%r10), "));
                asm_buf_append_reg(arena, &buf, r2);
                asm_buf_append_byte(arena, &buf, (uint8_t)'\n');
            } else if (pat == 4) {
                asm_buf_append_str(arena, &buf, sv_from_cstr("    jmp .L_"));
                asm_buf_append_uint(arena, &buf, f);
                asm_buf_append_byte(arena, &buf, (uint8_t)'_');
                asm_buf_append_uint(arena, &buf, k);
                asm_buf_append_byte(arena, &buf, (uint8_t)'\n');
                asm_buf_append_str(arena, &buf, sv_from_cstr(".L_"));
                asm_buf_append_uint(arena, &buf, f);
                asm_buf_append_byte(arena, &buf, (uint8_t)'_');
                asm_buf_append_uint(arena, &buf, k);
                asm_buf_append_str(arena, &buf, sv_from_cstr(":\n"));
            } else if (pat == 5) {
                asm_buf_append_5(
                    arena, &buf,
                    sv_from_cstr("    addq "), asr_reg_name(r1),
                    sv_from_cstr(", "), asr_reg_name(r2), sv_from_cstr("\n"));
                asm_buf_append_str(arena, &buf, sv_from_cstr("    call helper_"));
                asm_buf_append_uint(arena, &buf, (f + k) & 15);
                asm_buf_append_byte(arena, &buf, (uint8_t)'\n');
            } else if (pat == 6) {
                asm_buf_append_str(arena, &buf, sv_from_cstr("    movq "));
                asm_buf_append_slot(arena, &buf, slot);
                asm_buf_append_str(arena, &buf, sv_from_cstr(", "));
                asm_buf_append_reg(arena, &buf, r1);
                asm_buf_append_byte(arena, &buf, (uint8_t)'\n');
                asm_buf_append_str(arena, &buf, sv_from_cstr("    jne .L_"));
                asm_buf_append_uint(arena, &buf, f);
                asm_buf_append_byte(arena, &buf, (uint8_t)'_');
                asm_buf_append_uint(arena, &buf, k + 1);
                asm_buf_append_byte(arena, &buf, (uint8_t)'\n');
            } else {
                asm_buf_append_5(
                    arena, &buf,
                    sv_from_cstr("    movq "), asr_reg_name(r1),
                    sv_from_cstr(", "), asr_reg_name(r2), sv_from_cstr("\n"));
                asm_buf_append_str(arena, &buf, sv_from_cstr("    subq $8, "));
                asm_buf_append_reg(arena, &buf, r2);
                asm_buf_append_byte(arena, &buf, (uint8_t)'\n');
            }
        }
        asm_buf_append_str(arena, &buf, sv_from_cstr("    addq $"));
        asm_buf_append_uint(arena, &buf, (4 + (f & 7)) * 16);
        asm_buf_append_str(arena, &buf, sv_from_cstr(", %rsp\n"));
        asm_buf_append_str(arena, &buf, sv_from_cstr("    popq %rbp\n"));
        asm_buf_append_str(arena, &buf, sv_from_cstr("    ret\n"));
    }
    return asm_buf_to_string(arena, &buf);
}

static int64_t asr_parse_reg_id(StrView tok) {
    if (sv_eq_cstr(tok, "%rax") || sv_eq_cstr(tok, "%eax")) return 0;
    if (sv_eq_cstr(tok, "%rcx") || sv_eq_cstr(tok, "%ecx")) return 1;
    if (sv_eq_cstr(tok, "%rdx") || sv_eq_cstr(tok, "%edx")) return 2;
    if (sv_eq_cstr(tok, "%rbx") || sv_eq_cstr(tok, "%ebx")) return 3;
    if (sv_eq_cstr(tok, "%rsp")) return 4;
    if (sv_eq_cstr(tok, "%rbp")) return 5;
    if (sv_eq_cstr(tok, "%rsi") || sv_eq_cstr(tok, "%esi")) return 6;
    if (sv_eq_cstr(tok, "%rdi") || sv_eq_cstr(tok, "%edi")) return 7;
    if (sv_eq_cstr(tok, "%r8")) return 8;
    if (sv_eq_cstr(tok, "%r9")) return 9;
    if (sv_eq_cstr(tok, "%r10")) return 10;
    if (sv_eq_cstr(tok, "%r11")) return 11;
    if (sv_eq_cstr(tok, "%r12")) return 12;
    if (sv_eq_cstr(tok, "%r13")) return 13;
    if (sv_eq_cstr(tok, "%r14")) return 14;
    if (sv_eq_cstr(tok, "%r15")) return 15;
    return -1;
}

static int64_t asr_parse_uint_range(StrView text, int64_t start, int64_t len) {
    int64_t acc = 0;
    for (int64_t i = 0; i < len; i++) {
        int64_t c = (unsigned char)text.data[start + i];
        if (c >= 48 && c <= 57) {
            acc = (acc * 10) + (c - 48);
        }
    }
    return acc;
}

static OperandDesc asr_parse_operand(StrView text, int64_t start, int64_t len) {
    if (len <= 0) {
        OperandDesc d = {start, 0, OP_NONE, -1, 0, 0};
        return d;
    }
    StrView view = sv_substring_view(text, start, len);
    int64_t c0 = (unsigned char)view.data[0];
    if (c0 == 37) {
        int64_t rid = asr_parse_reg_id(view);
        OperandDesc d = {start, len, OP_REG, rid, 0, 1};
        return d;
    }
    if (c0 == 36) {
        int64_t v = asr_parse_uint_range(text, start + 1, len - 1);
        OperandDesc d = {start, len, OP_IMM, -1, v, 2};
        return d;
    }
    if (c0 == 45) {
        int64_t p = 1;
        while (p < len && (unsigned char)view.data[p] != 40) {
            p++;
        }
        int64_t disp = asr_parse_uint_range(text, start + 1, p - 1);
        bool is_rbp = (p + 5 < len) &&
                      sv_eq_cstr(sv_substring_view(text, start + p, len - p), "(%rbp)");
        if (is_rbp) {
            OperandDesc d = {start, len, OP_STACK_MEM, 5, disp, 4};
            return d;
        }
        OperandDesc d = {start, len, OP_REG_MEM, -1, disp, 8};
        return d;
    }
    if (c0 == 40) {
        if (sv_eq_cstr(view, "(%r10)")) {
            OperandDesc d = {start, len, OP_REG_MEM, 10, 0, 16};
            return d;
        }
        OperandDesc d = {start, len, OP_REG_MEM, -1, 0, 8};
        return d;
    }
    OperandDesc d = {start, len, OP_SYM, -1, 0, 32};
    return d;
}

static ParsedLine asr_parse_line(StrView text, int64_t line_start, int64_t line_len) {
    int64_t p = line_start;
    int64_t end = line_start + line_len;
    while (p < end && (unsigned char)text.data[p] == 32) {
        p++;
    }
    if (p >= end) {
        ParsedLine pl = {line_start, line_len, p, 0, 0, 0, 0, 0, LK_OTHER, 0};
        return pl;
    }
    int64_t mn_start = p;
    while (p < end && (unsigned char)text.data[p] != 32) {
        p++;
    }
    int64_t mn_len = p - mn_start;
    int64_t last_ch = (unsigned char)text.data[p - 1];
    if (last_ch == 58) {
        ParsedLine pl = {line_start, line_len, mn_start, mn_len - 1, 0, 0, 0, 0, LK_LABEL, 1};
        return pl;
    }
    StrView mn_view = sv_substring_view(text, mn_start, mn_len);
    int64_t kind = LK_OTHER;
    if (sv_eq_cstr(mn_view, "movq")) kind = LK_MOVQ;
    else if (sv_eq_cstr(mn_view, "movl")) kind = LK_MOVL;
    else if (sv_eq_cstr(mn_view, "xorl")) kind = LK_XORL;
    else if (sv_eq_cstr(mn_view, "leaq")) kind = LK_LEAQ;
    else if (sv_eq_cstr(mn_view, "addq") || sv_eq_cstr(mn_view, "subq")) kind = LK_ALU;
    else if (sv_eq_cstr(mn_view, "jmp")) kind = LK_JMP;
    else if (sv_eq_cstr(mn_view, "jne")) kind = LK_JCC;
    else if (sv_eq_cstr(mn_view, "call")) kind = LK_CALL;
    else if (sv_eq_cstr(mn_view, "ret")) kind = LK_RET;

    while (p < end && (unsigned char)text.data[p] == 32) {
        p++;
    }
    int64_t op1_start = p;
    int64_t comma = -1;
    for (int64_t q = p; q < end; q++) {
        if ((unsigned char)text.data[q] == 44) {
            comma = q;
            break;
        }
    }
    if (comma < 0) {
        ParsedLine pl = {
            line_start, line_len, mn_start, mn_len,
            op1_start, end - op1_start, 0, 0, kind, 2
        };
        return pl;
    }
    int64_t op1_len = comma - op1_start;
    int64_t op2_start = comma + 1;
    while (op2_start < end && (unsigned char)text.data[op2_start] == 32) {
        op2_start++;
    }
    int64_t op2_len = end - op2_start;
    ParsedLine pl = {
        line_start, line_len, mn_start, mn_len,
        op1_start, op1_len, op2_start, op2_len, kind, 4
    };
    return pl;
}

static void asr_owners_clear_all(int64_t *owners) {
    for (int64_t i = 0; i < 16; i++) {
        owners[i] = -1;
    }
}

static void asr_owners_clear_call(int64_t *owners) {
    owners[0] = -1;
    owners[1] = -1;
    owners[2] = -1;
    owners[6] = -1;
    owners[7] = -1;
    owners[8] = -1;
    owners[9] = -1;
    owners[10] = -1;
    owners[11] = -1;
}

static void asr_owners_clear_slot(int64_t *owners, int64_t slot) {
    for (int64_t i = 0; i < 16; i++) {
        if (owners[i] == slot) {
            owners[i] = -1;
        }
    }
}

static int64_t asr_owners_find_slot(const int64_t *owners, int64_t slot) {
    for (int64_t i = 0; i < 16; i++) {
        if (owners[i] == slot) {
            return i;
        }
    }
    return -1;
}

static int64_t asr_owners_mask(const int64_t *owners) {
    int64_t m = 0;
    for (int64_t i = 0; i < 16; i++) {
        if (owners[i] >= 0) {
            m |= (int64_t)(1ULL << (unsigned)i);
        }
    }
    return m;
}

static OperandDesc asr_normalize_operand(
    StrView text, OperandDesc op, int64_t r10_slot, int64_t r10_valid
) {
    if (op.kind == OP_REG_MEM && op.reg_id == 10 && r10_valid == 1) {
        OperandDesc out = {op.start, op.len, OP_REG_MEM, 10, r10_slot, op.flags | 64};
        return out;
    }
    if (op.kind == OP_SYM && op.len > 2) {
        StrView pfx = sv_substring_view(text, op.start, 2);
        if (sv_eq_cstr(pfx, ".L")) {
            OperandDesc out = {op.start, op.len, OP_SYM, -1, op.disp, op.flags | 128};
            return out;
        }
        return op;
    }
    return op;
}

static ParsedLine asr_annotate_parsed_line(
    StrView text, ParsedLine pl, ParsedLine prev
) {
    int64_t extra = (pl.kind == LK_MOVQ && prev.kind == LK_MOVQ) ? 8 : 0;
    int64_t dir_flag = 0;
    if (pl.kind == LK_OTHER && pl.mn_len >= 6) {
        if (sv_eq_cstr(sv_substring_view(text, pl.mn_start, 6), ".globl")) {
            dir_flag = 16;
        }
    }
    ParsedLine out = {
        pl.line_start, pl.line_len, pl.mn_start, pl.mn_len,
        pl.op1_start, pl.op1_len, pl.op2_start, pl.op2_len,
        pl.kind, pl.flags | extra | dir_flag
    };
    return out;
}

static RewrittenLine asr_classify_line(
    AsrArena *arena,
    StrView text,
    ParsedLine parsed,
    OperandDesc src,
    OperandDesc dst,
    int64_t *owners,
    RewriteStats *stats,
    int64_t line_idx
) {
    int64_t action = ACT_EMIT_ORIG;
    int64_t out_op = parsed.kind;
    int64_t new_src = src.reg_id;
    int64_t new_dst = dst.reg_id;
    int64_t slot_key = -1;
    int64_t digest = (line_idx * 131) + parsed.kind;

    if (parsed.kind == LK_LABEL) {
        asr_owners_clear_all(owners);
        stats->r10_valid = 0;
    } else if (parsed.kind == LK_CALL) {
        asr_owners_clear_call(owners);
        stats->r10_valid = 0;
    } else if (parsed.kind == LK_LEAQ) {
        if (src.kind == OP_STACK_MEM && dst.kind == OP_REG && dst.reg_id == 10) {
            stats->r10_base_slot = src.disp;
            stats->r10_valid = 1;
            slot_key = src.disp;
        } else {
            stats->r10_valid = 0;
        }
        if (dst.kind == OP_REG && dst.reg_id >= 0) {
            owners[dst.reg_id] = -1;
        }
    } else if (parsed.kind == LK_MOVQ) {
        if (src.kind == OP_REG && dst.kind == OP_REG &&
            src.reg_id == dst.reg_id && src.reg_id >= 0) {
            action = ACT_DROP;
        } else if (src.kind == OP_REG && dst.kind == OP_STACK_MEM && src.reg_id >= 0) {
            slot_key = dst.disp;
            asr_owners_clear_slot(owners, dst.disp);
            owners[src.reg_id] = dst.disp;
            stats->r10_valid = 0;
        } else if (src.kind == OP_STACK_MEM && dst.kind == OP_REG && dst.reg_id >= 0) {
            int64_t holder = asr_owners_find_slot(owners, src.disp);
            slot_key = src.disp;
            if (holder == dst.reg_id) {
                action = ACT_DROP;
            } else if (holder >= 0) {
                action = ACT_MOV_REG_REG;
                new_src = holder;
                new_dst = dst.reg_id;
                owners[dst.reg_id] = src.disp;
            } else {
                owners[dst.reg_id] = src.disp;
            }
        } else if (src.kind == OP_REG_MEM && src.reg_id == 10 &&
                   dst.kind == OP_REG && dst.reg_id >= 0 && stats->r10_valid == 1) {
            action = ACT_MOV_SLOT_REG;
            slot_key = stats->r10_base_slot;
            new_dst = dst.reg_id;
            owners[dst.reg_id] = stats->r10_base_slot;
            stats->r10_valid = 0;
        } else {
            if (dst.kind == OP_REG && dst.reg_id >= 0) {
                owners[dst.reg_id] = -1;
            }
            stats->r10_valid = 0;
        }
    } else if (parsed.kind == LK_ALU || parsed.kind == LK_XORL || parsed.kind == LK_MOVL) {
        if (dst.kind == OP_REG && dst.reg_id >= 0) {
            owners[dst.reg_id] = -1;
        }
        stats->r10_valid = 0;
    } else {
        if (parsed.kind == LK_RET) {
            asr_owners_clear_all(owners);
        }
        stats->r10_valid = 0;
    }

    if (action != ACT_EMIT_ORIG && parsed.mn_len > 0) {
        StrView mn_copy = sv_substring_copy(arena, text, parsed.mn_start, parsed.mn_len);
        digest += mn_copy.len + (int64_t)(unsigned char)mn_copy.data[0];
    }

    RewrittenLine rec = {
        parsed, src, dst, action, out_op, new_src, new_dst,
        slot_key, asr_owners_mask(owners), line_idx, digest
    };
    return rec;
}

static void asr_emit_record(
    AsrArena *arena,
    StrView text,
    RewrittenLine rec,
    AsmBuf *out,
    RewriteStats *stats
) {
    if (rec.action == ACT_DROP) {
        stats->dropped_lines += 1;
    } else if (rec.action == ACT_MOV_REG_REG) {
        asm_buf_append_5(
            arena, out,
            sv_from_cstr("    movq "), asr_reg_name(rec.new_src_reg),
            sv_from_cstr(", "), asr_reg_name(rec.new_dst_reg), sv_from_cstr("\n"));
        stats->emitted_lines += 1;
        stats->rewritten_lines += 1;
    } else if (rec.action == ACT_MOV_SLOT_REG) {
        asm_buf_append_str(arena, out, sv_from_cstr("    movq "));
        asm_buf_append_slot(arena, out, rec.slot_key);
        asm_buf_append_3(
            arena, out, sv_from_cstr(", "), asr_reg_name(rec.new_dst_reg), sv_from_cstr("\n"));
        stats->emitted_lines += 1;
        stats->rewritten_lines += 1;
    } else {
        StrView line_view =
            sv_substring_view(text, rec.parsed.line_start, rec.parsed.line_len);
        asm_buf_append_2(arena, out, line_view, sv_from_cstr("\n"));
        stats->emitted_lines += 1;
    }
}

static bool asr_check_pair_drop_pending(
    StrView text, const RewrittenLine *pending, const RewrittenLine *cur
) {
    return pending->parsed.kind == LK_JMP &&
           cur->parsed.kind == LK_LABEL &&
           pending->parsed.op1_len > 0 &&
           pending->parsed.op1_len == cur->parsed.mn_len &&
           sv_eq(
               sv_substring_view(text, pending->parsed.op1_start, pending->parsed.op1_len),
               sv_substring_view(text, cur->parsed.mn_start, cur->parsed.mn_len));
}

static bool asr_check_pair_drop_cur(
    StrView text, const RewrittenLine *pending, const RewrittenLine *cur
) {
    return pending->parsed.kind == LK_XORL &&
           cur->parsed.kind == LK_MOVL &&
           pending->src.reg_id == 0 &&
           pending->dst.reg_id == 0 &&
           cur->src.reg_id == 0 &&
           cur->dst.reg_id == 0 &&
           sv_eq(
               sv_substring_view(text, pending->parsed.op1_start, pending->parsed.op1_len),
               sv_substring_view(text, cur->parsed.op1_start, cur->parsed.op1_len));
}

static RewrittenLine asr_empty_rewritten(void) {
    RewrittenLine r = {
        {0, 0, 0, 0, 0, 0, 0, 0, LK_OTHER, 0},
        {0, 0, OP_NONE, -1, 0, 0},
        {0, 0, OP_NONE, -1, 0, 0},
        ACT_DROP, LK_OTHER, -1, -1, -1, 0, 0, 0
    };
    return r;
}

static uint64_t asr_verify_emitted_tokens(
    AsrArena *arena,
    StrView emitted,
    int64_t expected_lines,
    const int64_t *weights,
    uint64_t seed
) {
    int64_t n = emitted.len;
    int64_t pos = 0;
    int64_t nl_count = 0;
    uint64_t h = seed;
    while (pos < n) {
        int64_t scan = pos;
        while (scan < n && (unsigned char)emitted.data[scan] != 10) {
            scan++;
        }
        int64_t p = pos;
        while (p < scan && (unsigned char)emitted.data[p] == 32) {
            p++;
        }
        int64_t t_start = p;
        while (p < scan && (unsigned char)emitted.data[p] != 32) {
            p++;
        }
        int64_t t_len = p - t_start;
        if (t_len > 0) {
            StrView tok = sv_substring_copy(arena, emitted, t_start, t_len);
            int64_t c0 = (unsigned char)tok.data[0];
            int64_t w = weights[c0 & 15];
            h = asr_mix(h, (uint64_t)((t_len * w) + c0));
        }
        if (scan < n) {
            nl_count++;
        }
        h = asr_mix(h, (uint64_t)(scan - pos));
        pos = scan + 1;
    }
    if (nl_count != expected_lines) {
        fprintf(stderr, "asm_stream_rewrite: emitted newline count mismatch\n");
        abort();
    }
    return h;
}

static uint64_t asr_run_round(
    AsrArena *arena,
    int64_t nfuncs,
    uint64_t seed,
    int64_t *owners,
    const int64_t *weights
) {
    StrView src_text = asr_generate_stream(arena, nfuncs, seed);
    int64_t src_len = src_text.len;
    AsmBuf out = asm_buf_with_capacity(arena, 512);
    RewriteStats stats = {0, 0, 0, 0, 0, 0};
    RewrittenLine pending = asr_empty_rewritten();
    ParsedLine prev_parsed = {0, 0, 0, 0, 0, 0, 0, 0, LK_OTHER, 0};
    bool has_pending = false;
    int64_t pos = 0;
    int64_t line_idx = 0;
    uint64_t rec_hash = seed;

    asr_owners_clear_all(owners);
    while (pos < src_len) {
        int64_t scan = pos;
        while (scan < src_len && (unsigned char)src_text.data[scan] != 10) {
            scan++;
        }
        int64_t line_len = scan - pos;
        ParsedLine raw_parsed = asr_parse_line(src_text, pos, line_len);
        ParsedLine parsed = asr_annotate_parsed_line(src_text, raw_parsed, prev_parsed);
        OperandDesc raw_src = asr_parse_operand(src_text, parsed.op1_start, parsed.op1_len);
        OperandDesc raw_dst = asr_parse_operand(src_text, parsed.op2_start, parsed.op2_len);
        OperandDesc src_op = asr_normalize_operand(
            src_text, raw_src, stats.r10_base_slot, stats.r10_valid);
        OperandDesc dst_op = asr_normalize_operand(
            src_text, raw_dst, stats.r10_base_slot, stats.r10_valid);
        RewrittenLine cur = asr_classify_line(
            arena, src_text, parsed, src_op, dst_op, owners, &stats, line_idx);
        prev_parsed = parsed;
        stats.total_lines += 1;
        rec_hash = asr_mix(rec_hash, (uint64_t)(cur.digest + parsed.flags));
        rec_hash = asr_mix(rec_hash, (uint64_t)(cur.owner_mask + src_op.flags));
        if (has_pending) {
            if (asr_check_pair_drop_pending(src_text, &pending, &cur)) {
                stats.dropped_lines += 1;
                pending = cur;
            } else if (asr_check_pair_drop_cur(src_text, &pending, &cur)) {
                asr_emit_record(arena, src_text, pending, &out, &stats);
                stats.dropped_lines += 1;
                has_pending = false;
            } else {
                asr_emit_record(arena, src_text, pending, &out, &stats);
                pending = cur;
            }
        } else {
            pending = cur;
            has_pending = true;
        }
        line_idx++;
        pos = scan + 1;
    }
    if (has_pending) {
        asr_emit_record(arena, src_text, pending, &out, &stats);
    }

    if ((stats.emitted_lines + stats.dropped_lines) != stats.total_lines ||
        stats.emitted_lines <= 0 ||
        stats.dropped_lines <= 0 ||
        stats.rewritten_lines <= 0 ||
        out.len <= 0 ||
        out.slots[out.len - 1] != (uint8_t)'\n') {
        fprintf(stderr, "asm_stream_rewrite: conservation invariant failed\n");
        abort();
    }

    StrView emitted_str = asm_buf_to_string(arena, &out);
    uint64_t h =
        asr_verify_emitted_tokens(arena, emitted_str, stats.emitted_lines, weights, rec_hash);
    for (int64_t i = 0; i < out.len; i++) {
        h = asr_mix(h, (uint64_t)out.slots[i]);
    }
    h = asr_mix(h, (uint64_t)stats.total_lines);
    h = asr_mix(h, (uint64_t)stats.emitted_lines);
    h = asr_mix(h, (uint64_t)stats.dropped_lines);
    return asr_mix(h, (uint64_t)stats.rewritten_lines);
}

static uint64_t asr_bench(int64_t nfuncs, int64_t rounds) {
    int64_t *owners = (int64_t *)calloc(16, sizeof(int64_t));
    int64_t *weights = (int64_t *)calloc(16, sizeof(int64_t));
    if (!owners || !weights) {
        abort();
    }
    for (int64_t i = 0; i < 16; i++) {
        owners[i] = -1;
        weights[i] = 3 + (i * 7);
    }
    int64_t cap_funcs = nfuncs < 64 ? 64 : nfuncs;
    AsrArena scratch = asr_arena_make((size_t)cap_funcs * 16384u);
    uint64_t acc = ASR_HASH_BASIS;
    for (int64_t round = 0; round < rounds; round++) {
        size_t phase = asr_arena_phase(&scratch);
        uint64_t next_acc = asr_run_round(&scratch, nfuncs, acc, owners, weights);
        asr_arena_rewind(&scratch, phase);
        acc = next_acc;
    }
    asr_arena_destroy(&scratch);
    free(owners);
    free(weights);
    return acc;
}

int main(int argc, char **argv) {
    int64_t nfuncs = argc > 1 ? strtoll(argv[1], 0, 10) : 0;
    int64_t rounds = argc > 2 ? strtoll(argv[2], 0, 10) : 0;
    printf("%" PRIu64 "\n", asr_bench(nfuncs, rounds));
    return 0;
}
