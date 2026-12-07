/* benchmarks/large_multimod_ir/ir_tmpl_fe.h - Frontend canonicalization & type-legalization stage X-macro. */
#ifndef IR_CAT2
#define IR_CAT2(a, b) a##b
#define IR_CAT(a, b) IR_CAT2(a, b)
#endif
#define IR_FN(base) IR_CAT(IR_ST_NAME, _##base)

static int64_t IR_FN(leaf_a)(int64_t op, int64_t ty, int64_t w) {
    int64_t a = (op + IR_ST_SALT) ^ ((ty & 15) << 3);
    int64_t b = (a & 4095) * 17 + (w & 1023);
    int64_t c = b ^ (IR_ST_ID + ((w & 31) << 2));
    int64_t d = (c & 2047) * 13 + (a & 511);
    int64_t e = d ^ (((op & 15) << 4) + IR_ST_LOCAL);
    return (e & 65535) + (d & 255);
}

static int64_t IR_FN(leaf_b)(int64_t lhs, int64_t rhs, int64_t fl) {
    int64_t x = (lhs + IR_ST_SALT) ^ (rhs + IR_ST_LOCAL);
    int64_t y = (x & 2047) * 29 + (fl & 63);
    int64_t z = y ^ ((lhs & 63) << 4);
    int64_t w = (z & 2047) * 19 + (rhs & 255);
    int64_t r = w ^ (IR_ST_ID + ((fl & 15) << 3));
    return (r & 65535) + (w & 127);
}

static int64_t IR_FN(leaf_c)(int64_t cost, int64_t uses, int64_t depth) {
    int64_t p = (cost & 255) * 11 + (uses & 255) * 7;
    int64_t q = (p + IR_ST_SALT) ^ ((depth & 15) << 5);
    int64_t r = (q & 2047) * 13 + IR_ST_ID;
    int64_t s = r ^ ((cost & 63) * 5 + IR_ST_LOCAL);
    int64_t t = (s & 4095) + ((uses & 31) << 2);
    return (t & 65535) + (p & 63);
}

static int64_t IR_FN(leaf_d)(int64_t bid, int64_t dom, int64_t wt) {
    int64_t d = (bid + IR_ST_SALT) ^ (dom + IR_ST_LOCAL);
    int64_t e = (d & 2047) * 19 + (wt & 511);
    int64_t f = e ^ ((dom & 31) << 3);
    int64_t g = (f & 2047) * 23 + (bid & 255);
    int64_t h = g ^ (IR_ST_ID + (wt & 127));
    return (h & 65535) + (d & 127);
}

static int64_t IR_FN(leaf_e)(int64_t ty, int64_t rc, int64_t aux) {
    int64_t u = (ty + IR_ST_SALT) ^ (aux & 1023);
    int64_t v = (u & 2047) * 23 + (rc & 15) * 9;
    int64_t w = v ^ (IR_ST_ID + ((ty & 7) << 6));
    int64_t x = (w & 2047) * 17 + (aux & 255);
    int64_t y = x ^ (IR_ST_LOCAL + ((rc & 7) << 4));
    return (y & 65535) + (v & 255);
}

static int64_t IR_FN(leaf_f)(int64_t id, int64_t mark, int64_t prio) {
    int64_t s = (id + IR_ST_SALT) ^ (mark + IR_ST_LOCAL);
    int64_t t = (s & 2047) * 31 + (prio & 1023);
    int64_t u = t ^ ((mark & 31) << 3);
    int64_t v = (u & 2047) * 11 + (id & 255);
    int64_t w = v ^ (IR_ST_ID + (prio & 63));
    return (w & 65535) + (s & 511);
}

static int64_t IR_FN(leaf_g)(int64_t cw, uint64_t tlw, int64_t op) {
    int64_t a = ((cw & 2047) + IR_ST_SALT) ^ (int64_t)(tlw & 2047ULL);
    int64_t b = (a & 2047) * 27 + ((op & 15) << 3);
    int64_t c = b ^ (IR_ST_ID + IR_ST_LOCAL);
    int64_t d = (c & 2047) * 13 + (cw & 255);
    int64_t e = d ^ (int64_t)((tlw >> 8) & 511ULL);
    return (e & 65535) + (c & 255);
}

static int64_t IR_FN(leaf_h)(uint64_t gk, uint64_t dig, int64_t idx) {
    int64_t a = ((int64_t)(gk & 4095ULL)) ^ (IR_ST_SALT + idx);
    int64_t b = (a & 2047) * 29 + (int64_t)(dig & 1023ULL);
    int64_t c = b ^ (int64_t)((gk >> 12) & 1023ULL);
    int64_t d = (c & 2047) * 17 + IR_ST_ID;
    int64_t e = d ^ (IR_ST_LOCAL + (idx & 255));
    return (e & 65535) + (d & 127);
}

static uint64_t IR_FN(post_a)(int64_t sum, int64_t count, uint64_t h) {
    uint64_t x = h ^ (uint64_t)(sum + IR_ST_SALT);
    uint64_t y = (x ^ (((uint64_t)count) << 9)) * 0x9e3779b97f4a7c15ULL;
    uint64_t z = y ^ (y >> 27);
    uint64_t w = (z ^ (uint64_t)(IR_ST_ID + IR_ST_LOCAL)) * 0x517cc1b727220a95ULL;
    return w ^ (w >> 31);
}

static uint64_t IR_FN(post_b)(int64_t sum, int64_t edges, uint64_t h) {
    uint64_t x = h ^ (uint64_t)(sum + IR_ST_LOCAL);
    uint64_t y = (x ^ (((uint64_t)edges) << 11)) * 0xbf58476d1ce4e5b9ULL;
    uint64_t z = y ^ (y >> 29);
    uint64_t w = (z ^ (uint64_t)(IR_ST_SALT + IR_ST_ID)) * 0x94d049bb133111ebULL;
    return w ^ (w >> 27);
}

static void IR_FN(dispatch_a)(IrModule *m, int64_t idx, StageAcc *acc) {
    acc->mask |= 256;
    int64_t ilen = m->instrs.len;
    IrInstr *inst = &m->instrs.data[idx];
    uint64_t gkey = ir_instr_gvn_key(inst);
    int64_t cword = ir_instr_cost_word(inst);
    uint64_t dig = ir_instr_digest(inst);
    uint64_t tword = ir_type_layout_word(&m->types.data[inst->ty]);
    int64_t pair = ir_canon_pair(inst->op, inst->lhs, inst->rhs);
    int32_t new_lhs = (int32_t)(uint32_t)(((uint64_t)pair) >> 32);
    int32_t new_rhs = (int32_t)(uint32_t)(((uint64_t)pair) & 0xffffffffULL);
    if (new_lhs != inst->lhs && new_lhs < inst->id && new_rhs < inst->id) {
        inst->lhs = new_lhs;
        inst->rhs = new_rhs;
        inst->flags |= FLAG_CANON;
        m->stats.instrs_peephole += 1;
    }
    inst->stage_mark = (int32_t)(IR_ST_ID + 1);
    int64_t sc = IR_FN(leaf_a)((int64_t)inst->op, (int64_t)inst->ty, cword) +
                 IR_FN(leaf_b)((int64_t)inst->lhs, (int64_t)inst->rhs, (int64_t)inst->flags);
    acc->hash = ir_fnv_mix(acc->hash, gkey ^ (dig ^ tword));
    acc->work += (sc & 127);
    if (m->work.len < ilen * 2 && (idx & 7) == (IR_ST_LOCAL & 7)) {
        IrWorkItem wi = {inst->id, inst->block, (int32_t)(cword & 1023), (int32_t)IR_ST_ID};
        (void)ir_work_buf_push(&m->work, wi);
    }
}

static void IR_FN(dispatch_b)(IrModule *m, int64_t idx, StageAcc *acc) {
    acc->mask |= 512;
    IrInstr *inst = &m->instrs.data[idx];
    int32_t t0 = inst->ty;
    int32_t lhs_id = inst->lhs;
    int32_t t1 = (lhs_id >= 0) ? m->instrs.data[lhs_id].ty : t0;
    bool ok = ir_type_compat(t0, t1, inst->op);
    int32_t lat = ir_mir_latency(inst->op, t0, inst->flags);
    int32_t rc = ir_reg_class_for(t0, inst->op);
    uint64_t tlw = ir_type_layout_word(&m->types.data[t0]);
    uint64_t bmw = ir_block_metric_word(&m->blocks.data[inst->block]);
    if (ok) inst->cost = (lat > 0) ? lat : 1;
    int64_t v = IR_FN(leaf_c)((int64_t)inst->cost, (int64_t)inst->use_count,
                              (int64_t)m->blocks.data[inst->block].loop_depth) +
                IR_FN(leaf_e)((int64_t)t0, (int64_t)rc, inst->aux);
    acc->hash = ir_fnv_mix(acc->hash, tlw ^ (bmw ^ (uint64_t)v));
    acc->work += (v & 63);
}

static void IR_FN(dispatch_c)(IrModule *m, int64_t bidx, StageAcc *acc) {
    acc->mask |= 1024;
    int64_t blen = m->blocks.len;
    IrBlock *blk = &m->blocks.data[bidx];
    uint64_t bmw = ir_block_metric_word(blk);
    int64_t dscore = IR_FN(leaf_d)((int64_t)blk->id, (int64_t)blk->dom, (int64_t)blk->exec_weight);
    int32_t bonus = (int32_t)(dscore & 3);
    blk->exec_weight += bonus;
    blk->flags |= (uint32_t)((IR_ST_LOCAL + 1) & 15);
    acc->hash = ir_fnv_mix(acc->hash, bmw ^ (uint64_t)dscore);
    acc->work += (int64_t)bonus;
    if (blk->succ0 >= 0 && m->edges.len < blen * 2 && (bidx & 7) == (IR_ST_LOCAL & 7)) {
        IrEdge ne = {blk->id, blk->succ0, blk->exec_weight, 2, 0, 4U};
        (void)ir_edge_buf_push(&m->edges, ne);
    }
}

static void IR_FN(dispatch_d)(IrModule *m, int64_t eidx, StageAcc *acc) {
    acc->mask |= 2048;
    IrEdge *e = &m->edges.data[eidx];
    int64_t ep = ir_edge_priority(e);
    uint64_t src_m = ir_block_metric_word(&m->blocks.data[e->src]);
    uint64_t dst_m = ir_block_metric_word(&m->blocks.data[e->dst]);
    int64_t fs = IR_FN(leaf_f)(eidx, (int64_t)e->kind, ep);
    e->weight += (int32_t)(fs & 3);
    e->flags |= 8U;
    acc->hash = ir_fnv_mix(acc->hash, (src_m ^ dst_m) ^ (((uint64_t)ep) ^ ((uint64_t)fs)));
    acc->work += ((ep + fs) & 63);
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
    bool pure = ir_op_is_pure(inst->op, inst->flags);
    bool comm = ir_op_is_commutative(inst->op);
    int32_t lat = ir_mir_latency(inst->op, inst->ty, inst->flags);
    int32_t sc = ir_strength_score(inst->op, inst->aux, blk->loop_depth);
    int64_t g0 = IR_FN(leaf_g)(cw + pw, tlw, (int64_t)inst->op);
    int64_t h0 = IR_FN(leaf_h)(gk, dig, idx);
    int64_t extra = (pure ? 7 : 3) + (comm ? 5 : 1);
    uint64_t comb = (gk ^ dig) ^ (bmw ^ (tlw ^ (uint64_t)(g0 + (h0 + (extra + ((int64_t)lat + (int64_t)sc))))));
    acc->hash = ir_fnv_mix(acc->hash, comb);
    acc->work += ((g0 + h0) & 63);
    if (m->work.len < ilen * 2 && ((idx + IR_ST_LOCAL) & 31) == 0) {
        IrWorkItem wi = {inst->id, inst->block, (int32_t)((cw + pw) & 1023), 1};
        (void)ir_work_buf_push(&m->work, wi);
    }
}

static void IR_FN(sweep_a)(IrModule *m, StageAcc *acc) {
    acc->mask |= 4096;
    int64_t ilen = m->instrs.len;
    int64_t sum = 0;
    for (int64_t i = IR_ST_LOCAL; i < ilen; i += 30) {
        const IrInstr *inst = &m->instrs.data[i];
        int64_t cw = ir_instr_cost_word(inst);
        uint64_t gk = ir_instr_gvn_key(inst);
        uint64_t dig = ir_instr_digest(inst);
        uint64_t tlw = ir_type_layout_word(&m->types.data[inst->ty]);
        int64_t s0 = IR_FN(leaf_a)((int64_t)inst->op, (int64_t)inst->ty, cw);
        int64_t s1 = IR_FN(leaf_b)((int64_t)inst->lhs, (int64_t)inst->rhs, (int64_t)inst->flags);
        int64_t s2 = IR_FN(leaf_c)((int64_t)inst->cost, (int64_t)inst->use_count, 1);
        int64_t s3 = IR_FN(leaf_d)((int64_t)inst->block, (int64_t)inst->vreg, s0);
        int64_t s4 = IR_FN(leaf_e)((int64_t)inst->ty, (int64_t)inst->op, inst->aux);
        int64_t s5 = IR_FN(leaf_f)(i, (int64_t)inst->stage_mark, s1 + s2);
        int64_t s6 = IR_FN(leaf_g)(cw, tlw, (int64_t)inst->op);
        int64_t s7 = IR_FN(leaf_h)(gk, dig, i);
        acc->mask |= 196671;
        sum += ((s3 + (s4 + (s5 + (s6 + s7)))) & 255);
        acc->hash = ir_fnv_mix(acc->hash, gk ^ (uint64_t)sum);
        IR_FN(dispatch_a)(m, i, acc);
        IR_FN(dispatch_b)(m, i, acc);
    }
    if (ilen > 0) {
        acc->mask |= 64;
        acc->hash = IR_FN(post_a)(sum, ilen, acc->hash);
    }
}

static void IR_FN(sweep_b)(IrModule *m, StageAcc *acc) {
    acc->mask |= 8192;
    int64_t blen = m->blocks.len;
    int64_t elen = m->edges.len;
    int64_t sum = 0;
    for (int64_t b = (IR_ST_LOCAL < blen ? IR_ST_LOCAL : 0); b < blen; b += 30) {
        uint64_t bm = ir_block_metric_word(&m->blocks.data[b]);
        sum += (int64_t)(bm & 255ULL);
        IR_FN(dispatch_c)(m, b, acc);
    }
    for (int64_t e = (IR_ST_LOCAL < elen ? IR_ST_LOCAL : 0); e < elen; e += 30) {
        IR_FN(dispatch_d)(m, e, acc);
    }
    if (blen > 0) {
        acc->mask |= 128;
        acc->hash = IR_FN(post_b)(sum, elen, acc->hash);
    }
}

static void IR_FN(sweep_c)(IrModule *m, StageAcc *acc) {
    acc->mask |= 16384;
    int64_t vlen = m->vregs.len;
    for (int64_t v = (IR_ST_LOCAL < vlen ? IR_ST_LOCAL : 0); v < vlen; v += 30) {
        IrVreg *vr = &m->vregs.data[v];
        int64_t pw = ir_vreg_priority_word(vr);
        uint64_t tlw = ir_type_layout_word(&m->types.data[vr->ty]);
        int32_t rc = ir_reg_class_for(vr->ty, (int32_t)(pw & 15));
        vr->reg_class = rc;
        acc->hash = ir_fnv_mix(acc->hash, tlw ^ (uint64_t)pw);
        acc->work += (pw & 15);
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
        uint64_t tlw = ir_type_layout_word(&m->types.data[b & 7]);
        int64_t sc = IR_FN(leaf_g)((int64_t)blk->exec_weight, tlw, (int64_t)blk->loop_depth);
        acc->hash = ir_fnv_mix(acc->hash, bmw ^ (tlw ^ (uint64_t)sc));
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
