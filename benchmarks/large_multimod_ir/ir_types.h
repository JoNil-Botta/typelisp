/* benchmarks/large_multimod_ir/ir_types.h - Core typed IR data structures and constants. */
#ifndef LARGE_MULTIMOD_IR_TYPES_H
#define LARGE_MULTIMOD_IR_TYPES_H

#include <stdbool.h>
#include <stdint.h>

#define IR_HASH_BASIS 0xcbf29ce484222325ULL
#define IR_HASH_PRIME 1099511628211ULL

#define OP_CONST 0
#define OP_ADD 1
#define OP_SUB 2
#define OP_MUL 3
#define OP_XOR 4
#define OP_AND 5
#define OP_OR 6
#define OP_SHL 7
#define OP_SHR 8
#define OP_CMP_LT 9
#define OP_CMP_EQ 10
#define OP_SELECT 11
#define OP_LOAD 12
#define OP_STORE 13
#define OP_PHI 14
#define OP_CALL_PURE 15

#define FLAG_LIVE 1U
#define FLAG_CONST_VAL 2U
#define FLAG_HOISTED 4U
#define FLAG_CSE 8U
#define FLAG_STRENGTH 16U
#define FLAG_CANON 32U
#define FLAG_LOWERED 64U
#define FLAG_SIDE_EFFECT 128U

#define IR_TYPE_COUNT 8
#define IR_STAGE_COUNT 180

typedef struct {
    int32_t id;
    int32_t width_bits;
    int32_t align_bytes;
    int32_t lanes;
    int32_t kind;
    uint32_t flags;
    int32_t abi_class;
    int32_t cost_bias;
} IrTypeDesc;

typedef struct {
    int32_t id;
    int32_t op;
    int32_t ty;
    int32_t block;
    int32_t lhs;
    int32_t rhs;
    int64_t aux;
    uint32_t flags;
    int32_t vreg;
    int32_t cost;
    int32_t stage_mark;
    int32_t use_count;
} IrInstr;

typedef struct {
    int32_t id;
    int32_t start_idx;
    int32_t len;
    int32_t succ0;
    int32_t succ1;
    int32_t pred_count;
    int32_t dom;
    int32_t loop_depth;
    int32_t exec_weight;
    uint64_t live_in;
    uint64_t live_out;
    uint32_t flags;
} IrBlock;

typedef struct {
    int32_t id;
    int32_t ty;
    int32_t def_instr;
    int32_t use_count;
    int32_t loop_uses;
    int32_t reg_class;
    int32_t phys_reg;
    int32_t spill_slot;
    int32_t hint;
    uint32_t flags;
} IrVreg;

typedef struct {
    int32_t src;
    int32_t dst;
    int32_t weight;
    int32_t kind;
    int32_t backedge;
    uint32_t flags;
} IrEdge;

typedef struct {
    int32_t opcode;
    int32_t dst_reg;
    int32_t src0_reg;
    int32_t src1_reg;
    int64_t imm;
    int32_t block;
    int32_t latency;
    uint32_t flags;
} IrMirOp;

typedef struct {
    int32_t instr_id;
    int32_t block_id;
    int32_t priority;
    int32_t reason;
} IrWorkItem;

typedef struct {
    uint64_t key;
    int32_t instr_id;
    int32_t epoch;
    int32_t hits;
} IrGvnEntry;

typedef struct {
    int64_t instrs_emitted;
    int64_t instrs_folded;
    int64_t instrs_cse;
    int64_t instrs_dce;
    int64_t instrs_licm;
    int64_t instrs_strength;
    int64_t instrs_peephole;
    int64_t mir_emitted;
    int64_t spills;
    int64_t coalesces;
    int64_t grow_events;
    int64_t rehash_events;
    int64_t stage_calls;
    int64_t verify_passes;
    int64_t round_count;
    uint64_t checksum;
} IrStats;

typedef struct {
    uint64_t hash;
    int64_t mask;
    int64_t work;
} StageAcc;

static IrInstr ir_make_empty_instr(void) {
    IrInstr x = {0, 0, 0, 0, -1, -1, 0, 0, 0, 0, 0, 0};
    return x;
}

static IrBlock ir_make_empty_block(void) {
    IrBlock x = {0, 0, 0, -1, -1, 0, 0, 0, 1, 0, 0, 0};
    return x;
}

static IrVreg ir_make_empty_vreg(void) {
    IrVreg x = {0, 0, -1, 0, 0, 0, -1, -1, -1, 0};
    return x;
}

static IrGvnEntry ir_make_empty_gvn_entry(void) {
    IrGvnEntry x = {0, -1, 0, 0};
    return x;
}

#endif
