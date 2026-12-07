/* benchmarks/large_multimod_ir/ir_tmpl_isel.h - Instruction selection & Machine-IR lowering X-macro. */
#ifndef IR_CAT2
#define IR_CAT2(a, b) a##b
#define IR_CAT(a, b) IR_CAT2(a, b)
#endif
#define IR_FN(base) IR_CAT(IR_ST_NAME, _##base)

static int64_t IR_FN(leaf_a)(int64_t op, int64_t ty, int64_t lat) {
    int64_t a = (op + IR_ST_SALT) ^ (((ty & 7) << 4) + (lat & 31));
    int64_t b = (a & 2047) * 17 + IR_ST_ID;
    int64_t c = b ^ ((op & 15) << 3);
    int64_t d = (c & 2047) * 13 + IR_ST_LOCAL;
    int64_t e = d ^ (lat & 63);
    return (e & 65535) + (a & 255);
}

static int64_t IR_FN(leaf_b)(int64_t dst, int64_t s0, int64_t s1) {
    int64_t x = (dst + IR_ST_SALT) ^ ((s0 & 63) + (s1 & 63));
    int64_t y = (x & 2047) * 29 + IR_ST_LOCAL;
    int64_t z = y ^ ((dst & 31) << 3);
    int64_t w = (z & 2047) * 19 + IR_ST_ID;
    int64_t r = w ^ ((s0 & 31) + (s1 & 31));
    return (r & 65535) + (y & 127);
}

static int64_t IR_FN(leaf_c)(int64_t imm, int64_t rc, int64_t fl) {
    int64_t p = (rc & 15) * 13 + (imm & 1023);
    int64_t q = (p + IR_ST_SALT) ^ (fl & 127);
    int64_t r = (q & 2047) * 11 + IR_ST_ID;
    int64_t s = r ^ (IR_ST_LOCAL + ((rc & 7) << 4));
    int64_t t = (s & 2047) * 7 + (imm & 255);
    return (t & 65535) + (p & 63);
}

static int64_t IR_FN(leaf_d)(int64_t bk, int64_t cost, int64_t uses) {
    int64_t d = (bk + IR_ST_SALT) ^ (cost + IR_ST_LOCAL);
    int64_t e = (d & 2047) * 19 + (uses & 255);
    int64_t f = e ^ ((cost & 15) << 4);
    int64_t g = (f & 2047) * 23 + IR_ST_ID;
    int64_t h = g ^ (bk & 511);
    return (h & 65535) + (d & 127);
}

static int64_t IR_FN(leaf_e)(int64_t mop, int64_t lat, int64_t enc_lo) {
    int64_t u = (mop + IR_ST_SALT) ^ (enc_lo & 1023);
    int64_t v = (u & 2047) * 23 + (lat & 31) * 7;
    int64_t w = v ^ (IR_ST_ID + IR_ST_LOCAL);
    int64_t x = (w & 2047) * 17 + (mop & 255);
    int64_t y = x ^ ((lat & 15) << 3);
    return (y & 65535) + (u & 255);
}

static int64_t IR_FN(leaf_f)(int64_t w_id, int64_t prio, int64_t mlen) {
    int64_t s = (w_id + IR_ST_SALT) ^ (prio + IR_ST_LOCAL);
    int64_t t = (s & 2047) * 31 + (mlen & 1023);
    int64_t u = t ^ ((prio & 31) << 2);
    int64_t v = (u & 2047) * 13 + IR_ST_ID;
    int64_t w = v ^ (w_id & 255);
    return (w & 65535) + (t & 127);
}

static int64_t IR_FN(leaf_g)(uint64_t enc, uint64_t tlw, int64_t lat) {
    int64_t a = ((int64_t)(enc & 4095ULL)) ^ (IR_ST_SALT + (lat & 63));
    int64_t b = (a & 2047) * 27 + (int64_t)(tlw & 1023ULL);
    int64_t c = b ^ (IR_ST_ID + IR_ST_LOCAL);
    int64_t d = (c & 2047) * 17 + (int64_t)((enc >> 12) & 511ULL);
    int64_t e = d ^ (int64_t)((tlw >> 8) & 255ULL);
    return (e & 65535) + (c & 255);
}

static int64_t IR_FN(leaf_h)(uint64_t dig, uint64_t bmw, int64_t idx) {
    int64_t a = ((int64_t)(dig & 4095ULL)) ^ (IR_ST_SALT + idx);
    int64_t b = (a & 2047) * 19 + (int64_t)(bmw & 1023ULL);
    int64_t c = b ^ (int64_t)((dig >> 11) & 1023ULL);
    int64_t d = (c & 2047) * 29 + IR_ST_ID;
    int64_t e = d ^ (IR_ST_LOCAL + (idx & 255));
    return (e & 65535) + (d & 127);
}

static uint64_t IR_FN(post_a)(int64_t emitted, int64_t mlen, uint64_t h) {
    uint64_t x = h ^ (uint64_t)(emitted + IR_ST_SALT);
    uint64_t y = (x ^ (((uint64_t)mlen) << 9)) * 0x9e3779b97f4a7c15ULL;
    uint64_t z = y ^ (y >> 27);
    uint64_t w = (z ^ (uint64_t)(IR_ST_ID + 113)) * 0x517cc1b727220a95ULL;
    return w ^ (w >> 31);
}

static uint64_t IR_FN(post_b)(int64_t folded, int64_t mlen, uint64_t h) {
    uint64_t x = h ^ (uint64_t)(folded + IR_ST_LOCAL);
    uint64_t y = (x ^ (((uint64_t)mlen) << 7)) * 0xbf58476d1ce4e5b9ULL;
    uint64_t z = y ^ (y >> 29);
    uint64_t w = (z ^ (uint64_t)(IR_ST_SALT + 127)) * 0x94d049bb133111ebULL;
    return w ^ (w >> 27);
}

static void IR_FN(dispatch_a)(IrModule *m, int64_t idx, StageAcc *acc) {
    acc->mask |= 256;
    IrInstr *inst = &m->instrs.data[idx];
    uint64_t tlw = ir_type_layout_word(&m->types.data[inst->ty]);
    int64_t cw = ir_instr_cost_word(inst);
    int32_t lat = ir_mir_latency(inst->op, inst->ty, inst->flags);
    int32_t rc = ir_reg_class_for(inst->ty, inst->op);
    int32_t mop_code = inst->op * 4 + rc;
    int32_t dreg = (int32_t)((int64_t)inst->vreg & 31);
    int32_t s0 = (inst->lhs >= 0) ? (int32_t)((int64_t)inst->lhs & 31) : 0;
    int32_t s1 = (inst->rhs >= 0) ? (int32_t)((int64_t)inst->rhs & 31) : 0;
    IrMirOp mop = {
        mop_code, dreg, s0, s1, inst->aux, inst->block,
        (lat > 0) ? lat : 1, inst->flags | FLAG_LOWERED
    };
    (void)ir_mir_buf_push(&m->mir, mop);
    inst->flags |= FLAG_LOWERED;
    m->stats.mir_emitted += 1;
    int64_t v = IR_FN(leaf_a)((int64_t)inst->op, (int64_t)inst->ty, (int64_t)lat) +
                IR_FN(leaf_b)((int64_t)dreg, (int64_t)s0, (int64_t)s1);
    acc->hash = ir_fnv_mix(acc->hash, tlw ^ (((uint64_t)cw) ^ ((uint64_t)v)));
    acc->work += (v & 63);
}

static void IR_FN(dispatch_b)(IrModule *m, int64_t idx, StageAcc *acc) {
    acc->mask |= 512;
    const IrInstr *inst = &m->instrs.data[idx];
    uint64_t dig = ir_instr_digest(inst);
    int32_t rc = ir_reg_class_for(inst->ty, inst->op);
    int64_t v = IR_FN(leaf_c)(inst->aux, (int64_t)rc, (int64_t)inst->flags) +
                IR_FN(leaf_d)((int64_t)inst->block, (int64_t)inst->cost, (int64_t)inst->use_count);
    if ((inst->op == OP_LOAD || inst->op == OP_STORE || inst->op == OP_MUL) &&
        m->mir.len < m->instrs.len * 2) {
        IrMirOp fmop = {
            64 + inst->op,
            (int32_t)((int64_t)inst->vreg & 31),
            (int32_t)(((int64_t)inst->lhs + 32) & 31),
            (int32_t)(v & 31),
            inst->aux + IR_ST_SALT,
            inst->block,
            2,
            inst->flags | 256U
        };
        (void)ir_mir_buf_push(&m->mir, fmop);
        m->stats.mir_emitted += 1;
    }
    acc->hash = ir_fnv_mix(acc->hash, dig ^ (uint64_t)v);
    acc->work += (v & 63);
}

static void IR_FN(dispatch_c)(IrModule *m, int64_t midx, StageAcc *acc) {
    acc->mask |= 1024;
    IrMirOp *mop = &m->mir.data[midx];
    uint64_t enc = ir_mir_encode_word(mop);
    int64_t v = IR_FN(leaf_e)((int64_t)mop->opcode, (int64_t)mop->latency, (int64_t)(enc & 2047ULL));
    if (mop->latency > 2 && (v & 7) == 0) {
        mop->latency -= 1;
        m->stats.instrs_peephole += 1;
    }
    acc->hash = ir_fnv_mix(acc->hash, enc ^ (uint64_t)v);
    acc->work += (v & 31);
}

static void IR_FN(dispatch_d)(IrModule *m, int64_t widx, StageAcc *acc) {
    acc->mask |= 2048;
    const IrWorkItem *wi = &m->work.data[widx];
    int64_t v = IR_FN(leaf_f)((int64_t)wi->instr_id, (int64_t)wi->priority, m->mir.len);
    acc->hash = ir_fnv_mix(acc->hash, ((uint64_t)(int64_t)wi->priority) ^ ((uint64_t)v));
    acc->work += (v & 31);
}

static void IR_FN(dispatch_e)(IrModule *m, int64_t midx, StageAcc *acc) {
    acc->mask |= 262144;
    int64_t mlen = m->mir.len;
    int64_t ilen = m->instrs.len;
    const IrMirOp *mop = &m->mir.data[midx];
    const IrBlock *blk = &m->blocks.data[mop->block];
    const IrTypeDesc *td = &m->types.data[(int64_t)mop->opcode & 7];
    const IrInstr *inst = &m->instrs.data[(midx < ilen) ? midx : (midx & 63)];
    uint64_t enc = ir_mir_encode_word(mop);
    uint64_t bmw = ir_block_metric_word(blk);
    uint64_t tlw = ir_type_layout_word(td);
    uint64_t dig = ir_instr_digest(inst);
    int64_t cw = ir_instr_cost_word(inst);
    int32_t lat = ir_mir_latency(inst->op, inst->ty, mop->flags);
    int64_t g0 = IR_FN(leaf_g)(enc, tlw, (int64_t)mop->latency + (int64_t)lat);
    int64_t h0 = IR_FN(leaf_h)(dig, bmw, midx);
    uint64_t comb = (enc ^ dig) ^ (bmw ^ (tlw ^ (uint64_t)(g0 + (h0 + cw))));
    acc->hash = ir_fnv_mix(acc->hash, comb);
    acc->work += ((g0 + h0) & 63);
    if (m->work.len < ilen * 2 && midx < mlen && ((midx + IR_ST_LOCAL) & 31) == 4) {
        IrWorkItem wi = {inst->id, mop->block, (int32_t)((g0 + h0) & 1023), 5};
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
        uint64_t dig = ir_instr_digest(inst);
        uint64_t bmw = ir_block_metric_word(&m->blocks.data[inst->block]);
        uint64_t tlw = ir_type_layout_word(&m->types.data[inst->ty]);
        int64_t s0 = IR_FN(leaf_a)((int64_t)inst->op, (int64_t)inst->ty, (int64_t)inst->cost);
        int64_t s1 = IR_FN(leaf_b)((int64_t)inst->vreg, (int64_t)inst->lhs, (int64_t)inst->rhs);
        int64_t s2 = IR_FN(leaf_c)(inst->aux, (int64_t)inst->ty, (int64_t)inst->flags);
        int64_t s3 = IR_FN(leaf_d)((int64_t)inst->block, (int64_t)inst->cost, (int64_t)inst->use_count);
        int64_t s4 = IR_FN(leaf_e)((int64_t)inst->op, (int64_t)inst->cost, cw);
        int64_t s5 = IR_FN(leaf_f)(i, s0 + s1, m->mir.len);
        int64_t s6 = IR_FN(leaf_g)(dig, tlw, (int64_t)inst->cost);
        int64_t s7 = IR_FN(leaf_h)(dig, bmw, i);
        acc->mask |= 196671;
        sum += ((s2 + (s3 + (s4 + (s5 + (s6 + s7))))) & 255);
        IR_FN(dispatch_a)(m, i, acc);
        IR_FN(dispatch_b)(m, i, acc);
    }
    if (ilen > 0) {
        acc->mask |= 64;
        acc->hash = IR_FN(post_a)(sum, m->mir.len, acc->hash);
    }
}

static void IR_FN(sweep_b)(IrModule *m, StageAcc *acc) {
    acc->mask |= 8192;
    int64_t mlen = m->mir.len;
    int64_t wlen = m->work.len;
    int64_t sum = 0;
    for (int64_t k = (IR_ST_LOCAL < mlen ? IR_ST_LOCAL : 0); k < mlen; k += 30) {
        IR_FN(dispatch_c)(m, k, acc);
        sum += 1;
    }
    for (int64_t w = (IR_ST_LOCAL < wlen ? IR_ST_LOCAL : 0); w < wlen; w += 30) {
        IR_FN(dispatch_d)(m, w, acc);
    }
    if (mlen > 0) {
        acc->mask |= 128;
        acc->hash = IR_FN(post_b)(sum, mlen, acc->hash);
    }
}

static void IR_FN(sweep_c)(IrModule *m, StageAcc *acc) {
    acc->mask |= 16384;
    int64_t mlen = m->mir.len;
    for (int64_t k = (IR_ST_LOCAL < mlen ? IR_ST_LOCAL : 0); k < mlen; k += 30) {
        uint64_t enc = ir_mir_encode_word(&m->mir.data[k]);
        acc->hash = ir_fnv_mix(acc->hash, enc);
        acc->work += (int64_t)(enc & 15ULL);
    }
}

static void IR_FN(sweep_d)(IrModule *m, StageAcc *acc) {
    acc->mask |= 524288;
    int64_t mlen = m->mir.len;
    for (int64_t k = (IR_ST_LOCAL < mlen ? IR_ST_LOCAL : 0); k < mlen; k += 30) {
        IR_FN(dispatch_e)(m, k, acc);
    }
    for (int64_t j = (IR_ST_LOCAL < mlen ? IR_ST_LOCAL : 0); j < mlen; j += 30) {
        const IrMirOp *mop = &m->mir.data[j];
        uint64_t enc = ir_mir_encode_word(mop);
        uint64_t tlw = ir_type_layout_word(&m->types.data[j & 7]);
        int64_t sc = IR_FN(leaf_g)(enc, tlw, (int64_t)mop->latency);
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
