/* benchmarks/large_multimod_ir/ir_tmpl_ra.h - Register allocation, coalescing & scheduling X-macro. */
#ifndef IR_CAT2
#define IR_CAT2(a, b) a##b
#define IR_CAT(a, b) IR_CAT2(a, b)
#endif
#define IR_FN(base) IR_CAT(IR_ST_NAME, _##base)

static int64_t IR_FN(leaf_a)(int64_t pw, int64_t rc, int64_t hint) {
    int64_t a = ((pw & 2047) + IR_ST_SALT) ^ (((rc & 7) << 4) + (hint & 31));
    int64_t b = (a & 2047) * 17 + IR_ST_ID;
    int64_t c = b ^ ((hint & 15) << 3);
    int64_t d = (c & 2047) * 13 + IR_ST_LOCAL;
    int64_t e = d ^ (pw & 255);
    return (e & 65535) + (a & 255);
}

static int64_t IR_FN(leaf_b)(int64_t uses, int64_t lu, int64_t ty) {
    int64_t x = (uses + IR_ST_SALT) ^ ((lu & 511) + IR_ST_LOCAL);
    int64_t y = (x & 2047) * 29 + ((ty & 7) << 3);
    int64_t z = y ^ ((uses & 31) << 2);
    int64_t w = (z & 2047) * 19 + IR_ST_ID;
    int64_t r = w ^ (lu & 127);
    return (r & 65535) + (y & 127);
}

static int64_t IR_FN(leaf_c)(int64_t dreg, int64_t s0, int64_t s1) {
    int64_t p = (dreg & 31) * 13 + ((s0 & 63) + (s1 & 63));
    int64_t q = (p + IR_ST_SALT) ^ IR_ST_LOCAL;
    int64_t r = (q & 2047) * 11 + IR_ST_ID;
    int64_t s = r ^ ((dreg & 15) << 4);
    int64_t t = (s & 2047) * 7 + (s0 & 63);
    return (t & 65535) + (p & 63);
}

static int64_t IR_FN(leaf_d)(int64_t lat, int64_t bk, int64_t op) {
    int64_t d = (bk + IR_ST_SALT) ^ (op + IR_ST_LOCAL);
    int64_t e = (d & 2047) * 19 + ((lat & 15) << 4);
    int64_t f = e ^ (IR_ST_ID + (op & 31));
    int64_t g = (f & 2047) * 23 + (bk & 511);
    int64_t h = g ^ (lat & 31);
    return (h & 65535) + (d & 127);
}

static int64_t IR_FN(leaf_e)(uint64_t live, int64_t wt, int64_t dom) {
    int64_t u = ((int64_t)(live & 2047ULL)) ^ (IR_ST_SALT + dom);
    int64_t v = (u & 2047) * 23 + (wt & 511);
    int64_t w = v ^ (IR_ST_ID + IR_ST_LOCAL);
    int64_t x = (w & 2047) * 13 + (int64_t)((live >> 10) & 511ULL);
    int64_t y = x ^ (dom & 255);
    return (y & 65535) + (u & 255);
}

static int64_t IR_FN(leaf_f)(int64_t phys, int64_t slot, int64_t fl) {
    int64_t s = (phys + IR_ST_SALT) ^ (slot + IR_ST_LOCAL);
    int64_t t = (s & 2047) * 31 + (fl & 127);
    int64_t u = t ^ ((phys & 15) << 3);
    int64_t v = (u & 2047) * 11 + IR_ST_ID;
    int64_t w = v ^ (slot & 255);
    return (w & 65535) + (t & 127);
}

static int64_t IR_FN(leaf_g)(int64_t pw, uint64_t enc, int64_t rc) {
    int64_t a = ((pw & 2047) + IR_ST_SALT) ^ (int64_t)(enc & 2047ULL);
    int64_t b = (a & 2047) * 27 + ((rc & 7) << 4);
    int64_t c = b ^ (IR_ST_ID + IR_ST_LOCAL);
    int64_t d = (c & 2047) * 19 + (int64_t)((enc >> 12) & 511ULL);
    int64_t e = d ^ (pw & 255);
    return (e & 65535) + (c & 255);
}

static int64_t IR_FN(leaf_h)(uint64_t bmw, uint64_t enc, int64_t idx) {
    int64_t a = ((int64_t)(bmw & 4095ULL)) ^ (IR_ST_SALT + idx);
    int64_t b = (a & 2047) * 17 + (int64_t)(enc & 1023ULL);
    int64_t c = b ^ (int64_t)((bmw >> 10) & 1023ULL);
    int64_t d = (c & 2047) * 23 + IR_ST_ID;
    int64_t e = d ^ (IR_ST_LOCAL + (idx & 255));
    return (e & 65535) + (d & 127);
}

static uint64_t IR_FN(post_a)(int64_t spills, int64_t vlen, uint64_t h) {
    uint64_t x = h ^ (uint64_t)(spills + IR_ST_SALT);
    uint64_t y = (x ^ (((uint64_t)vlen) << 8)) * 0x94d049bb133111ebULL;
    uint64_t z = y ^ (y >> 29);
    uint64_t w = (z ^ (uint64_t)(IR_ST_ID + 149)) * 0x9e3779b97f4a7c15ULL;
    return w ^ (w >> 31);
}

static uint64_t IR_FN(post_b)(int64_t coals, int64_t mlen, uint64_t h) {
    uint64_t x = h ^ (uint64_t)(coals + IR_ST_LOCAL);
    uint64_t y = (x ^ (((uint64_t)mlen) << 10)) * 0x517cc1b727220a95ULL;
    uint64_t z = y ^ (y >> 27);
    uint64_t w = (z ^ (uint64_t)(IR_ST_SALT + 157)) * 0xbf58476d1ce4e5b9ULL;
    return w ^ (w >> 29);
}

static void IR_FN(dispatch_a)(IrModule *m, int64_t vidx, StageAcc *acc) {
    acc->mask |= 256;
    IrVreg *vr = &m->vregs.data[vidx];
    int64_t pw = ir_vreg_priority_word(vr);
    int64_t v = IR_FN(leaf_a)(pw, (int64_t)vr->reg_class, (int64_t)vr->hint) +
                IR_FN(leaf_b)((int64_t)vr->use_count, (int64_t)vr->loop_uses, (int64_t)vr->ty);
    int32_t cand_reg = (int32_t)(((int64_t)vr->hint + v) & 15);
    if (vr->loop_uses > 0 || pw > 24) {
        vr->phys_reg = cand_reg;
        vr->spill_slot = -1;
    } else {
        vr->phys_reg = -1;
        vr->spill_slot = (int32_t)(vidx & 255);
        m->stats.spills += 1;
    }
    acc->hash = ir_fnv_mix(acc->hash, ((uint64_t)pw) ^ ((uint64_t)v));
    acc->work += (v & 63);
}

static void IR_FN(dispatch_b)(IrModule *m, int64_t midx, StageAcc *acc) {
    acc->mask |= 512;
    IrMirOp *mop = &m->mir.data[midx];
    uint64_t enc = ir_mir_encode_word(mop);
    int64_t v = IR_FN(leaf_c)((int64_t)mop->dst_reg, (int64_t)mop->src0_reg, (int64_t)mop->src1_reg) +
                IR_FN(leaf_d)((int64_t)mop->latency, (int64_t)mop->block, (int64_t)mop->opcode);
    if (mop->dst_reg != mop->src0_reg && (v & 3) == 0) {
        mop->dst_reg = (int32_t)((int64_t)mop->src0_reg & 15);
        m->stats.coalesces += 1;
    }
    acc->hash = ir_fnv_mix(acc->hash, enc ^ (uint64_t)v);
    acc->work += (v & 63);
}

static void IR_FN(dispatch_c)(IrModule *m, int64_t bidx, StageAcc *acc) {
    acc->mask |= 1024;
    const IrBlock *blk = &m->blocks.data[bidx];
    uint64_t bmw = ir_block_metric_word(blk);
    int64_t v = IR_FN(leaf_e)(blk->live_in ^ blk->live_out, (int64_t)blk->exec_weight, (int64_t)blk->dom);
    acc->hash = ir_fnv_mix(acc->hash, bmw ^ (uint64_t)v);
    acc->work += (v & 31);
    if (m->work.len < m->instrs.len * 2 && (int64_t)blk->start_idx < m->instrs.len) {
        IrWorkItem wi = {blk->start_idx, blk->id, (int32_t)(v & 255), 6};
        (void)ir_work_buf_push(&m->work, wi);
    }
}

static void IR_FN(dispatch_d)(IrModule *m, int64_t vidx, StageAcc *acc) {
    acc->mask |= 2048;
    IrVreg *vr = &m->vregs.data[vidx];
    int64_t pw = ir_vreg_priority_word(vr);
    int64_t v = IR_FN(leaf_f)((int64_t)(vr->phys_reg + 2), (int64_t)(vr->spill_slot + 2), (int64_t)vr->flags);
    vr->flags |= 16U;
    acc->hash = ir_fnv_mix(acc->hash, ((uint64_t)pw) ^ ((uint64_t)v));
    acc->work += (v & 31);
}

static void IR_FN(dispatch_e)(IrModule *m, int64_t vidx, StageAcc *acc) {
    acc->mask |= 262144;
    int64_t ilen = m->instrs.len;
    int64_t mlen = m->mir.len;
    const IrVreg *vr = &m->vregs.data[vidx];
    int64_t def_i = (vr->def_instr >= 0 && (int64_t)vr->def_instr < ilen) ? (int64_t)vr->def_instr : 0;
    const IrInstr *inst = &m->instrs.data[def_i];
    const IrBlock *blk = &m->blocks.data[inst->block];
    const IrMirOp *mop = &m->mir.data[(vidx < mlen) ? vidx : (vidx & 63)];
    const IrTypeDesc *td = &m->types.data[vr->ty];
    int64_t pw = ir_vreg_priority_word(vr);
    uint64_t enc = ir_mir_encode_word(mop);
    uint64_t bmw = ir_block_metric_word(blk);
    uint64_t dig = ir_instr_digest(inst);
    uint64_t tlw = ir_type_layout_word(td);
    int32_t rc = ir_reg_class_for(vr->ty, inst->op);
    int64_t g0 = IR_FN(leaf_g)(pw, enc, (int64_t)rc);
    int64_t h0 = IR_FN(leaf_h)(bmw, enc, vidx);
    uint64_t comb = (enc ^ dig) ^ (bmw ^ (tlw ^ (uint64_t)(g0 + (h0 + pw))));
    acc->hash = ir_fnv_mix(acc->hash, comb);
    acc->work += ((g0 + h0) & 63);
    if (m->work.len < ilen * 2 && ((vidx + IR_ST_LOCAL) & 31) == 5) {
        IrWorkItem wi = {inst->id, inst->block, (int32_t)((g0 + h0) & 1023), 6};
        (void)ir_work_buf_push(&m->work, wi);
    }
}

static void IR_FN(sweep_a)(IrModule *m, StageAcc *acc) {
    acc->mask |= 4096;
    int64_t vlen = m->vregs.len;
    int64_t mlen = m->mir.len;
    int64_t sum = 0;
    for (int64_t v = IR_ST_LOCAL; v < vlen; v += 30) {
        const IrVreg *vr = &m->vregs.data[v];
        int64_t pw = ir_vreg_priority_word(vr);
        const IrMirOp *mop = &m->mir.data[(v < mlen) ? v : (v & 63)];
        uint64_t enc = ir_mir_encode_word(mop);
        uint64_t bmw = ir_block_metric_word(&m->blocks.data[mop->block]);
        int64_t s0 = IR_FN(leaf_a)(pw, (int64_t)vr->reg_class, (int64_t)vr->hint);
        int64_t s1 = IR_FN(leaf_b)((int64_t)vr->use_count, (int64_t)vr->loop_uses, (int64_t)vr->ty);
        int64_t s2 = IR_FN(leaf_c)((int64_t)vr->hint, (int64_t)vr->reg_class, (int64_t)vr->ty);
        int64_t s3 = IR_FN(leaf_d)(2, (int64_t)vr->def_instr, (int64_t)vr->ty);
        int64_t s4 = IR_FN(leaf_e)((uint64_t)pw, s0 + s1, (int64_t)vr->def_instr);
        int64_t s5 = IR_FN(leaf_f)(s2 + s3, (int64_t)vr->use_count, (int64_t)vr->flags);
        int64_t s6 = IR_FN(leaf_g)(pw, enc, (int64_t)vr->reg_class);
        int64_t s7 = IR_FN(leaf_h)(bmw, enc, v);
        acc->mask |= 196671;
        sum += ((s4 + (s5 + (s6 + s7))) & 255);
        IR_FN(dispatch_a)(m, v, acc);
        IR_FN(dispatch_d)(m, v, acc);
    }
    if (vlen > 0) {
        acc->mask |= 64;
        acc->hash = IR_FN(post_a)(sum, vlen, acc->hash);
    }
}

static void IR_FN(sweep_b)(IrModule *m, StageAcc *acc) {
    acc->mask |= 8192;
    int64_t mlen = m->mir.len;
    int64_t blen = m->blocks.len;
    int64_t sum = 0;
    for (int64_t k = (IR_ST_LOCAL < mlen ? IR_ST_LOCAL : 0); k < mlen; k += 30) {
        IR_FN(dispatch_b)(m, k, acc);
        sum += 1;
    }
    for (int64_t b = (IR_ST_LOCAL < blen ? IR_ST_LOCAL : 0); b < blen; b += 30) {
        IR_FN(dispatch_c)(m, b, acc);
    }
    if (mlen > 0) {
        acc->mask |= 128;
        acc->hash = IR_FN(post_b)(sum, mlen, acc->hash);
    }
}

static void IR_FN(sweep_c)(IrModule *m, StageAcc *acc) {
    acc->mask |= 16384;
    int64_t mlen = m->mir.len;
    int64_t lat_sum = 0;
    for (int64_t k = (IR_ST_LOCAL < mlen ? IR_ST_LOCAL : 0); k < mlen; k += 30) {
        const IrMirOp *mop = &m->mir.data[k];
        uint64_t enc = ir_mir_encode_word(mop);
        lat_sum += (int64_t)mop->latency;
        acc->hash = ir_fnv_mix(acc->hash, enc ^ (uint64_t)lat_sum);
    }
    acc->work += (lat_sum & 255);
}

static void IR_FN(sweep_d)(IrModule *m, StageAcc *acc) {
    acc->mask |= 524288;
    int64_t vlen = m->vregs.len;
    int64_t mlen = m->mir.len;
    for (int64_t v = IR_ST_LOCAL; v < vlen; v += 30) {
        IR_FN(dispatch_e)(m, v, acc);
    }
    for (int64_t k = (IR_ST_LOCAL < mlen ? IR_ST_LOCAL : 0); k < mlen; k += 30) {
        const IrMirOp *mop = &m->mir.data[k];
        uint64_t enc = ir_mir_encode_word(mop);
        int64_t sc = IR_FN(leaf_g)((int64_t)mop->latency, enc, (int64_t)mop->dst_reg);
        acc->hash = ir_fnv_mix(acc->hash, enc ^ (uint64_t)sc);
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
