/* benchmarks/large_multimod_ir/ir_access.h - Single-block >12-IR getters and shared multi-ref helpers. */
#ifndef LARGE_MULTIMOD_IR_ACCESS_H
#define LARGE_MULTIMOD_IR_ACCESS_H

#include "ir_types.h"

static uint64_t ir_fnv_mix(uint64_t h, uint64_t v) {
    return (h ^ v) * IR_HASH_PRIME;
}

static uint64_t ir_next_rng(uint64_t state) {
    return state * 6364136223846793005ULL + 1442695040888963407ULL;
}

/* --- Single-block >12 IR getters (no branches, no bounds checks) --- */

static uint64_t ir_instr_gvn_key(const IrInstr *inst) {
    uint64_t op_w = (uint64_t)(int64_t)inst->op;
    uint64_t ty_w = (uint64_t)(int64_t)inst->ty;
    uint64_t lhs_w = ((uint64_t)(int64_t)inst->lhs) & 0xffffffffULL;
    uint64_t rhs_w = ((uint64_t)(int64_t)inst->rhs) & 0xffffffffULL;
    uint64_t fl_w = (uint64_t)(inst->flags & 63U);
    uint64_t aux_w = (uint64_t)inst->aux;
    uint64_t h0 = (op_w << 56) | (ty_w << 48) | (fl_w << 40);
    uint64_t h1 = h0 ^ ((lhs_w << 20) | rhs_w);
    uint64_t h2 = (h1 ^ aux_w) * 0x9e3779b97f4a7c15ULL;
    return h2 ^ (h2 >> 29);
}

static int64_t ir_instr_cost_word(const IrInstr *inst) {
    int64_t op_c = (int64_t)inst->op + 2;
    int64_t ty_c = (int64_t)inst->ty + 1;
    int64_t use_c = (int64_t)inst->use_count;
    int64_t base_c = (int64_t)inst->cost;
    int64_t fl_c = (int64_t)(inst->flags & 31U);
    int64_t mk_c = (int64_t)inst->stage_mark & 15;
    int64_t aux_c = (int64_t)((uint64_t)inst->aux & 63ULL);
    return op_c * 3 + ty_c * 2 + use_c * 5 + base_c + fl_c + mk_c + aux_c;
}

static uint64_t ir_instr_digest(const IrInstr *inst) {
    uint64_t w0 = ((uint64_t)(int64_t)inst->id) ^ (((uint64_t)(int64_t)inst->op) << 17);
    uint64_t w1 = (((uint64_t)(int64_t)inst->ty) << 23) ^ (((uint64_t)(int64_t)inst->block) << 7);
    uint64_t w2 = ((uint64_t)(int64_t)inst->lhs) ^ (((uint64_t)(int64_t)inst->rhs) << 13);
    uint64_t w3 = ((uint64_t)inst->aux) ^ (((uint64_t)inst->flags) << 31);
    uint64_t w4 = ((uint64_t)(int64_t)inst->vreg) ^
                  ((((uint64_t)(int64_t)inst->cost) << 11) ^
                   (((uint64_t)(int64_t)inst->use_count) << 27));
    uint64_t mix = ((w0 ^ w1) ^ (w2 ^ (w3 ^ w4))) * 0xbf58476d1ce4e5b9ULL;
    return mix ^ (mix >> 31);
}

static uint64_t ir_type_layout_word(const IrTypeDesc *td) {
    uint64_t w = (uint64_t)(int64_t)td->width_bits;
    uint64_t a = (uint64_t)(int64_t)td->align_bytes;
    uint64_t l = (uint64_t)(int64_t)td->lanes;
    uint64_t k = (uint64_t)(int64_t)td->kind;
    uint64_t f = (uint64_t)td->flags;
    uint64_t ab = (uint64_t)(int64_t)td->abi_class;
    uint64_t cb = (uint64_t)(int64_t)td->cost_bias;
    uint64_t p0 = w | (a << 10) | (l << 18);
    uint64_t p1 = (k << 26) | (ab << 34) | (cb << 42);
    return (p0 | p1) ^ (f * 0x517cc1b727220a95ULL);
}

static uint64_t ir_block_metric_word(const IrBlock *blk) {
    uint64_t len_w = (uint64_t)(int64_t)blk->len;
    uint64_t pred_w = (uint64_t)(int64_t)blk->pred_count;
    uint64_t dom_w = (uint64_t)(int64_t)blk->dom;
    uint64_t dep_w = (uint64_t)(int64_t)blk->loop_depth;
    uint64_t wt_w = (uint64_t)(int64_t)blk->exec_weight;
    uint64_t fl_w = (uint64_t)blk->flags;
    uint64_t a = ((dep_w << 48) | (wt_w << 32)) ^ ((len_w << 16) | pred_w);
    uint64_t b = blk->live_in ^ ((blk->live_out << 5) ^ (dom_w << 11));
    uint64_t c = (a ^ (b ^ fl_w)) * 0x94d049bb133111ebULL;
    return c ^ (c >> 27);
}

static int64_t ir_vreg_priority_word(const IrVreg *vr) {
    int64_t u = (int64_t)vr->use_count;
    int64_t lu = (int64_t)vr->loop_uses;
    int64_t rc = (int64_t)vr->reg_class;
    int64_t ty = (int64_t)vr->ty;
    int64_t ht = (int64_t)vr->hint & 15;
    int64_t fl = (int64_t)(vr->flags & 15U);
    int64_t def_w = (int64_t)vr->def_instr & 255;
    return lu * 17 + u * 5 + rc * 7 + ty * 3 + ht + fl + def_w;
}

static uint64_t ir_mir_encode_word(const IrMirOp *mop) {
    uint64_t op_w = ((uint64_t)(int64_t)mop->opcode) & 255ULL;
    uint64_t d_w = ((uint64_t)(int64_t)mop->dst_reg) & 63ULL;
    uint64_t s0_w = ((uint64_t)(int64_t)mop->src0_reg) & 63ULL;
    uint64_t s1_w = ((uint64_t)(int64_t)mop->src1_reg) & 63ULL;
    uint64_t bk_w = ((uint64_t)(int64_t)mop->block) & 1023ULL;
    uint64_t lat_w = ((uint64_t)(int64_t)mop->latency) & 31ULL;
    uint64_t fl_w = (uint64_t)mop->flags;
    uint64_t head = op_w | (d_w << 8) | (s0_w << 14) | (s1_w << 20) |
                    (bk_w << 26) | (lat_w << 36);
    uint64_t imm_w = (uint64_t)mop->imm;
    return (head ^ (imm_w ^ (fl_w << 19))) * 0x9e3779b97f4a7c15ULL;
}

static int64_t ir_edge_priority(const IrEdge *e) {
    int64_t s = (int64_t)e->src;
    int64_t d = (int64_t)e->dst;
    int64_t w = (int64_t)e->weight;
    int64_t k = (int64_t)e->kind;
    int64_t be = (int64_t)e->backedge;
    int64_t fl = (int64_t)(e->flags & 31U);
    return w * 11 + be * 64 + k * 13 + (s ^ d) + fl;
}

/* --- Shared multi-ref compiler helpers --- */

static uint64_t ir_mask_for_width(uint64_t v, int32_t width) {
    if (width <= 8) return v & 0xffULL;
    if (width <= 16) return v & 0xffffULL;
    if (width <= 32) return v & 0xffffffffULL;
    return v;
}

static int64_t ir_fold_alu(int32_t op, int64_t a, int64_t b, int32_t width) {
    uint64_t ua = (uint64_t)a;
    uint64_t ub = (uint64_t)b;
    uint64_t sh = ub & 31ULL;
    uint64_t res;
    if (op == OP_ADD) res = ua + ub;
    else if (op == OP_SUB) res = ua - ub;
    else if (op == OP_MUL) res = ua * ub;
    else if (op == OP_XOR) res = ua ^ ub;
    else if (op == OP_AND) res = ua & ub;
    else if (op == OP_OR) res = ua | ub;
    else if (op == OP_SHL) res = ua << sh;
    else if (op == OP_SHR) res = ua >> sh;
    else if (op == OP_CMP_LT) res = (a < b) ? 1ULL : 0ULL;
    else if (op == OP_CMP_EQ) res = (a == b) ? 1ULL : 0ULL;
    else if (op == OP_SELECT) res = ((ua & 1ULL) != 0ULL) ? ua : ub;
    else res = ua ^ (ub + 1ULL);
    return (int64_t)ir_mask_for_width(res, width);
}

static bool ir_op_is_pure(int32_t op, uint32_t flags) {
    return (flags & FLAG_SIDE_EFFECT) == 0U &&
           op != OP_LOAD && op != OP_STORE && op != OP_PHI;
}

static bool ir_op_is_commutative(int32_t op) {
    return op == OP_ADD || op == OP_MUL || op == OP_XOR ||
           op == OP_AND || op == OP_OR || op == OP_CMP_EQ;
}

static int64_t ir_canon_pair(int32_t op, int32_t lhs, int32_t rhs) {
    bool swap = ir_op_is_commutative(op) && lhs > rhs;
    int32_t lo = swap ? rhs : lhs;
    int32_t hi = swap ? lhs : rhs;
    uint64_t ulo = ((uint64_t)(int64_t)lo) & 0xffffffffULL;
    uint64_t uhi = ((uint64_t)(int64_t)hi) & 0xffffffffULL;
    return (int64_t)((ulo << 32) | uhi);
}

static int32_t ir_strength_score(int32_t op, int64_t aux, int32_t depth) {
    int32_t d = depth + 1;
    int64_t small_mask = (int64_t)((uint64_t)aux & 15ULL);
    if (op == OP_MUL) {
        if (small_mask == 2 || small_mask == 4 || small_mask == 8) return d * 6;
        return d * 2;
    }
    if (op == OP_SHL || op == OP_SHR) return d * 3;
    if (op == OP_ADD || op == OP_SUB) return d * 2;
    return d;
}

static bool ir_type_compat(int32_t t0, int32_t t1, int32_t op) {
    if (t0 == t1) return true;
    if (op == OP_CMP_LT || op == OP_CMP_EQ) return true;
    if (op == OP_SELECT || op == OP_PHI) return (t0 & 3) == (t1 & 3);
    return (t0 + t1) < (IR_TYPE_COUNT * 2);
}

static int32_t ir_reg_class_for(int32_t ty, int32_t op) {
    if (op == OP_LOAD || op == OP_STORE) return 2;
    if (ty == 6) return 3;
    if (ty == 5) return 2;
    if (ty == 1 || ty == 3 || ty == 7) return 1;
    return 0;
}

static bool ir_instr_can_hoist(const IrInstr *inst, const IrBlock *blk) {
    return blk->loop_depth > 0 &&
           ir_op_is_pure(inst->op, inst->flags) &&
           (inst->flags & FLAG_HOISTED) == 0U &&
           inst->lhs < blk->start_idx &&
           inst->rhs < blk->start_idx;
}

static int32_t ir_mir_latency(int32_t op, int32_t ty, uint32_t flags) {
    int32_t base;
    if (op == OP_MUL) base = 3;
    else if (op == OP_LOAD) base = 4;
    else if (op == OP_STORE) base = 2;
    else if (op == OP_CALL_PURE) base = 5;
    else if (op == OP_SELECT || op == OP_CMP_LT || op == OP_CMP_EQ) base = 2;
    else base = 1;
    int32_t extra = ((flags & FLAG_STRENGTH) != 0U) ? 0 : ((ty == 6) ? 1 : 0);
    return base + extra;
}

#endif
