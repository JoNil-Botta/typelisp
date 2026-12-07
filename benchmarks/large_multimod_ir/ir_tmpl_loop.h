/* benchmarks/large_multimod_ir/ir_tmpl_loop.h - Loop analysis, LICM & IV strength-rewrite X-macro. */
#ifndef IR_CAT2
#define IR_CAT2(a, b) a##b
#define IR_CAT(a, b) IR_CAT2(a, b)
#endif
#define IR_FN(base) IR_CAT(IR_ST_NAME, _##base)

static int64_t IR_FN(leaf_a)(int64_t depth, int64_t wt, int64_t len) {
    int64_t a = (depth + IR_ST_SALT) ^ ((wt & 1023) + (len & 255));
    int64_t b = (a & 2047) * 17 + ((depth & 15) << 4);
    int64_t c = b ^ (IR_ST_ID + IR_ST_LOCAL);
    int64_t d = (c & 2047) * 13 + (wt & 511);
    int64_t e = d ^ ((len & 31) << 3);
    return (e & 65535) + (a & 255);
}

static int64_t IR_FN(leaf_b)(int64_t start, int64_t lhs, int64_t rhs) {
    int64_t x = (start + IR_ST_SALT) ^ ((lhs & 511) + (rhs & 511));
    int64_t y = (x & 2047) * 29 + (start & 255);
    int64_t z = y ^ ((start & 31) << 3);
    int64_t w = (z & 2047) * 19 + IR_ST_ID;
    int64_t r = w ^ (IR_ST_LOCAL + (lhs & 127));
    return (r & 65535) + (y & 127);
}

static int64_t IR_FN(leaf_c)(int64_t op, int64_t aux, int64_t sc) {
    int64_t p = (op & 31) * 13 + (sc & 127) * 11;
    int64_t q = (p + IR_ST_SALT) ^ (aux & 1023);
    int64_t r = (q & 2047) * 19 + IR_ST_ID;
    int64_t s = r ^ (IR_ST_LOCAL + ((op & 15) << 4));
    int64_t t = (s & 2047) * 7 + (sc & 255);
    return (t & 65535) + (p & 63);
}

static int64_t IR_FN(leaf_d)(int64_t src, int64_t dst, int64_t be) {
    int64_t d = (src + IR_ST_SALT) ^ (dst + IR_ST_LOCAL);
    int64_t e = (d & 2047) * 23 + ((be & 7) << 5);
    int64_t f = e ^ (IR_ST_ID + (src & 63));
    int64_t g = (f & 2047) * 17 + (dst & 255);
    int64_t h = g ^ ((be & 3) << 6);
    return (h & 65535) + (d & 127);
}

static int64_t IR_FN(leaf_e)(int64_t lu, int64_t u, int64_t rc) {
    int64_t u0 = (lu + IR_ST_SALT) ^ (u + IR_ST_LOCAL);
    int64_t v0 = (u0 & 2047) * 15 + (rc & 15) * 9;
    int64_t w0 = v0 ^ ((rc & 7) << 4);
    int64_t x0 = (w0 & 2047) * 13 + IR_ST_ID;
    int64_t y0 = x0 ^ (lu & 255);
    return (y0 & 65535) + (u0 & 255);
}

static int64_t IR_FN(leaf_f)(int64_t dom, int64_t pred, int64_t cw) {
    int64_t s = (dom + IR_ST_SALT) ^ (pred + IR_ST_LOCAL);
    int64_t t = (s & 2047) * 31 + (cw & 1023);
    int64_t u = t ^ (IR_ST_ID + ((pred & 15) << 3));
    int64_t v = (u & 2047) * 11 + (dom & 511);
    int64_t w = v ^ (cw & 127);
    return (w & 65535) + (t & 127);
}

static int64_t IR_FN(leaf_g)(uint64_t bmw, int64_t pw, int64_t depth) {
    int64_t a = ((int64_t)(bmw & 4095ULL)) ^ (IR_ST_SALT + (pw & 511));
    int64_t b = (a & 2047) * 27 + ((depth & 15) << 3);
    int64_t c = b ^ (IR_ST_ID + IR_ST_LOCAL);
    int64_t d = (c & 2047) * 19 + (int64_t)((bmw >> 14) & 511ULL);
    int64_t e = d ^ (pw & 255);
    return (e & 65535) + (c & 255);
}

static int64_t IR_FN(leaf_h)(uint64_t dig, uint64_t gk, int64_t idx) {
    int64_t a = ((int64_t)(dig & 4095ULL)) ^ (IR_ST_SALT + idx);
    int64_t b = (a & 2047) * 17 + (int64_t)(gk & 1023ULL);
    int64_t c = b ^ (int64_t)((dig >> 9) & 1023ULL);
    int64_t d = (c & 2047) * 23 + IR_ST_ID;
    int64_t e = d ^ (IR_ST_LOCAL + (idx & 255));
    return (e & 65535) + (d & 127);
}

static uint64_t IR_FN(post_a)(int64_t hoisted, int64_t blen, uint64_t h) {
    uint64_t x = h ^ (uint64_t)(hoisted + IR_ST_SALT);
    uint64_t y = (x ^ (((uint64_t)blen) << 8)) * 0x94d049bb133111ebULL;
    uint64_t z = y ^ (y >> 29);
    uint64_t w = (z ^ (uint64_t)(IR_ST_ID + 89)) * 0x9e3779b97f4a7c15ULL;
    return w ^ (w >> 31);
}

static uint64_t IR_FN(post_b)(int64_t edges, int64_t vlen, uint64_t h) {
    uint64_t x = h ^ (uint64_t)(edges + IR_ST_LOCAL);
    uint64_t y = (x ^ (((uint64_t)vlen) << 7)) * 0x517cc1b727220a95ULL;
    uint64_t z = y ^ (y >> 27);
    uint64_t w = (z ^ (uint64_t)(IR_ST_SALT + 97)) * 0xbf58476d1ce4e5b9ULL;
    return w ^ (w >> 29);
}

static void IR_FN(dispatch_a)(IrModule *m, int64_t idx, StageAcc *acc) {
    acc->mask |= 256;
    int64_t ilen = m->instrs.len;
    IrInstr *inst = &m->instrs.data[idx];
    const IrBlock *blk = &m->blocks.data[inst->block];
    bool hoist = ir_instr_can_hoist(inst, blk);
    int64_t cw = ir_instr_cost_word(inst);
    uint64_t bmw = ir_block_metric_word(blk);
    if (hoist) {
        inst->flags |= FLAG_HOISTED;
        if (inst->cost > 1) inst->cost -= 1;
        m->stats.instrs_licm += 1;
    }
    int64_t v = IR_FN(leaf_a)((int64_t)blk->loop_depth, (int64_t)blk->exec_weight, (int64_t)blk->len) +
                IR_FN(leaf_b)((int64_t)blk->start_idx, (int64_t)inst->lhs, (int64_t)inst->rhs);
    acc->hash = ir_fnv_mix(acc->hash, bmw ^ (((uint64_t)cw) ^ ((uint64_t)v)));
    acc->work += (v & 63);
    if (hoist && m->work.len < ilen * 2) {
        IrWorkItem wi = {inst->id, inst->block, (int32_t)(cw & 511), 4};
        (void)ir_work_buf_push(&m->work, wi);
    }
}

static void IR_FN(dispatch_b)(IrModule *m, int64_t idx, StageAcc *acc) {
    acc->mask |= 512;
    IrInstr *inst = &m->instrs.data[idx];
    const IrBlock *blk = &m->blocks.data[inst->block];
    int32_t sc = ir_strength_score(inst->op, inst->aux, blk->loop_depth);
    uint64_t dig = ir_instr_digest(inst);
    if (blk->loop_depth > 0 && inst->op == OP_ADD && sc >= 4) {
        inst->stage_mark = (int32_t)(IR_ST_ID + 200);
        m->stats.instrs_strength += 1;
    }
    int64_t v = IR_FN(leaf_c)((int64_t)inst->op, inst->aux, (int64_t)sc) +
                IR_FN(leaf_f)((int64_t)blk->dom, (int64_t)blk->pred_count, (int64_t)sc);
    acc->hash = ir_fnv_mix(acc->hash, dig ^ (uint64_t)v);
    acc->work += (v & 63);
}

static void IR_FN(dispatch_c)(IrModule *m, int64_t eidx, StageAcc *acc) {
    acc->mask |= 1024;
    int64_t blen = m->blocks.len;
    IrEdge *e = &m->edges.data[eidx];
    int64_t ep = ir_edge_priority(e);
    int64_t v = IR_FN(leaf_d)((int64_t)e->src, (int64_t)e->dst, (int64_t)e->backedge);
    if (e->backedge == 1 && e->dst >= 0 && (int64_t)e->dst < blen) {
        m->blocks.data[e->dst].exec_weight += 1;
    }
    acc->hash = ir_fnv_mix(acc->hash, ((uint64_t)ep) ^ ((uint64_t)v));
    acc->work += (v & 31);
}

static void IR_FN(dispatch_d)(IrModule *m, int64_t vidx, StageAcc *acc) {
    acc->mask |= 2048;
    IrVreg *vr = &m->vregs.data[vidx];
    int64_t pw = ir_vreg_priority_word(vr);
    int64_t v = IR_FN(leaf_e)((int64_t)vr->loop_uses, (int64_t)vr->use_count, (int64_t)vr->reg_class);
    if (vr->loop_uses > 0) vr->hint = (int32_t)(((int64_t)vr->hint + v) & 15);
    acc->hash = ir_fnv_mix(acc->hash, ((uint64_t)pw) ^ ((uint64_t)v));
    acc->work += (v & 31);
}

static void IR_FN(dispatch_e)(IrModule *m, int64_t idx, StageAcc *acc) {
    acc->mask |= 262144;
    int64_t ilen = m->instrs.len;
    const IrInstr *inst = &m->instrs.data[idx];
    const IrBlock *blk = &m->blocks.data[inst->block];
    const IrVreg *vr = &m->vregs.data[inst->vreg];
    const IrTypeDesc *td = &m->types.data[inst->ty];
    uint64_t gk = ir_instr_gvn_key(inst);
    int64_t cw = ir_instr_cost_word(inst);
    uint64_t dig = ir_instr_digest(inst);
    uint64_t bmw = ir_block_metric_word(blk);
    int64_t pw = ir_vreg_priority_word(vr);
    uint64_t tlw = ir_type_layout_word(td);
    bool hoist = ir_instr_can_hoist(inst, blk);
    int32_t sc = ir_strength_score(inst->op, inst->aux, blk->loop_depth);
    int64_t g0 = IR_FN(leaf_g)(bmw, pw + cw, (int64_t)blk->loop_depth);
    int64_t h0 = IR_FN(leaf_h)(dig, gk, idx);
    uint64_t comb = (gk ^ dig) ^ (bmw ^ (tlw ^ (uint64_t)(g0 + (h0 + ((int64_t)sc + (hoist ? 13 : 5))))));
    acc->hash = ir_fnv_mix(acc->hash, comb);
    acc->work += ((g0 + h0) & 63);
    if (m->work.len < ilen * 2 && ((idx + IR_ST_LOCAL) & 31) == 3) {
        IrWorkItem wi = {inst->id, inst->block, (int32_t)((g0 + h0) & 1023), 4};
        (void)ir_work_buf_push(&m->work, wi);
    }
}

static void IR_FN(sweep_a)(IrModule *m, StageAcc *acc) {
    acc->mask |= 4096;
    int64_t ilen = m->instrs.len;
    int64_t blen = m->blocks.len;
    int64_t sum = 0;
    for (int64_t i = IR_ST_LOCAL; i < ilen; i += 30) {
        const IrInstr *inst = &m->instrs.data[i];
        const IrBlock *blk = &m->blocks.data[inst->block];
        int64_t cw = ir_instr_cost_word(inst);
        uint64_t gk = ir_instr_gvn_key(inst);
        uint64_t dig = ir_instr_digest(inst);
        uint64_t bmw = ir_block_metric_word(blk);
        int64_t s0 = IR_FN(leaf_a)((int64_t)blk->loop_depth, (int64_t)blk->exec_weight, (int64_t)blk->len);
        int64_t s1 = IR_FN(leaf_b)((int64_t)blk->start_idx, (int64_t)inst->lhs, (int64_t)inst->rhs);
        int64_t s2 = IR_FN(leaf_c)((int64_t)inst->op, inst->aux, cw);
        int64_t s3 = IR_FN(leaf_d)((int64_t)inst->block, (int64_t)blk->dom, (int64_t)blk->loop_depth);
        int64_t s4 = IR_FN(leaf_e)((int64_t)inst->use_count, (int64_t)inst->cost, (int64_t)inst->ty);
        int64_t s5 = IR_FN(leaf_f)((int64_t)blk->dom, (int64_t)blk->pred_count, s0 + s1);
        int64_t s6 = IR_FN(leaf_g)(bmw, cw, (int64_t)blk->loop_depth);
        int64_t s7 = IR_FN(leaf_h)(dig, gk, i);
        acc->mask |= 196671;
        sum += ((s2 + (s3 + (s4 + (s5 + (s6 + s7))))) & 255);
        IR_FN(dispatch_a)(m, i, acc);
        IR_FN(dispatch_b)(m, i, acc);
    }
    if (blen > 0) {
        acc->mask |= 64;
        acc->hash = IR_FN(post_a)(sum, blen, acc->hash);
    }
}

static void IR_FN(sweep_b)(IrModule *m, StageAcc *acc) {
    acc->mask |= 8192;
    int64_t elen = m->edges.len;
    int64_t vlen = m->vregs.len;
    int64_t sum = 0;
    for (int64_t e = (IR_ST_LOCAL < elen ? IR_ST_LOCAL : 0); e < elen; e += 30) {
        IR_FN(dispatch_c)(m, e, acc);
        sum += 1;
    }
    for (int64_t v = (IR_ST_LOCAL < vlen ? IR_ST_LOCAL : 0); v < vlen; v += 30) {
        IR_FN(dispatch_d)(m, v, acc);
    }
    if (vlen > 0) {
        acc->mask |= 128;
        acc->hash = IR_FN(post_b)(sum, vlen, acc->hash);
    }
}

static void IR_FN(sweep_c)(IrModule *m, StageAcc *acc) {
    acc->mask |= 16384;
    int64_t blen = m->blocks.len;
    for (int64_t b = (IR_ST_LOCAL < blen ? IR_ST_LOCAL : 0); b < blen; b += 30) {
        uint64_t bmw = ir_block_metric_word(&m->blocks.data[b]);
        acc->hash = ir_fnv_mix(acc->hash, bmw);
        acc->work += (int64_t)(bmw & 31ULL);
    }
}

static void IR_FN(sweep_d)(IrModule *m, StageAcc *acc) {
    acc->mask |= 524288;
    int64_t ilen = m->instrs.len;
    int64_t blen = m->blocks.len;
    for (int64_t i = IR_ST_LOCAL; i < ilen; i += 30) {
        IR_FN(dispatch_e)(m, i, acc);
    }
    for (int64_t b = (IR_ST_LOCAL < blen ? IR_ST_LOCAL : 0); b < blen; b += 30) {
        const IrBlock *blk = &m->blocks.data[b];
        uint64_t bmw = ir_block_metric_word(blk);
        int64_t sc = IR_FN(leaf_g)(bmw, (int64_t)blk->exec_weight, (int64_t)blk->loop_depth);
        acc->hash = ir_fnv_mix(acc->hash, bmw ^ (uint64_t)sc);
        acc->work += (sc & 31);
    }
}

static void IR_FN(run_stage)(IrModule *m) {
    StageAcc acc = {m->stats.checksum ^ (uint64_t)IR_ST_SALT, 0, 0};
    IR_FN(sweep_a)(m, &acc);
    IR_FN(sweep_b)(m, &acc);
    IR_FN(sweep_c)(m, &acc);
    IR_FN(sweep_d)(m, &acc);
    acc.mask |= 32768;
    ir_record_stage_exec(m, IR_ST_ID, acc.mask);
    m->stats.checksum = ir_fnv_mix(m->stats.checksum, acc.hash ^ (uint64_t)acc.work);
}

#undef IR_FN
