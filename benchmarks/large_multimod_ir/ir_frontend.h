/* benchmarks/large_multimod_ir/ir_frontend.h - Deterministic typed IR/DSL program builder. */
#ifndef LARGE_MULTIMOD_IR_FRONTEND_H
#define LARGE_MULTIMOD_IR_FRONTEND_H

#include "ir_access.h"
#include "ir_buf.h"
#include "ir_types.h"

static void ir_emit_builtin_types(IrModule *m) {
    IrTypeDesc t0 = {0, 32, 4, 1, 0, 1U, 0, 1};
    IrTypeDesc t1 = {1, 64, 8, 1, 0, 3U, 1, 1};
    IrTypeDesc t2 = {2, 32, 4, 1, 1, 5U, 0, 1};
    IrTypeDesc t3 = {3, 64, 8, 1, 1, 7U, 1, 1};
    IrTypeDesc t4 = {4, 8, 1, 1, 2, 9U, 0, 0};
    IrTypeDesc t5 = {5, 64, 8, 1, 3, 11U, 2, 2};
    IrTypeDesc t6 = {6, 128, 16, 4, 4, 13U, 3, 3};
    IrTypeDesc t7 = {7, 64, 8, 2, 5, 15U, 1, 2};
    (void)ir_type_buf_push(&m->types, t0);
    (void)ir_type_buf_push(&m->types, t1);
    (void)ir_type_buf_push(&m->types, t2);
    (void)ir_type_buf_push(&m->types, t3);
    (void)ir_type_buf_push(&m->types, t4);
    (void)ir_type_buf_push(&m->types, t5);
    (void)ir_type_buf_push(&m->types, t6);
    (void)ir_type_buf_push(&m->types, t7);
}

static int32_t ir_choose_opcode(uint64_t rng, int64_t slot, int32_t depth) {
    int32_t r = (int32_t)((rng >> 16) & 15ULL);
    if (slot < 2) return OP_CONST;
    if (slot == 2 && depth > 0) return OP_PHI;
    if (r == 0) return OP_ADD;
    if (r == 1) return OP_SUB;
    if (r == 2) return OP_MUL;
    if (r == 3) return OP_XOR;
    if (r == 4) return OP_AND;
    if (r == 5) return OP_OR;
    if (r == 6) return OP_SHL;
    if (r == 7) return OP_SHR;
    if (r == 8) return OP_CMP_LT;
    if (r == 9) return OP_CMP_EQ;
    if (r == 10) return OP_SELECT;
    if (r == 11) return OP_LOAD;
    if (r == 12) return OP_STORE;
    if (r == 13) return OP_ADD;
    if (r == 14) return OP_MUL;
    return OP_CALL_PURE;
}

static uint64_t ir_build_function(IrModule *m, int64_t fn_idx, int64_t blocks_per_fn, uint64_t seed) {
    uint64_t rng = seed;
    int32_t fn_block_base = (int32_t)m->blocks.len;
    int32_t fn_instr_base = (int32_t)m->instrs.len;
    for (int64_t b = 0; b < blocks_per_fn; b++) {
        int32_t bid = fn_block_base + (int32_t)b;
        int64_t phase = b % 6;
        int32_t depth;
        if (phase == 2 || phase == 3 || phase == 4) depth = 1;
        else if (phase == 5) depth = ((fn_idx & 1) == 1) ? 2 : 0;
        else depth = 0;
        int32_t weight = (depth == 2) ? 32 : ((depth == 1) ? 8 : 1);
        int32_t succ0 = (b + 1 < blocks_per_fn) ? (bid + 1) : -1;
        int32_t succ1 = -1;
        if (phase == 1 && b + 2 < blocks_per_fn) succ1 = bid + 2;
        else if (phase == 4 && b >= 2) succ1 = bid - 2;
        int32_t dom = (b == 0) ? bid : ((phase == 3) ? (bid - 2) : (bid - 1));
        int32_t start_idx = (int32_t)m->instrs.len;
        int64_t inst_count = 8 + ((fn_idx + b) & 3);
        for (int64_t s = 0; s < inst_count; s++) {
            rng = ir_next_rng(rng);
            int32_t id = (int32_t)m->instrs.len;
            int32_t op = ir_choose_opcode(rng, s, depth);
            int32_t ty = (int32_t)((rng >> 24) & 7ULL);
            int32_t avail = id - fn_instr_base;
            int32_t lhs;
            if (op == OP_CONST || avail <= 0) lhs = -1;
            else if (depth > 0 && (s & 3) == 0 && start_idx > fn_instr_base)
                lhs = fn_instr_base + (int32_t)((int64_t)(rng >> 8) % (int64_t)(start_idx - fn_instr_base));
            else lhs = fn_instr_base + (int32_t)((int64_t)(rng >> 8) % (int64_t)avail);
            int32_t rhs;
            if (op == OP_CONST || avail <= 0) rhs = -1;
            else if (depth > 0 && (s & 3) == 0 && start_idx > fn_instr_base)
                rhs = fn_instr_base + (int32_t)((int64_t)(rng >> 32) % (int64_t)(start_idx - fn_instr_base));
            else rhs = fn_instr_base + (int32_t)((int64_t)(rng >> 32) % (int64_t)avail);
            int64_t raw_aux = (int64_t)((rng >> 40) & 255ULL);
            int64_t aux;
            if (op == OP_MUL) {
                if ((raw_aux & 3) == 0) aux = 2;
                else if ((raw_aux & 3) == 1) aux = 4;
                else if ((raw_aux & 3) == 2) aux = 8;
                else aux = raw_aux + 3;
            } else {
                aux = raw_aux - 96;
            }
            uint32_t flags = FLAG_LIVE;
            if (op == OP_CONST) flags |= FLAG_CONST_VAL;
            else if (op == OP_LOAD || op == OP_STORE) flags |= FLAG_SIDE_EFFECT;
            int32_t rc = ir_reg_class_for(ty, op);
            int32_t vreg_id = (int32_t)m->vregs.len;
            int32_t cost = ir_mir_latency(op, ty, flags);
            IrVreg vr = {vreg_id, ty, id, 0, 0, rc, -1, -1, vreg_id & 15, 1U};
            IrInstr inst = {id, op, ty, bid, lhs, rhs, aux, flags, vreg_id, cost, 0, 0};
            (void)ir_vreg_buf_push(&m->vregs, vr);
            (void)ir_instr_buf_push(&m->instrs, inst);
            m->stats.instrs_emitted += 1;
        }
        IrBlock blk = {
            bid, start_idx, (int32_t)inst_count, succ0, succ1,
            (b == 0) ? 0 : 1, dom, depth, weight, 0ULL, 0ULL, (depth > 0) ? 2U : 1U
        };
        (void)ir_block_buf_push(&m->blocks, blk);
        if (succ0 >= 0) {
            IrEdge e0 = {bid, succ0, weight, 0, 0, 1U};
            (void)ir_edge_buf_push(&m->edges, e0);
        }
        if (succ1 >= 0) {
            int32_t is_be = (succ1 <= bid) ? 1 : 0;
            IrEdge e1 = {bid, succ1, weight + 2, 1, is_be, 3U};
            (void)ir_edge_buf_push(&m->edges, e1);
        }
    }
    return rng;
}

static void ir_build_program(IrModule *m, int64_t num_funcs, int64_t blocks_per_fn, int64_t round) {
    ir_module_reset_for_round(m);
    ir_emit_builtin_types(m);
    uint64_t rng = 0x243f6a8885a308d3ULL ^ (((uint64_t)round + 1ULL) * 0x9e3779b97f4a7c15ULL);
    for (int64_t f = 0; f < num_funcs; f++) {
        rng = ir_build_function(m, f, blocks_per_fn, rng);
    }
    for (int64_t i = 0; i < m->blocks.len; i++) m->blocks.data[i].pred_count = 0;
    for (int64_t i = 0; i < m->edges.len; i++) {
        int64_t dst = (int64_t)m->edges.data[i].dst;
        if (dst >= 0 && dst < m->blocks.len) m->blocks.data[dst].pred_count += 1;
    }
}

#endif
