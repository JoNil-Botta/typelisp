/* benchmarks/large_multimod_ir/ir_tmpl_scalar.h - Constant folding, algebraic & strength-reduction X-macro. */
#ifndef IR_CAT2
#define IR_CAT2(a, b) a##b
#define IR_CAT(a, b) IR_CAT2(a, b)
#endif
#define IR_FN(base) IR_CAT(IR_ST_NAME, _##base)

static int64_t IR_FN(leaf_a)(int64_t op, int64_t a, int64_t b) {
    int64_t x = (op + IR_ST_SALT) ^ ((a & 1023) + (b & 1023));
    int64_t y = (x & 2047) * 21 + ((op & 15) << 3);
    int64_t z = y ^ (IR_ST_ID + IR_ST_LOCAL);
    int64_t w = (z & 2047) * 13 + (a & 511);
    int64_t r = w ^ ((b & 31) << 4);
    return (r & 65535) + (x & 255);
}

static int64_t IR_FN(leaf_b)(int64_t aux, int64_t width, int64_t fl) {
    int64_t x = ((aux & 2047) + IR_ST_SALT) ^ ((width & 127) << 2);
    int64_t y = (x & 2047) * 17 + (fl & 127);
    int64_t z = y ^ ((fl & 15) << 5);
    int64_t w = (z & 2047) * 19 + IR_ST_ID;
    int64_t r = w ^ (IR_ST_LOCAL + (width & 63));
    return (r & 65535) + (y & 255);
}

static int64_t IR_FN(leaf_c)(int64_t sc, int64_t depth, int64_t uses) {
    int64_t p = (sc & 127) * 13 + (depth & 15) * 19;
    int64_t q = (p + IR_ST_SALT) ^ ((uses & 255) + IR_ST_LOCAL);
    int64_t r = (q & 2047) * 11 + IR_ST_ID;
    int64_t s = r ^ ((depth & 15) << 4);
    int64_t t = (s & 2047) * 7 + (sc & 255);
    return (t & 65535) + (p & 127);
}

static int64_t IR_FN(leaf_d)(int64_t lhs, int64_t rhs, int64_t id) {
    int64_t x = (lhs + IR_ST_SALT) ^ ((id & 255) << 2);
    int64_t y = (x & 2047) * 27 + (rhs & 511);
    int64_t z = y ^ (IR_ST_ID + (lhs & 63));
    int64_t w = (z & 2047) * 17 + (id & 511);
    int64_t r = w ^ (IR_ST_LOCAL + (rhs & 127));
    return (r & 65535) + (x & 127);
}

static int64_t IR_FN(leaf_e)(int64_t cost, int64_t lat, int64_t ty) {
    int64_t u = (cost + IR_ST_SALT) ^ ((lat & 31) * 7);
    int64_t v = (u & 2047) * 15 + ((ty & 7) << 4);
    int64_t w = v ^ (IR_ST_LOCAL + IR_ST_ID);
    int64_t x = (w & 2047) * 23 + (cost & 255);
    int64_t y = x ^ ((lat & 15) << 3);
    return (y & 65535) + (u & 255);
}

static int64_t IR_FN(leaf_f)(int64_t prio, int64_t mark, int64_t cnt) {
    int64_t s = (prio + IR_ST_SALT) ^ (mark + IR_ST_LOCAL);
    int64_t t = (s & 2047) * 23 + (cnt & 511);
    int64_t u = t ^ ((mark & 31) << 2);
    int64_t v = (u & 2047) * 13 + IR_ST_ID;
    int64_t w = v ^ (prio & 255);
    return (w & 65535) + (t & 127);
}

static int64_t IR_FN(leaf_g)(int64_t folded, uint64_t gk, int64_t sc) {
    int64_t a = ((folded & 2047) + IR_ST_SALT) ^ (int64_t)(gk & 2047ULL);
    int64_t b = (a & 2047) * 29 + (sc & 511);
    int64_t c = b ^ (IR_ST_ID + IR_ST_LOCAL);
    int64_t d = (c & 2047) * 11 + (int64_t)((gk >> 10) & 511ULL);
    int64_t e = d ^ (folded & 255);
    return (e & 65535) + (c & 127);
}

static int64_t IR_FN(leaf_h)(uint64_t dig, uint64_t bmw, int64_t idx) {
    int64_t a = ((int64_t)(dig & 4095ULL)) ^ (IR_ST_SALT + idx);
    int64_t b = (a & 2047) * 19 + (int64_t)(bmw & 1023ULL);
    int64_t c = b ^ (int64_t)((dig >> 11) & 1023ULL);
    int64_t d = (c & 2047) * 23 + IR_ST_ID;
    int64_t e = d ^ (IR_ST_LOCAL + (idx & 127));
    return (e & 65535) + (d & 255);
}

static uint64_t IR_FN(post_a)(int64_t folded, int64_t ilen, uint64_t h) {
    uint64_t x = h ^ (uint64_t)(folded + IR_ST_SALT);
    uint64_t y = (x ^ (((uint64_t)ilen) << 7)) * 0x94d049bb133111ebULL;
    uint64_t z = y ^ (y >> 31);
    uint64_t w = (z ^ (uint64_t)(IR_ST_ID + 17)) * 0x9e3779b97f4a7c15ULL;
    return w ^ (w >> 29);
}

static uint64_t IR_FN(post_b)(int64_t str_cnt, int64_t wlen, uint64_t h) {
    uint64_t x = h ^ (uint64_t)(str_cnt + IR_ST_LOCAL);
    uint64_t y = (x ^ (((uint64_t)wlen) << 9)) * 0x517cc1b727220a95ULL;
    uint64_t z = y ^ (y >> 27);
    uint64_t w = (z ^ (uint64_t)(IR_ST_SALT + 31)) * 0xbf58476d1ce4e5b9ULL;
    return w ^ (w >> 31);
}

static void IR_FN(dispatch_a)(IrModule *m, int64_t idx, StageAcc *acc) {
    acc->mask |= 256;
    IrInstr *inst = &m->instrs.data[idx];
    int64_t cword = ir_instr_cost_word(inst);
    uint64_t dig = ir_instr_digest(inst);
    int32_t ty = inst->ty;
    int32_t op = inst->op;
    uint32_t fl = inst->flags;
    int32_t lhs = inst->lhs;
    int32_t rhs = inst->rhs;
    int32_t width = m->types.data[ty].width_bits;
    bool pure = ir_op_is_pure(op, fl);
    if (pure && lhs >= 0 && rhs >= 0) {
        uint32_t l_fl = m->instrs.data[lhs].flags;
        uint32_t r_fl = m->instrs.data[rhs].flags;
        int64_t l_aux = m->instrs.data[lhs].aux;
        int64_t r_aux = m->instrs.data[rhs].aux;
        int64_t folded = ir_fold_alu(op, l_aux, r_aux, width);
        if ((l_fl & FLAG_CONST_VAL) != 0U && (r_fl & FLAG_CONST_VAL) != 0U) {
            inst->aux = folded;
            inst->flags |= FLAG_CONST_VAL;
            m->stats.instrs_folded += 1;
        }
        acc->hash = ir_fnv_mix(acc->hash, dig ^ (uint64_t)folded);
    }
    int64_t s = IR_FN(leaf_a)((int64_t)inst->op, inst->aux, cword) +
                IR_FN(leaf_b)(inst->aux, (int64_t)width, (int64_t)inst->flags);
    acc->work += (s & 63);
}

static void IR_FN(dispatch_b)(IrModule *m, int64_t idx, StageAcc *acc) {
    acc->mask |= 512;
    IrInstr *inst = &m->instrs.data[idx];
    int32_t depth = m->blocks.data[inst->block].loop_depth;
    int32_t sc = ir_strength_score(inst->op, inst->aux, depth);
    uint64_t gk = ir_instr_gvn_key(inst);
    if (inst->op == OP_MUL && (inst->flags & FLAG_STRENGTH) == 0U) {
        int64_t sh = 0;
        if (inst->aux == 2) sh = 1;
        else if (inst->aux == 4) sh = 2;
        else if (inst->aux == 8) sh = 3;
        if (sh > 0) {
            inst->op = OP_SHL;
            inst->aux = sh;
            inst->flags |= FLAG_STRENGTH;
            inst->cost = 1;
            m->stats.instrs_strength += 1;
        }
    }
    if (inst->lhs == inst->rhs && inst->lhs >= 0 && (inst->op == OP_XOR || inst->op == OP_SUB)) {
        inst->aux = 0;
        inst->flags |= FLAG_CONST_VAL;
        m->stats.instrs_folded += 1;
    }
    int64_t v = IR_FN(leaf_c)((int64_t)sc, (int64_t)depth, (int64_t)inst->use_count) +
                IR_FN(leaf_d)((int64_t)inst->lhs, (int64_t)inst->rhs, (int64_t)inst->id);
    acc->hash = ir_fnv_mix(acc->hash, gk ^ (uint64_t)v);
    acc->work += (v & 63);
}

static void IR_FN(dispatch_c)(IrModule *m, int64_t idx, StageAcc *acc) {
    acc->mask |= 1024;
    int64_t ilen = m->instrs.len;
    IrInstr *inst = &m->instrs.data[idx];
    bool pure = ir_op_is_pure(inst->op, inst->flags);
    int32_t lat = ir_mir_latency(inst->op, inst->ty, inst->flags);
    int64_t cw = ir_instr_cost_word(inst);
    if (pure && inst->use_count == 0 && inst->cost > 1) {
        inst->cost -= 1;
        m->stats.instrs_dce += 1;
    }
    int64_t v = IR_FN(leaf_e)((int64_t)inst->cost, (int64_t)lat, (int64_t)inst->ty);
    acc->hash = ir_fnv_mix(acc->hash, ((uint64_t)cw) ^ ((uint64_t)v));
    acc->work += (v & 31);
    if (m->work.len < ilen * 2 && (idx & 15) == (IR_ST_LOCAL & 15)) {
        IrWorkItem wi = {inst->id, inst->block, (int32_t)(cw & 511), 2};
        (void)ir_work_buf_push(&m->work, wi);
    }
}

static void IR_FN(dispatch_d)(IrModule *m, int64_t widx, StageAcc *acc) {
    acc->mask |= 2048;
    const IrWorkItem *wi = &m->work.data[widx];
    int64_t iid = (int64_t)wi->instr_id;
    if (iid >= 0 && iid < m->instrs.len) {
        const IrInstr *inst = &m->instrs.data[iid];
        uint64_t dig = ir_instr_digest(inst);
        uint64_t gk = ir_instr_gvn_key(inst);
        int64_t v = IR_FN(leaf_f)((int64_t)wi->priority, (int64_t)inst->stage_mark, (int64_t)inst->use_count);
        acc->hash = ir_fnv_mix(acc->hash, (dig ^ gk) ^ (uint64_t)v);
        acc->work += (v & 63);
    }
}

static void IR_FN(dispatch_e)(IrModule *m, int64_t idx, StageAcc *acc) {
    acc->mask |= 262144;
    int64_t ilen = m->instrs.len;
    const IrInstr *inst = &m->instrs.data[idx];
    const IrBlock *blk = &m->blocks.data[inst->block];
    const IrTypeDesc *td = &m->types.data[inst->ty];
    const IrVreg *vr = &m->vregs.data[inst->vreg];
    uint64_t gk = ir_instr_gvn_key(inst);
    int64_t cw = ir_instr_cost_word(inst);
    uint64_t dig = ir_instr_digest(inst);
    uint64_t bmw = ir_block_metric_word(blk);
    uint64_t tlw = ir_type_layout_word(td);
    int64_t pw = ir_vreg_priority_word(vr);
    int64_t fv = ir_fold_alu(inst->op, inst->aux, cw + 3, td->width_bits);
    int32_t sc = ir_strength_score(inst->op, inst->aux, blk->loop_depth);
    int64_t g0 = IR_FN(leaf_g)(fv, gk, (int64_t)sc);
    int64_t h0 = IR_FN(leaf_h)(dig, bmw, idx);
    uint64_t comb = (gk ^ dig) ^ (bmw ^ (tlw ^ (uint64_t)(g0 + (h0 + pw))));
    acc->hash = ir_fnv_mix(acc->hash, comb);
    acc->work += ((g0 + h0) & 63);
    if (m->work.len < ilen * 2 && ((idx + IR_ST_LOCAL) & 31) == 1) {
        IrWorkItem wi = {inst->id, inst->block, (int32_t)((g0 + h0) & 1023), 2};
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
        uint64_t bmw = ir_block_metric_word(&m->blocks.data[inst->block]);
        int64_t s0 = IR_FN(leaf_a)((int64_t)inst->op, inst->aux, cw);
        int64_t s1 = IR_FN(leaf_b)(inst->aux, 64, (int64_t)inst->flags);
        int64_t s2 = IR_FN(leaf_c)((int64_t)inst->cost, 1, (int64_t)inst->use_count);
        int64_t s3 = IR_FN(leaf_d)((int64_t)inst->lhs, (int64_t)inst->rhs, (int64_t)inst->id);
        int64_t s4 = IR_FN(leaf_e)((int64_t)inst->cost, (int64_t)inst->op, (int64_t)inst->ty);
        int64_t s5 = IR_FN(leaf_f)(s0 + s1, (int64_t)inst->stage_mark, s2 + s3);
        int64_t s6 = IR_FN(leaf_g)(cw, gk, (int64_t)inst->cost);
        int64_t s7 = IR_FN(leaf_h)(dig, bmw, i);
        acc->mask |= 196671;
        sum += ((s4 + (s5 + (s6 + s7))) & 255);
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
    int64_t ilen = m->instrs.len;
    int64_t wlen = m->work.len;
    int64_t sum = 0;
    for (int64_t i = (IR_ST_LOCAL < ilen ? IR_ST_LOCAL : 0); i < ilen; i += 30) {
        IR_FN(dispatch_c)(m, i, acc);
        sum += 1;
    }
    for (int64_t w = (IR_ST_LOCAL < wlen ? IR_ST_LOCAL : 0); w < wlen; w += 30) {
        IR_FN(dispatch_d)(m, w, acc);
    }
    if (ilen > 0) {
        acc->mask |= 128;
        acc->hash = IR_FN(post_b)(sum, wlen, acc->hash);
    }
}

static void IR_FN(sweep_c)(IrModule *m, StageAcc *acc) {
    acc->mask |= 16384;
    int64_t blen = m->blocks.len;
    for (int64_t b = (IR_ST_LOCAL < blen ? IR_ST_LOCAL : 0); b < blen; b += 30) {
        const IrBlock *blk = &m->blocks.data[b];
        uint64_t bmw = ir_block_metric_word(blk);
        int64_t st = (int64_t)blk->start_idx;
        uint64_t dig = (st < m->instrs.len) ? ir_instr_digest(&m->instrs.data[st]) : 0ULL;
        acc->hash = ir_fnv_mix(acc->hash, bmw ^ dig);
        acc->work += (int64_t)(bmw & 15ULL);
    }
}

static void IR_FN(sweep_d)(IrModule *m, StageAcc *acc) {
    acc->mask |= 524288;
    int64_t ilen = m->instrs.len;
    int64_t vlen = m->vregs.len;
    for (int64_t i = IR_ST_LOCAL; i < ilen; i += 30) {
        IR_FN(dispatch_e)(m, i, acc);
    }
    for (int64_t v = (IR_ST_LOCAL < vlen ? IR_ST_LOCAL : 0); v < vlen; v += 30) {
        const IrVreg *vr = &m->vregs.data[v];
        int64_t pw = ir_vreg_priority_word(vr);
        int64_t sc = IR_FN(leaf_g)(pw, (uint64_t)(int64_t)vr->def_instr, (int64_t)vr->use_count);
        acc->hash = ir_fnv_mix(acc->hash, ((uint64_t)pw) ^ ((uint64_t)sc));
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
