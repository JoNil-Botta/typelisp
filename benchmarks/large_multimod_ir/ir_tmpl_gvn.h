/* benchmarks/large_multimod_ir/ir_tmpl_gvn.h - GVN/CSE & worklist simplification X-macro. */
#ifndef IR_CAT2
#define IR_CAT2(a, b) a##b
#define IR_CAT(a, b) IR_CAT2(a, b)
#endif
#define IR_FN(base) IR_CAT(IR_ST_NAME, _##base)

static int64_t IR_FN(leaf_a)(uint64_t gk, int64_t dom, int64_t op) {
    int64_t a = ((int64_t)(gk & 4095ULL)) ^ (IR_ST_SALT + dom);
    int64_t b = (a & 2047) * 17 + ((op & 15) << 3);
    int64_t c = b ^ (IR_ST_ID + IR_ST_LOCAL);
    int64_t d = (c & 2047) * 13 + (int64_t)((gk >> 12) & 511ULL);
    int64_t e = d ^ (dom & 255);
    return (e & 65535) + (a & 255);
}

static int64_t IR_FN(leaf_b)(int64_t id, int64_t hit, int64_t uses) {
    int64_t x = (id + IR_ST_SALT) ^ (hit + IR_ST_LOCAL);
    int64_t y = (x & 2047) * 29 + (uses & 255);
    int64_t z = y ^ ((hit & 31) << 4);
    int64_t w = (z & 2047) * 19 + (id & 255);
    int64_t r = w ^ (IR_ST_ID + (uses & 63));
    return (r & 65535) + (y & 127);
}

static int64_t IR_FN(leaf_c)(int64_t lhs, int64_t rhs, int64_t cw) {
    int64_t p = (lhs & 255) * 11 + (rhs & 255) * 13;
    int64_t q = (p + IR_ST_SALT) ^ (cw & 1023);
    int64_t r = (q & 2047) * 7 + IR_ST_ID;
    int64_t s = r ^ (IR_ST_LOCAL + ((lhs & 31) << 3));
    int64_t t = (s & 2047) * 17 + (rhs & 255);
    return (t & 65535) + (p & 63);
}

static int64_t IR_FN(leaf_d)(int64_t bid, int64_t len, int64_t depth) {
    int64_t d = (bid + IR_ST_SALT) ^ ((depth & 15) << 4);
    int64_t e = (d & 2047) * 19 + (len & 255);
    int64_t f = e ^ (IR_ST_LOCAL + IR_ST_ID);
    int64_t g = (f & 2047) * 23 + (bid & 511);
    int64_t h = g ^ ((len & 31) << 2);
    return (h & 65535) + (d & 127);
}

static int64_t IR_FN(leaf_e)(int64_t prio, int64_t reason, int64_t fl) {
    int64_t u = (prio + IR_ST_SALT) ^ ((reason & 15) * 9);
    int64_t v = (u & 2047) * 23 + (fl & 127);
    int64_t w = v ^ ((reason & 7) << 5);
    int64_t x = (w & 2047) * 13 + IR_ST_ID;
    int64_t y = x ^ (IR_ST_LOCAL + (prio & 255));
    return (y & 65535) + (v & 255);
}

static int64_t IR_FN(leaf_f)(int64_t key_lo, int64_t ep, int64_t hits) {
    int64_t s = (key_lo + IR_ST_SALT) ^ (ep + IR_ST_LOCAL);
    int64_t t = (s & 2047) * 31 + (hits & 255);
    int64_t u = t ^ (IR_ST_ID + ((ep & 15) << 3));
    int64_t v = (u & 2047) * 11 + (key_lo & 511);
    int64_t w = v ^ (hits & 127);
    return (w & 65535) + (s & 255);
}

static int64_t IR_FN(leaf_g)(uint64_t gk, uint64_t bmw, int64_t cw) {
    int64_t a = ((int64_t)(gk & 4095ULL)) ^ (IR_ST_SALT + (cw & 511));
    int64_t b = (a & 2047) * 17 + (int64_t)(bmw & 1023ULL);
    int64_t c = b ^ (IR_ST_ID + IR_ST_LOCAL);
    int64_t d = (c & 2047) * 29 + (int64_t)((gk >> 16) & 511ULL);
    int64_t e = d ^ (int64_t)((bmw >> 8) & 255ULL);
    return (e & 65535) + (c & 255);
}

static int64_t IR_FN(leaf_h)(uint64_t dig, uint64_t tlw, int64_t idx) {
    int64_t a = ((int64_t)(dig & 4095ULL)) ^ (IR_ST_SALT + idx);
    int64_t b = (a & 2047) * 23 + (int64_t)(tlw & 1023ULL);
    int64_t c = b ^ (int64_t)((dig >> 13) & 1023ULL);
    int64_t d = (c & 2047) * 19 + IR_ST_ID;
    int64_t e = d ^ (IR_ST_LOCAL + (idx & 255));
    return (e & 65535) + (d & 127);
}

static uint64_t IR_FN(post_a)(int64_t sum, int64_t glen, uint64_t h) {
    uint64_t x = h ^ (uint64_t)(sum + IR_ST_SALT);
    uint64_t y = (x ^ (((uint64_t)glen) << 8)) * 0x9e3779b97f4a7c15ULL;
    uint64_t z = y ^ (y >> 29);
    uint64_t w = (z ^ (uint64_t)(IR_ST_ID + 53)) * 0x517cc1b727220a95ULL;
    return w ^ (w >> 31);
}

static uint64_t IR_FN(post_b)(int64_t sum, int64_t wlen, uint64_t h) {
    uint64_t x = h ^ (uint64_t)(sum + IR_ST_LOCAL);
    uint64_t y = (x ^ (((uint64_t)wlen) << 10)) * 0xbf58476d1ce4e5b9ULL;
    uint64_t z = y ^ (y >> 27);
    uint64_t w = (z ^ (uint64_t)(IR_ST_SALT + 71)) * 0x94d049bb133111ebULL;
    return w ^ (w >> 29);
}

static void IR_FN(dispatch_a)(IrModule *m, int64_t idx, StageAcc *acc) {
    acc->mask |= 256;
    IrInstr *inst = &m->instrs.data[idx];
    int32_t op = inst->op;
    uint32_t fl = inst->flags;
    int32_t id = inst->id;
    int32_t blk_id = inst->block;
    int32_t uses = inst->use_count;
    bool pure = ir_op_is_pure(op, fl);
    uint64_t gk = ir_instr_gvn_key(inst);
    int64_t cw = ir_instr_cost_word(inst);
    int32_t dom = m->blocks.data[blk_id].dom;
    if (pure) {
        uint64_t skey = gk ^ (uint64_t)(IR_ST_LOCAL & 3);
        int32_t hit = ir_gvn_insert(&m->gvn, skey, id);
        if (hit != id && hit >= 0 && hit < id) {
            int32_t hblk = m->instrs.data[hit].block;
            if (hblk == blk_id || hblk == dom) {
                inst->flags |= FLAG_CSE;
                inst->stage_mark = (int32_t)(IR_ST_ID + 100);
                m->stats.instrs_cse += 1;
            }
        }
        int64_t v = IR_FN(leaf_a)(gk, (int64_t)dom, (int64_t)op) +
                    IR_FN(leaf_b)((int64_t)id, (int64_t)hit, (int64_t)uses);
        acc->hash = ir_fnv_mix(acc->hash, skey ^ (uint64_t)v);
        acc->work += (v & 63);
    } else {
        acc->hash = ir_fnv_mix(acc->hash, gk ^ (uint64_t)cw);
    }
}

static void IR_FN(dispatch_b)(IrModule *m, int64_t idx, StageAcc *acc) {
    acc->mask |= 512;
    IrInstr *inst = &m->instrs.data[idx];
    int64_t cw = ir_instr_cost_word(inst);
    uint64_t dig = ir_instr_digest(inst);
    int32_t id = inst->id;
    int32_t lhs = inst->lhs;
    if (lhs >= 0) {
        uint32_t li_fl = m->instrs.data[lhs].flags;
        int32_t li_lhs = m->instrs.data[lhs].lhs;
        if ((li_fl & FLAG_CSE) != 0U && li_lhs >= 0 && li_lhs < id) {
            inst->lhs = li_lhs;
            m->stats.instrs_peephole += 1;
        }
    }
    int64_t v = IR_FN(leaf_c)((int64_t)inst->lhs, (int64_t)inst->rhs, cw);
    acc->hash = ir_fnv_mix(acc->hash, dig ^ (uint64_t)v);
    acc->work += (v & 63);
}

static void IR_FN(dispatch_c)(IrModule *m, int64_t bidx, StageAcc *acc) {
    acc->mask |= 1024;
    const IrBlock *blk = &m->blocks.data[bidx];
    uint64_t bmw = ir_block_metric_word(blk);
    int64_t v = IR_FN(leaf_d)((int64_t)blk->id, (int64_t)blk->len, (int64_t)blk->loop_depth);
    acc->hash = ir_fnv_mix(acc->hash, bmw ^ (uint64_t)v);
    acc->work += (v & 31);
    if (m->work.len < m->instrs.len * 2 && (int64_t)blk->start_idx < m->instrs.len) {
        IrWorkItem wi = {blk->start_idx, blk->id, (int32_t)(v & 511), 3};
        (void)ir_work_buf_push(&m->work, wi);
    }
}

static void IR_FN(dispatch_d)(IrModule *m, int64_t widx, StageAcc *acc) {
    acc->mask |= 2048;
    const IrWorkItem *wi = &m->work.data[widx];
    int64_t iid = (int64_t)wi->instr_id;
    if (iid >= 0 && iid < m->instrs.len) {
        const IrInstr *inst = &m->instrs.data[iid];
        uint64_t gk = ir_instr_gvn_key(inst);
        int64_t v = IR_FN(leaf_e)((int64_t)wi->priority, (int64_t)wi->reason, (int64_t)inst->flags) +
                    IR_FN(leaf_f)((int64_t)(gk & 2047ULL), (int64_t)m->gvn.epoch, (int64_t)inst->use_count);
        acc->hash = ir_fnv_mix(acc->hash, gk ^ (uint64_t)v);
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
    int64_t pair = ir_canon_pair(inst->op, inst->lhs, inst->rhs);
    bool comm = ir_op_is_commutative(inst->op);
    int64_t g0 = IR_FN(leaf_g)(gk, bmw, cw + pw);
    int64_t h0 = IR_FN(leaf_h)(dig, tlw, idx);
    uint64_t comb = (gk ^ dig) ^ (bmw ^ (tlw ^ (((uint64_t)pair) ^ (uint64_t)(g0 + (h0 + (comm ? 11 : 3))))));
    acc->hash = ir_fnv_mix(acc->hash, comb);
    acc->work += ((g0 + h0) & 63);
    if (m->work.len < ilen * 2 && ((idx + IR_ST_LOCAL) & 31) == 2) {
        IrWorkItem wi = {inst->id, inst->block, (int32_t)((g0 + h0) & 1023), 3};
        (void)ir_work_buf_push(&m->work, wi);
    }
}

static void IR_FN(sweep_a)(IrModule *m, StageAcc *acc) {
    acc->mask |= 4096;
    int64_t ilen = m->instrs.len;
    int64_t sum = 0;
    for (int64_t i = IR_ST_LOCAL; i < ilen; i += 30) {
        const IrInstr *inst = &m->instrs.data[i];
        uint64_t gk = ir_instr_gvn_key(inst);
        int64_t cw = ir_instr_cost_word(inst);
        uint64_t dig = ir_instr_digest(inst);
        uint64_t bmw = ir_block_metric_word(&m->blocks.data[inst->block]);
        uint64_t tlw = ir_type_layout_word(&m->types.data[inst->ty]);
        int64_t s0 = IR_FN(leaf_a)(gk, (int64_t)inst->block, (int64_t)inst->op);
        int64_t s1 = IR_FN(leaf_b)((int64_t)inst->id, (int64_t)inst->lhs, (int64_t)inst->use_count);
        int64_t s2 = IR_FN(leaf_c)((int64_t)inst->lhs, (int64_t)inst->rhs, cw);
        int64_t s3 = IR_FN(leaf_d)((int64_t)inst->block, (int64_t)inst->cost, 1);
        int64_t s4 = IR_FN(leaf_e)(s0 + s1, 3, (int64_t)inst->flags);
        int64_t s5 = IR_FN(leaf_f)(s2 + s3, (int64_t)m->gvn.epoch, (int64_t)inst->use_count);
        int64_t s6 = IR_FN(leaf_g)(gk, bmw, cw);
        int64_t s7 = IR_FN(leaf_h)(dig, tlw, i);
        acc->mask |= 196671;
        sum += ((s4 + (s5 + (s6 + s7))) & 255);
        IR_FN(dispatch_a)(m, i, acc);
        IR_FN(dispatch_b)(m, i, acc);
    }
    if (ilen > 0) {
        acc->mask |= 64;
        acc->hash = IR_FN(post_a)(sum, m->gvn.len, acc->hash);
    }
}

static void IR_FN(sweep_b)(IrModule *m, StageAcc *acc) {
    acc->mask |= 8192;
    int64_t blen = m->blocks.len;
    int64_t wlen = m->work.len;
    int64_t sum = 0;
    for (int64_t b = (IR_ST_LOCAL < blen ? IR_ST_LOCAL : 0); b < blen; b += 30) {
        IR_FN(dispatch_c)(m, b, acc);
        sum += 1;
    }
    for (int64_t w = (IR_ST_LOCAL < wlen ? IR_ST_LOCAL : 0); w < wlen; w += 30) {
        IR_FN(dispatch_d)(m, w, acc);
    }
    if (blen > 0) {
        acc->mask |= 128;
        acc->hash = IR_FN(post_b)(sum, wlen, acc->hash);
    }
}

static void IR_FN(sweep_c)(IrModule *m, StageAcc *acc) {
    acc->mask |= 16384;
    int64_t ilen = m->instrs.len;
    for (int64_t i = (IR_ST_LOCAL < ilen ? IR_ST_LOCAL : 0); i < ilen; i += 30) {
        const IrInstr *inst = &m->instrs.data[i];
        uint64_t dig = ir_instr_digest(inst);
        uint64_t gk = ir_instr_gvn_key(inst);
        acc->hash = ir_fnv_mix(acc->hash, dig ^ gk);
        acc->work += (int64_t)(gk & 15ULL);
    }
}

static void IR_FN(sweep_d)(IrModule *m, StageAcc *acc) {
    acc->mask |= 524288;
    int64_t ilen = m->instrs.len;
    int64_t elen = m->edges.len;
    for (int64_t i = IR_ST_LOCAL; i < ilen; i += 30) {
        IR_FN(dispatch_e)(m, i, acc);
    }
    for (int64_t e = (IR_ST_LOCAL < elen ? IR_ST_LOCAL : 0); e < elen; e += 30) {
        const IrEdge *ed = &m->edges.data[e];
        int64_t ep = ir_edge_priority(ed);
        int64_t sc = IR_FN(leaf_g)((uint64_t)ep, (uint64_t)(int64_t)ed->src, (int64_t)ed->weight);
        acc->hash = ir_fnv_mix(acc->hash, ((uint64_t)ep) ^ ((uint64_t)sc));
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
