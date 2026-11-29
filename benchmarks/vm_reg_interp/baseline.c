/* benchmarks/vm_reg_interp/baseline.c - clang C baseline for vm_reg_interp.
 *
 * Equivalent to benchmarks/vm_reg_interp/bench.tl: 16-register, 24-opcode
 * register-file bytecode VM decoding packed 32-bit instructions over a
 * heap-allocated >=64 KB 64-bit memory buffer, a 256-entry lookup table, an
 * indirect jump table, and an explicit call-frame stack. Runs 3 deterministic
 * bytecode programs per round, asserts per-program invariants, and prints a
 * wrapping 64-bit FNV-1a checksum.
 */
#include <inttypes.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define VM_HASH_BASIS 0xcbf29ce484222325ULL
#define VM_HASH_PRIME 1099511628211ULL
#define VM_MAX_FRAMES 256

typedef struct {
    uint64_t value;
    uint64_t steps;
    uint64_t acc;
} VmResult;

typedef struct {
    uint32_t *data;
    int64_t len;
    int64_t cap;
} CodeBuf;

static uint64_t vm_mix(uint64_t h, uint64_t v) {
    return (h ^ v) * VM_HASH_PRIME;
}

static uint64_t vm_splitmix(uint64_t x) {
    uint64_t z = x + 0x9e3779b97f4a7c15ULL;
    z = (z ^ (z >> 30)) * 0xbf58476d1ce4e5b9ULL;
    z = (z ^ (z >> 27)) * 0x94d049bb133111ebULL;
    return z ^ (z >> 31);
}

static uint32_t vm_r(uint32_t op, uint32_t rd, uint32_t rs1, uint32_t rs2, uint32_t imm12) {
    return (op << 24) | ((rd & 15U) << 20) | ((rs1 & 15U) << 16) | ((rs2 & 15U) << 12) |
           (imm12 & 4095U);
}

static uint32_t vm_i(uint32_t op, uint32_t rd, uint32_t rs1, uint32_t imm16) {
    return (op << 24) | ((rd & 15U) << 20) | ((rs1 & 15U) << 16) | (imm16 & 65535U);
}

static CodeBuf vm_code_new(int64_t cap) {
    CodeBuf cb;
    cb.data = (uint32_t *)calloc((size_t)cap, sizeof(uint32_t));
    if (!cb.data) abort();
    cb.len = 0;
    cb.cap = cap;
    return cb;
}

static int64_t vm_emit(CodeBuf *cb, uint32_t ins) {
    if (cb->len >= cb->cap) abort();
    int64_t pos = cb->len;
    cb->data[pos] = ins;
    cb->len = pos + 1;
    return pos;
}

static void vm_patch(CodeBuf *cb, int64_t pos, int64_t target) {
    cb->data[pos] = (cb->data[pos] & 0xffff0000U) | ((uint32_t)target & 65535U);
}

static void vm_clear_regs(uint64_t regs[16]) {
    for (int64_t i = 0; i < 16; i++) {
        regs[i] = 0;
    }
}

/* Opcodes 0..23:
 *  0:HALT 1:LOADI 2:ADDI 3:ADD 4:SUB 5:MUL 6:DIV 7:MOD 8:AND 9:OR 10:XOR
 * 11:SHL 12:SHR 13:CMPLT 14:JMP 15:BEQ 16:BNE 17:BLT 18:JTAB 19:CALL
 * 20:RET 21:LOAD 22:STORE 23:TACC
 */
static VmResult vm_run(
    const uint32_t *code,
    const int64_t *jtab,
    uint64_t *mem,
    uint64_t mem_mask,
    const uint64_t *tbl,
    int64_t *frame_ret,
    int64_t *frame_dst,
    uint64_t *frame_save,
    uint64_t regs[16],
    uint64_t acc_init
) {
    int64_t pc = 0;
    int64_t sp = 0;
    uint64_t steps = 0;
    uint64_t acc = acc_init;
    int64_t running = 1;
    uint64_t ret_val = 0;

    while (running != 0) {
        uint32_t ins = code[pc];
        int64_t op = (int64_t)(ins >> 24);
        int64_t rd = (int64_t)((ins >> 20) & 15U);
        int64_t rs1 = (int64_t)((ins >> 16) & 15U);
        int64_t rs2 = (int64_t)((ins >> 12) & 15U);
        uint64_t imm16 = (uint64_t)(ins & 65535U);
        uint64_t imm12 = (uint64_t)(ins & 4095U);
        pc = pc + 1;
        steps = steps + 1;

        switch (op) {
            case 0:
                ret_val = regs[rd];
                running = 0;
                break;
            case 1:
                regs[rd] = imm16;
                break;
            case 2: {
                uint64_t sext = imm16 >= 32768ULL ? (imm16 | 0xffffffffffff0000ULL) : imm16;
                regs[rd] = regs[rs1] + sext;
                break;
            }
            case 3:
                regs[rd] = regs[rs1] + regs[rs2];
                break;
            case 4:
                regs[rd] = regs[rs1] - regs[rs2];
                break;
            case 5:
                regs[rd] = regs[rs1] * regs[rs2];
                break;
            case 6: {
                uint64_t d = regs[rs2];
                regs[rd] = d == 0ULL ? 0ULL : (regs[rs1] / d);
                break;
            }
            case 7: {
                uint64_t d = regs[rs2];
                regs[rd] = d == 0ULL ? 0ULL : (regs[rs1] % d);
                break;
            }
            case 8:
                regs[rd] = regs[rs1] & regs[rs2];
                break;
            case 9:
                regs[rd] = regs[rs1] | regs[rs2];
                break;
            case 10:
                regs[rd] = regs[rs1] ^ regs[rs2];
                break;
            case 11: {
                uint64_t sh = (regs[rs2] + imm12) & 63ULL;
                regs[rd] = regs[rs1] << sh;
                break;
            }
            case 12: {
                uint64_t sh = (regs[rs2] + imm12) & 63ULL;
                regs[rd] = regs[rs1] >> sh;
                break;
            }
            case 13:
                regs[rd] = regs[rs1] < regs[rs2] ? 1ULL : 0ULL;
                break;
            case 14:
                pc = (int64_t)imm16;
                break;
            case 15:
                if (regs[rd] == regs[rs1]) pc = (int64_t)imm16;
                break;
            case 16:
                if (regs[rd] != regs[rs1]) pc = (int64_t)imm16;
                break;
            case 17:
                if (regs[rd] < regs[rs1]) pc = (int64_t)imm16;
                break;
            case 18: {
                int64_t idx = (int64_t)imm12 + (int64_t)(regs[rs1] & (uint64_t)rs2);
                pc = jtab[idx];
                break;
            }
            case 19: {
                if (sp >= VM_MAX_FRAMES) {
                    fprintf(stderr, "vm_reg_interp: call stack overflow\n");
                    abort();
                }
                int64_t base = sp * 4;
                frame_ret[sp] = pc;
                frame_dst[sp] = rd;
                frame_save[base] = regs[8];
                frame_save[base + 1] = regs[9];
                frame_save[base + 2] = regs[10];
                frame_save[base + 3] = regs[11];
                sp = sp + 1;
                pc = (int64_t)imm16;
                break;
            }
            case 20: {
                if (sp <= 0) {
                    fprintf(stderr, "vm_reg_interp: call stack underflow\n");
                    abort();
                }
                uint64_t val = regs[rd];
                sp = sp - 1;
                int64_t base = sp * 4;
                int64_t dst = frame_dst[sp];
                regs[8] = frame_save[base];
                regs[9] = frame_save[base + 1];
                regs[10] = frame_save[base + 2];
                regs[11] = frame_save[base + 3];
                regs[dst] = val;
                pc = frame_ret[sp];
                break;
            }
            case 21: {
                int64_t addr = (int64_t)((regs[rs1] + regs[rs2] + imm12) & mem_mask);
                regs[rd] = mem[addr];
                break;
            }
            case 22: {
                int64_t addr = (int64_t)((regs[rs1] + regs[rs2] + imm12) & mem_mask);
                mem[addr] = regs[rd];
                break;
            }
            case 23: {
                int64_t tidx = (int64_t)((regs[rs1] + imm12) & 255ULL);
                uint64_t nv = regs[rd] + (regs[rs2] ^ tbl[tidx]);
                regs[rd] = nv;
                acc = (acc ^ nv) * VM_HASH_PRIME;
                break;
            }
            default:
                fprintf(stderr, "vm_reg_interp: illegal opcode\n");
                abort();
        }
    }
    VmResult res = { ret_val, steps, acc };
    return res;
}

static CodeBuf vm_build_prefix(void) {
    CodeBuf c = vm_code_new(64);
    vm_emit(&c, vm_i(1, 15, 0, 0));
    vm_emit(&c, vm_i(1, 2, 0, 0));
    vm_emit(&c, vm_i(1, 3, 0, 39355));
    vm_emit(&c, vm_i(1, 4, 0, 0));
    vm_emit(&c, vm_i(1, 5, 0, 0));
    vm_emit(&c, vm_i(1, 7, 0, 13));
    vm_emit(&c, vm_i(1, 10, 0, 65535));
    int64_t lbl_fill = c.len;
    vm_emit(&c, vm_r(5, 1, 1, 3, 0));
    vm_emit(&c, vm_i(2, 1, 1, 10139));
    vm_emit(&c, vm_r(12, 6, 1, 15, 13));
    vm_emit(&c, vm_r(10, 1, 1, 6, 0));
    vm_emit(&c, vm_r(11, 6, 1, 15, 7));
    vm_emit(&c, vm_r(9, 11, 1, 6, 0));
    vm_emit(&c, vm_r(8, 11, 11, 10, 0));
    vm_emit(&c, vm_r(3, 6, 1, 11, 0));
    vm_emit(&c, vm_r(22, 6, 2, 15, 0));
    vm_emit(&c, vm_r(3, 4, 4, 6, 0));
    vm_emit(&c, vm_r(10, 5, 5, 6, 0));
    vm_emit(&c, vm_r(23, 7, 2, 6, 0));
    vm_emit(&c, vm_i(2, 2, 2, 1));
    vm_emit(&c, vm_i(17, 2, 0, (uint32_t)lbl_fill));
    vm_emit(&c, vm_i(1, 2, 0, 1));
    vm_emit(&c, vm_r(21, 6, 15, 15, 0));
    int64_t lbl_pref = c.len;
    vm_emit(&c, vm_r(21, 11, 2, 15, 0));
    vm_emit(&c, vm_r(3, 6, 6, 11, 0));
    vm_emit(&c, vm_r(22, 6, 2, 15, 0));
    vm_emit(&c, vm_i(2, 2, 2, 1));
    vm_emit(&c, vm_i(17, 2, 0, (uint32_t)lbl_pref));
    vm_emit(&c, vm_i(2, 2, 0, 65535));
    vm_emit(&c, vm_i(1, 3, 0, 0));
    int64_t lbl_diff = c.len;
    vm_emit(&c, vm_r(21, 6, 2, 15, 0));
    vm_emit(&c, vm_i(2, 11, 2, 65535));
    vm_emit(&c, vm_r(21, 10, 11, 15, 0));
    vm_emit(&c, vm_r(4, 6, 6, 10, 0));
    vm_emit(&c, vm_r(22, 6, 2, 15, 0));
    vm_emit(&c, vm_i(2, 2, 2, 65535));
    vm_emit(&c, vm_i(16, 2, 3, (uint32_t)lbl_diff));
    vm_emit(&c, vm_i(1, 2, 0, 0));
    vm_emit(&c, vm_i(1, 8, 0, 0));
    vm_emit(&c, vm_i(1, 9, 0, 0));
    int64_t lbl_ver = c.len;
    vm_emit(&c, vm_r(21, 6, 2, 15, 0));
    vm_emit(&c, vm_r(3, 8, 8, 6, 0));
    vm_emit(&c, vm_r(10, 9, 9, 6, 0));
    vm_emit(&c, vm_i(2, 2, 2, 1));
    vm_emit(&c, vm_i(17, 2, 0, (uint32_t)lbl_ver));
    int64_t p_f1 = vm_emit(&c, vm_i(16, 8, 4, 0));
    int64_t p_f2 = vm_emit(&c, vm_i(16, 9, 5, 0));
    vm_emit(&c, vm_i(1, 14, 0, 1));
    vm_emit(&c, vm_i(0, 7, 0, 0));
    int64_t lbl_fail = c.len;
    vm_emit(&c, vm_i(1, 14, 0, 0));
    vm_emit(&c, vm_i(0, 14, 0, 0));
    vm_patch(&c, p_f1, lbl_fail);
    vm_patch(&c, p_f2, lbl_fail);
    return c;
}

static CodeBuf vm_build_jtab(int64_t *jtab) {
    CodeBuf c = vm_code_new(96);
    vm_emit(&c, vm_i(1, 15, 0, 0));
    vm_emit(&c, vm_i(1, 2, 0, 0));
    vm_emit(&c, vm_i(1, 10, 0, 48271));
    vm_emit(&c, vm_i(1, 11, 0, 7));
    vm_emit(&c, vm_i(1, 12, 0, 0));
    vm_emit(&c, vm_i(1, 13, 0, 0));
    int64_t lbl_loop = c.len;
    vm_emit(&c, vm_r(21, 4, 3, 2, 0));
    vm_emit(&c, vm_r(10, 5, 1, 4, 0));
    vm_emit(&c, vm_i(2, 5, 5, 3));
    vm_emit(&c, vm_r(18, 0, 5, 7, 0));
    jtab[0] = c.len;
    vm_emit(&c, vm_r(5, 1, 1, 10, 0));
    vm_emit(&c, vm_i(2, 1, 1, 17));
    vm_emit(&c, vm_r(23, 11, 1, 4, 0));
    int64_t j0 = vm_emit(&c, vm_i(14, 0, 0, 0));
    jtab[1] = c.len;
    vm_emit(&c, vm_i(1, 9, 0, 15));
    vm_emit(&c, vm_r(8, 6, 4, 9, 0));
    vm_emit(&c, vm_i(2, 6, 6, 3));
    vm_emit(&c, vm_r(6, 7, 1, 6, 0));
    vm_emit(&c, vm_r(3, 1, 7, 4, 0));
    int64_t j1 = vm_emit(&c, vm_i(14, 0, 0, 0));
    jtab[2] = c.len;
    vm_emit(&c, vm_i(1, 9, 0, 31));
    vm_emit(&c, vm_r(8, 6, 4, 9, 0));
    vm_emit(&c, vm_i(2, 6, 6, 5));
    vm_emit(&c, vm_r(7, 8, 1, 6, 0));
    vm_emit(&c, vm_r(10, 1, 1, 8, 0));
    vm_emit(&c, vm_i(2, 1, 1, 29));
    int64_t j2 = vm_emit(&c, vm_i(14, 0, 0, 0));
    jtab[3] = c.len;
    vm_emit(&c, vm_r(11, 7, 1, 15, 5));
    vm_emit(&c, vm_r(12, 8, 4, 15, 3));
    vm_emit(&c, vm_r(9, 1, 7, 8, 0));
    vm_emit(&c, vm_r(22, 1, 3, 2, 0));
    int64_t j3 = vm_emit(&c, vm_i(14, 0, 0, 0));
    jtab[4] = c.len;
    vm_emit(&c, vm_r(12, 7, 1, 15, 7));
    vm_emit(&c, vm_i(1, 9, 0, 4095));
    vm_emit(&c, vm_r(8, 8, 4, 9, 0));
    vm_emit(&c, vm_r(4, 1, 7, 8, 0));
    vm_emit(&c, vm_r(23, 11, 2, 1, 1));
    int64_t j4 = vm_emit(&c, vm_i(14, 0, 0, 0));
    jtab[5] = c.len;
    vm_emit(&c, vm_r(13, 7, 1, 4, 0));
    vm_emit(&c, vm_r(3, 1, 1, 7, 0));
    vm_emit(&c, vm_r(10, 1, 1, 4, 0));
    vm_emit(&c, vm_i(2, 1, 1, 13));
    int64_t j5 = vm_emit(&c, vm_i(14, 0, 0, 0));
    jtab[6] = c.len;
    vm_emit(&c, vm_r(5, 7, 4, 10, 0));
    vm_emit(&c, vm_r(10, 1, 1, 7, 0));
    vm_emit(&c, vm_r(22, 1, 3, 2, 1));
    int64_t j6 = vm_emit(&c, vm_i(14, 0, 0, 0));
    jtab[7] = c.len;
    vm_emit(&c, vm_i(1, 9, 0, 63));
    vm_emit(&c, vm_r(8, 6, 4, 9, 0));
    vm_emit(&c, vm_i(2, 6, 6, 7));
    vm_emit(&c, vm_r(6, 7, 1, 6, 0));
    vm_emit(&c, vm_r(7, 8, 1, 6, 0));
    vm_emit(&c, vm_r(5, 9, 7, 6, 0));
    vm_emit(&c, vm_r(3, 9, 9, 8, 0));
    int64_t p_ok = vm_emit(&c, vm_i(15, 9, 1, 0));
    vm_emit(&c, vm_i(2, 13, 13, 1));
    vm_patch(&c, p_ok, c.len);
    vm_emit(&c, vm_i(2, 12, 12, 1));
    vm_emit(&c, vm_r(3, 1, 7, 8, 0));
    vm_emit(&c, vm_r(10, 1, 1, 4, 0));
    int64_t lbl_tail = c.len;
    vm_emit(&c, vm_i(2, 2, 2, 1));
    vm_emit(&c, vm_i(17, 2, 0, (uint32_t)lbl_loop));
    vm_emit(&c, vm_r(3, 14, 2, 15, 0));
    vm_emit(&c, vm_r(10, 0, 1, 11, 0));
    vm_emit(&c, vm_i(0, 0, 0, 0));
    vm_patch(&c, j0, lbl_tail);
    vm_patch(&c, j1, lbl_tail);
    vm_patch(&c, j2, lbl_tail);
    vm_patch(&c, j3, lbl_tail);
    vm_patch(&c, j4, lbl_tail);
    vm_patch(&c, j5, lbl_tail);
    vm_patch(&c, j6, lbl_tail);
    return c;
}

static CodeBuf vm_build_dc_sum(void) {
    CodeBuf c = vm_code_new(48);
    vm_emit(&c, vm_i(1, 15, 0, 0));
    vm_emit(&c, vm_r(3, 8, 0, 15, 0));
    vm_emit(&c, vm_r(3, 9, 1, 15, 0));
    vm_emit(&c, vm_i(1, 12, 0, 0));
    vm_emit(&c, vm_r(3, 2, 8, 15, 0));
    int64_t lbl_iter = c.len;
    vm_emit(&c, vm_r(21, 3, 2, 15, 0));
    vm_emit(&c, vm_r(3, 12, 12, 3, 0));
    vm_emit(&c, vm_i(2, 2, 2, 1));
    vm_emit(&c, vm_i(17, 2, 9, (uint32_t)lbl_iter));
    vm_emit(&c, vm_r(3, 0, 8, 15, 0));
    vm_emit(&c, vm_r(3, 1, 9, 15, 0));
    int64_t p_top = vm_emit(&c, vm_i(19, 13, 0, 0));
    vm_emit(&c, vm_i(0, 13, 0, 0));
    int64_t lbl_dc = c.len;
    vm_emit(&c, vm_r(4, 2, 1, 0, 0));
    vm_emit(&c, vm_i(1, 3, 0, 9));
    vm_emit(&c, vm_r(13, 4, 2, 3, 0));
    int64_t p_leaf = vm_emit(&c, vm_i(16, 4, 15, 0));
    vm_emit(&c, vm_r(3, 8, 0, 15, 0));
    vm_emit(&c, vm_r(3, 9, 1, 15, 0));
    vm_emit(&c, vm_r(3, 10, 8, 9, 0));
    vm_emit(&c, vm_r(12, 10, 10, 15, 1));
    vm_emit(&c, vm_r(3, 1, 10, 15, 0));
    vm_emit(&c, vm_i(19, 11, 0, (uint32_t)lbl_dc));
    vm_emit(&c, vm_r(3, 0, 10, 15, 0));
    vm_emit(&c, vm_r(3, 1, 9, 15, 0));
    vm_emit(&c, vm_i(19, 2, 0, (uint32_t)lbl_dc));
    vm_emit(&c, vm_r(3, 0, 11, 2, 0));
    vm_emit(&c, vm_r(23, 3, 10, 0, 0));
    vm_emit(&c, vm_i(20, 0, 0, 0));
    int64_t lbl_leaf = c.len;
    vm_emit(&c, vm_i(1, 2, 0, 0));
    int64_t p_done = vm_emit(&c, vm_i(15, 0, 1, 0));
    int64_t lbl_ll = c.len;
    vm_emit(&c, vm_r(21, 3, 0, 15, 0));
    vm_emit(&c, vm_r(3, 2, 2, 3, 0));
    vm_emit(&c, vm_i(2, 0, 0, 1));
    vm_emit(&c, vm_i(17, 0, 1, (uint32_t)lbl_ll));
    vm_patch(&c, p_done, c.len);
    vm_emit(&c, vm_i(20, 2, 0, 0));
    vm_patch(&c, p_top, lbl_dc);
    vm_patch(&c, p_leaf, lbl_leaf);
    return c;
}

static uint64_t vm_bench(int64_t mem_words, int64_t rounds) {
    if (mem_words < 8192 || (mem_words & (mem_words - 1)) != 0) {
        fprintf(stderr, "vm_reg_interp: mem_words must be a power of two >= 8192\n");
        abort();
    }
    uint64_t mem_mask = (uint64_t)(mem_words - 1);
    uint64_t *mem = (uint64_t *)calloc((size_t)mem_words, sizeof(uint64_t));
    uint64_t *tbl = (uint64_t *)calloc(256, sizeof(uint64_t));
    int64_t *jtab = (int64_t *)calloc(16, sizeof(int64_t));
    int64_t *frame_ret = (int64_t *)calloc(VM_MAX_FRAMES, sizeof(int64_t));
    int64_t *frame_dst = (int64_t *)calloc(VM_MAX_FRAMES, sizeof(int64_t));
    uint64_t *frame_save = (uint64_t *)calloc((size_t)(VM_MAX_FRAMES * 4), sizeof(uint64_t));
    if (!mem || !tbl || !jtab || !frame_ret || !frame_dst || !frame_save) abort();

    for (int64_t ti = 0; ti < 256; ti++) {
        tbl[ti] = vm_splitmix((uint64_t)(ti + 1));
    }

    CodeBuf p1 = vm_build_prefix();
    CodeBuf p2 = vm_build_jtab(jtab);
    CodeBuf p3 = vm_build_dc_sum();

    uint64_t regs[16];
    uint64_t acc = VM_HASH_BASIS;
    for (int64_t round = 0; round < rounds; round++) {
        uint64_t seed = vm_mix(acc, (uint64_t)(round + 1));
        int64_t jtab_iters = mem_words / 2;
        int64_t dc_count = mem_words / 4;
        int64_t dc_lo = (int64_t)(((uint64_t)(round * 257)) & (uint64_t)(dc_count - 1));

        vm_clear_regs(regs);
        regs[0] = (uint64_t)mem_words;
        regs[1] = seed;
        VmResult r1 = vm_run(p1.data, jtab, mem, mem_mask, tbl, frame_ret, frame_dst, frame_save, regs, acc);
        if (regs[14] != 1ULL) {
            fprintf(stderr, "vm_reg_interp: prog1 prefix/diff mismatch\n");
            abort();
        }
        acc = vm_mix(vm_mix(r1.acc, r1.value), r1.steps);

        vm_clear_regs(regs);
        regs[0] = (uint64_t)jtab_iters;
        regs[1] = acc;
        regs[3] = ((uint64_t)(round * 137)) & mem_mask;
        VmResult r2 = vm_run(p2.data, jtab, mem, mem_mask, tbl, frame_ret, frame_dst, frame_save, regs, acc);
        if (regs[14] != (uint64_t)jtab_iters || regs[13] != 0ULL || regs[12] == 0ULL) {
            fprintf(stderr, "vm_reg_interp: prog2 jtab invariant failed\n");
            abort();
        }
        acc = vm_mix(vm_mix(r2.acc, r2.value), r2.steps);

        vm_clear_regs(regs);
        regs[0] = (uint64_t)dc_lo;
        regs[1] = (uint64_t)(dc_lo + dc_count);
        VmResult r3 = vm_run(p3.data, jtab, mem, mem_mask, tbl, frame_ret, frame_dst, frame_save, regs, acc);
        if (regs[12] != regs[13]) {
            fprintf(stderr, "vm_reg_interp: prog3 recursive sum mismatch\n");
            abort();
        }
        acc = vm_mix(vm_mix(r3.acc, r3.value), r3.steps);
    }

    free(p1.data);
    free(p2.data);
    free(p3.data);
    free(mem);
    free(tbl);
    free(jtab);
    free(frame_ret);
    free(frame_dst);
    free(frame_save);
    return acc;
}

int main(int argc, char **argv) {
    int64_t mem_words = argc > 1 ? strtoll(argv[1], 0, 10) : 0;
    int64_t rounds = argc > 2 ? strtoll(argv[2], 0, 10) : 0;
    printf("%" PRIu64 "\n", vm_bench(mem_words, rounds));
    return 0;
}
