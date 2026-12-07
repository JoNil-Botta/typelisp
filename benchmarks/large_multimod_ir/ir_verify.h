/* benchmarks/large_multimod_ir/ir_verify.h - Structural IR/MIR verifier, coverage gate, and FNV-1a checksum. */
#ifndef LARGE_MULTIMOD_IR_VERIFY_H
#define LARGE_MULTIMOD_IR_VERIFY_H

#include <stdio.h>
#include <stdlib.h>
#include "ir_access.h"
#include "ir_buf.h"
#include "ir_types.h"

static void ir_fail(const char *msg) {
    fprintf(stderr, "%s\n", msg);
    abort();
}

static uint64_t verify_and_checksum(IrModule *m, int64_t expected_fn_mask, bool final_round) {
    if (m->types.len <= 0 || m->types.len > m->types.cap ||
        m->instrs.len <= 0 || m->instrs.len > m->instrs.cap ||
        m->blocks.len <= 0 || m->blocks.len > m->blocks.cap ||
        m->vregs.len <= 0 || m->vregs.len > m->vregs.cap ||
        m->mir.len <= 0 || m->mir.len > m->mir.cap ||
        m->edges.len > m->edges.cap || m->work.len > m->work.cap) {
        ir_fail("large_multimod_ir: buffer bounds invariant failed");
    }
    if (m->types.grow_count <= 0 || m->instrs.grow_count <= 0 ||
        m->blocks.grow_count <= 0 || m->vregs.grow_count <= 0 ||
        m->mir.grow_count <= 0 || m->work.grow_count <= 0 ||
        m->gvn.rehash_count <= 0) {
        ir_fail("large_multimod_ir: cold-tail grow invariant failed");
    }
    uint64_t acc = m->stats.checksum;
    int64_t tlen = m->types.len;
    int64_t ilen = m->instrs.len;
    int64_t blen = m->blocks.len;
    int64_t vlen = m->vregs.len;
    int64_t elen = m->edges.len;
    int64_t mlen = m->mir.len;
    for (int64_t i = 0; i < tlen; i++) {
        const IrTypeDesc *td = &m->types.data[i];
        if (td->width_bits <= 0) ir_fail("large_multimod_ir: invalid type width");
        acc = ir_fnv_mix(acc, ir_type_layout_word(td));
    }
    for (int64_t i = 0; i < blen; i++) {
        const IrBlock *blk = &m->blocks.data[i];
        if (blk->start_idx < 0 || blk->len <= 0 ||
            (int64_t)blk->start_idx + (int64_t)blk->len > ilen ||
            blk->dom < 0 || (int64_t)blk->dom >= blen ||
            blk->succ0 < -1 || (int64_t)blk->succ0 >= blen ||
            blk->succ1 < -1 || (int64_t)blk->succ1 >= blen) {
            ir_fail("large_multimod_ir: block invariant failed");
        }
        acc = ir_fnv_mix(acc, ir_block_metric_word(blk));
    }
    for (int64_t i = 0; i < ilen; i++) {
        const IrInstr *inst = &m->instrs.data[i];
        if (inst->block < 0 || (int64_t)inst->block >= blen ||
            inst->ty < 0 || (int64_t)inst->ty >= tlen ||
            inst->vreg < 0 || (int64_t)inst->vreg >= vlen ||
            inst->lhs < -1 || (int64_t)inst->lhs >= ilen ||
            inst->rhs < -1 || (int64_t)inst->rhs >= ilen ||
            (inst->op != OP_PHI && inst->lhs >= inst->id) ||
            (inst->op != OP_PHI && inst->rhs >= inst->id)) {
            ir_fail("large_multimod_ir: instr SSA invariant failed");
        }
        acc = ir_fnv_mix(acc, ir_instr_digest(inst));
    }
    for (int64_t i = 0; i < vlen; i++) {
        const IrVreg *vr = &m->vregs.data[i];
        if (vr->ty < 0 || (int64_t)vr->ty >= tlen) {
            ir_fail("large_multimod_ir: vreg invariant failed");
        }
        acc = ir_fnv_mix(acc, (uint64_t)ir_vreg_priority_word(vr));
        acc = ir_fnv_mix(acc, (uint64_t)(int64_t)vr->phys_reg);
        acc = ir_fnv_mix(acc, (uint64_t)(int64_t)vr->spill_slot);
    }
    for (int64_t i = 0; i < elen; i++) {
        const IrEdge *e = &m->edges.data[i];
        acc = ir_fnv_mix(acc, (uint64_t)ir_edge_priority(e));
    }
    for (int64_t i = 0; i < mlen; i++) {
        const IrMirOp *mop = &m->mir.data[i];
        if (mop->block < 0 || (int64_t)mop->block >= blen || mop->latency <= 0) {
            ir_fail("large_multimod_ir: mir invariant failed");
        }
        acc = ir_fnv_mix(acc, ir_mir_encode_word(mop));
    }
    if (final_round) {
        for (int64_t s = 0; s < IR_STAGE_COUNT; s++) {
            if (m->stage_hits.data[s] <= 0 || m->stage_fn_masks.data[s] != expected_fn_mask) {
                ir_fail("large_multimod_ir: dead stage or function detected");
            }
            acc = ir_fnv_mix(acc, (uint64_t)m->stage_hits.data[s]);
            acc = ir_fnv_mix(acc, (uint64_t)m->stage_fn_masks.data[s]);
        }
    }
    m->stats.verify_passes += 1;
    m->stats.grow_events = m->types.grow_count + m->instrs.grow_count +
                           m->blocks.grow_count + m->vregs.grow_count +
                           m->edges.grow_count + m->mir.grow_count +
                           m->work.grow_count + m->doms.grow_count;
    m->stats.rehash_events = m->gvn.rehash_count;
    acc = ir_fnv_mix(acc, (uint64_t)m->stats.instrs_emitted);
    acc = ir_fnv_mix(acc, (uint64_t)m->stats.instrs_folded);
    acc = ir_fnv_mix(acc, (uint64_t)m->stats.instrs_cse);
    acc = ir_fnv_mix(acc, (uint64_t)m->stats.instrs_dce);
    acc = ir_fnv_mix(acc, (uint64_t)m->stats.instrs_licm);
    acc = ir_fnv_mix(acc, (uint64_t)m->stats.instrs_strength);
    acc = ir_fnv_mix(acc, (uint64_t)m->stats.instrs_peephole);
    acc = ir_fnv_mix(acc, (uint64_t)m->stats.mir_emitted);
    acc = ir_fnv_mix(acc, (uint64_t)m->stats.spills);
    acc = ir_fnv_mix(acc, (uint64_t)m->stats.coalesces);
    acc = ir_fnv_mix(acc, (uint64_t)m->stats.grow_events);
    acc = ir_fnv_mix(acc, (uint64_t)m->stats.rehash_events);
    acc = ir_fnv_mix(acc, (uint64_t)m->stats.stage_calls);
    m->stats.checksum = acc;
    return acc;
}

#endif
