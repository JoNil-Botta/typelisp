/* benchmarks/large_multimod_ir/ir_analysis.h - Shared CFG, dominator, liveness, use-def, and worklist analyses. */
#ifndef LARGE_MULTIMOD_IR_ANALYSIS_H
#define LARGE_MULTIMOD_IR_ANALYSIS_H

#include "ir_access.h"
#include "ir_buf.h"
#include "ir_types.h"

static void ir_record_operand_use(IrInstr *isl, IrVreg *vsl, int32_t op_id,
                                  bool in_loop, int64_t ilen, int64_t vlen) {
    if (op_id >= 0 && (int64_t)op_id < ilen) {
        int64_t oi = (int64_t)op_id;
        int64_t vr = (int64_t)isl[oi].vreg;
        isl[oi].use_count += 1;
        if (vr >= 0 && vr < vlen) {
            vsl[vr].use_count += 1;
            if (in_loop) vsl[vr].loop_uses += 1;
        }
    }
}

static void ir_recompute_uses(IrModule *m) {
    int64_t ilen = m->instrs.len;
    int64_t vlen = m->vregs.len;
    int64_t blen = m->blocks.len;
    IrInstr *isl = m->instrs.data;
    IrVreg *vsl = m->vregs.data;
    const IrBlock *bsl = m->blocks.data;
    for (int64_t i = 0; i < ilen; i++) isl[i].use_count = 0;
    for (int64_t i = 0; i < vlen; i++) {
        vsl[i].use_count = 0;
        vsl[i].loop_uses = 0;
    }
    for (int64_t i = 0; i < ilen; i++) {
        if ((isl[i].flags & FLAG_LIVE) != 0U) {
            int64_t bid = (int64_t)isl[i].block;
            bool in_loop = (bid >= 0 && bid < blen && bsl[bid].loop_depth > 0);
            ir_record_operand_use(isl, vsl, isl[i].lhs, in_loop, ilen, vlen);
            ir_record_operand_use(isl, vsl, isl[i].rhs, in_loop, ilen, vlen);
        }
    }
}

static void ir_compute_dominators(IrModule *m) {
    m->doms.len = 0;
    int64_t blen = m->blocks.len;
    for (int64_t i = 0; i < blen; i++) {
        (void)ir_i64_buf_push(&m->doms, (int64_t)m->blocks.data[i].dom);
    }
    const IrEdge *esl = m->edges.data;
    int64_t *dsl = m->doms.data;
    IrBlock *bsl = m->blocks.data;
    for (int64_t pass = 0; pass < 2; pass++) {
        for (int64_t ei = 0; ei < m->edges.len; ei++) {
            const IrEdge *e = &esl[ei];
            if (e->backedge == 0) {
                int64_t src = (int64_t)e->src;
                int64_t dst = (int64_t)e->dst;
                if (src >= 0 && src < blen && dst >= 0 && dst < blen) {
                    int64_t dsrc = dsl[src];
                    int64_t ddst = dsl[dst];
                    if (dsrc < ddst) {
                        dsl[dst] = dsrc;
                        bsl[dst].dom = (int32_t)dsrc;
                    }
                }
            }
        }
    }
}

static void ir_recompute_liveness(IrModule *m) {
    int64_t blen = m->blocks.len;
    int64_t ilen = m->instrs.len;
    const IrInstr *isl = m->instrs.data;
    IrBlock *bsl = m->blocks.data;
    for (int64_t b = 0; b < blen; b++) {
        int64_t st = (int64_t)bsl[b].start_idx;
        int64_t ln = (int64_t)bsl[b].len;
        uint64_t use_mask = 0ULL;
        uint64_t def_mask = 0ULL;
        for (int64_t k = 0; k < ln; k++) {
            int64_t idx = st + k;
            if (idx < ilen) {
                const IrInstr *inst = &isl[idx];
                if ((inst->flags & FLAG_LIVE) != 0U) {
                    if (inst->lhs >= 0) {
                        uint64_t bit = 1ULL << (((uint64_t)(int64_t)inst->lhs) & 63ULL);
                        if ((def_mask & bit) == 0ULL) use_mask |= bit;
                    }
                    if (inst->rhs >= 0) {
                        uint64_t bit = 1ULL << (((uint64_t)(int64_t)inst->rhs) & 63ULL);
                        if ((def_mask & bit) == 0ULL) use_mask |= bit;
                    }
                    def_mask |= 1ULL << (((uint64_t)(int64_t)inst->vreg) & 63ULL);
                }
            }
        }
        bsl[b].live_in = use_mask;
        bsl[b].live_out = def_mask;
    }
    for (int64_t sweep = 0; sweep < 2; sweep++) {
        for (int64_t rb = blen - 1; rb >= 0; rb--) {
            int64_t s0 = (int64_t)bsl[rb].succ0;
            int64_t s1 = (int64_t)bsl[rb].succ1;
            uint64_t out_m = bsl[rb].live_out;
            if (s0 >= 0 && s0 < blen) out_m |= bsl[s0].live_in;
            if (s1 >= 0 && s1 < blen) out_m |= bsl[s1].live_in;
            bsl[rb].live_out = out_m;
            bsl[rb].live_in |= (out_m & 0xffffffffULL);
        }
    }
}

static void ir_worklist_seed(IrModule *m, int64_t salt) {
    m->work.len = 0;
    int64_t ilen = m->instrs.len;
    int64_t blen = m->blocks.len;
    for (int64_t i = 0; i < ilen; i++) {
        const IrInstr *inst = &m->instrs.data[i];
        if ((inst->flags & FLAG_LIVE) != 0U) {
            int64_t bid = (int64_t)inst->block;
            int64_t cw = ir_instr_cost_word(inst);
            uint64_t bm = (bid >= 0 && bid < blen) ? ir_block_metric_word(&m->blocks.data[bid]) : 0ULL;
            int32_t prio = (int32_t)((cw + (int64_t)(bm & 127ULL) + salt) & 1023);
            if (((int64_t)prio & 3) >= 1) {
                IrWorkItem wi = {inst->id, inst->block, prio, (int32_t)(salt & 7)};
                (void)ir_work_buf_push(&m->work, wi);
            }
        }
    }
}

#endif
