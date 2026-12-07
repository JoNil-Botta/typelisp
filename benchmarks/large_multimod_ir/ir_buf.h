/* benchmarks/large_multimod_ir/ir_buf.h - Growable typed IR buffers with cold-tail grow-guards. */
#ifndef LARGE_MULTIMOD_IR_BUF_H
#define LARGE_MULTIMOD_IR_BUF_H

#include <stdlib.h>
#include <string.h>
#include "ir_types.h"

typedef struct {
    IrTypeDesc *data;
    int64_t len;
    int64_t cap;
    int64_t grow_count;
} IrTypeBuf;

typedef struct {
    IrInstr *data;
    int64_t len;
    int64_t cap;
    int64_t grow_count;
} IrInstrBuf;

typedef struct {
    IrBlock *data;
    int64_t len;
    int64_t cap;
    int64_t grow_count;
} IrBlockBuf;

typedef struct {
    IrVreg *data;
    int64_t len;
    int64_t cap;
    int64_t grow_count;
} IrVregBuf;

typedef struct {
    IrEdge *data;
    int64_t len;
    int64_t cap;
    int64_t grow_count;
} IrEdgeBuf;

typedef struct {
    IrMirOp *data;
    int64_t len;
    int64_t cap;
    int64_t grow_count;
} IrMirBuf;

typedef struct {
    IrWorkItem *data;
    int64_t len;
    int64_t cap;
    int64_t grow_count;
} IrWorkBuf;

typedef struct {
    IrGvnEntry *slots;
    int64_t len;
    int64_t cap;
    int32_t epoch;
    int64_t rehash_count;
} IrGvnTable;

typedef struct {
    int64_t *data;
    int64_t len;
    int64_t cap;
    int64_t grow_count;
} IrI64Buf;

typedef struct {
    IrTypeBuf types;
    IrInstrBuf instrs;
    IrBlockBuf blocks;
    IrVregBuf vregs;
    IrEdgeBuf edges;
    IrMirBuf mir;
    IrWorkBuf work;
    IrGvnTable gvn;
    IrI64Buf doms;
    IrI64Buf stage_hits;
    IrI64Buf stage_fn_masks;
    IrStats stats;
} IrModule;

static void *ir_xcalloc(size_t n, size_t sz) {
    void *p = calloc(n, sz);
    if (!p) abort();
    return p;
}

static void ir_type_buf_init(IrTypeBuf *buf, int64_t init_cap) {
    buf->data = (IrTypeDesc *)ir_xcalloc((size_t)init_cap, sizeof(IrTypeDesc));
    buf->len = 0;
    buf->cap = init_cap;
    buf->grow_count = 0;
}

static void ir_type_buf_grow(IrTypeBuf *buf) {
    int64_t old_cap = buf->cap;
    int64_t new_cap = (old_cap <= 0) ? 8 : old_cap * 2;
    IrTypeDesc *nd = (IrTypeDesc *)ir_xcalloc((size_t)new_cap, sizeof(IrTypeDesc));
    if (old_cap > 0) memcpy(nd, buf->data, (size_t)old_cap * sizeof(IrTypeDesc));
    free(buf->data);
    buf->data = nd;
    buf->cap = new_cap;
    buf->grow_count += 1;
}

static int64_t ir_type_buf_push(IrTypeBuf *buf, IrTypeDesc td) {
    if (buf->len >= buf->cap) ir_type_buf_grow(buf);
    int64_t idx = buf->len;
    buf->data[idx] = td;
    buf->len = idx + 1;
    return idx;
}

static void ir_instr_buf_init(IrInstrBuf *buf, int64_t init_cap) {
    buf->data = (IrInstr *)ir_xcalloc((size_t)init_cap, sizeof(IrInstr));
    for (int64_t i = 0; i < init_cap; i++) buf->data[i] = ir_make_empty_instr();
    buf->len = 0;
    buf->cap = init_cap;
    buf->grow_count = 0;
}

static void ir_instr_buf_grow(IrInstrBuf *buf) {
    int64_t old_cap = buf->cap;
    int64_t new_cap = (old_cap <= 0) ? 32 : old_cap * 2;
    IrInstr *nd = (IrInstr *)ir_xcalloc((size_t)new_cap, sizeof(IrInstr));
    if (old_cap > 0) memcpy(nd, buf->data, (size_t)old_cap * sizeof(IrInstr));
    for (int64_t i = old_cap; i < new_cap; i++) nd[i] = ir_make_empty_instr();
    free(buf->data);
    buf->data = nd;
    buf->cap = new_cap;
    buf->grow_count += 1;
}

static int64_t ir_instr_buf_push(IrInstrBuf *buf, IrInstr inst) {
    if (buf->len >= buf->cap) ir_instr_buf_grow(buf);
    int64_t idx = buf->len;
    buf->data[idx] = inst;
    buf->len = idx + 1;
    return idx;
}

static void ir_block_buf_init(IrBlockBuf *buf, int64_t init_cap) {
    buf->data = (IrBlock *)ir_xcalloc((size_t)init_cap, sizeof(IrBlock));
    for (int64_t i = 0; i < init_cap; i++) buf->data[i] = ir_make_empty_block();
    buf->len = 0;
    buf->cap = init_cap;
    buf->grow_count = 0;
}

static void ir_block_buf_grow(IrBlockBuf *buf) {
    int64_t old_cap = buf->cap;
    int64_t new_cap = (old_cap <= 0) ? 16 : old_cap * 2;
    IrBlock *nd = (IrBlock *)ir_xcalloc((size_t)new_cap, sizeof(IrBlock));
    if (old_cap > 0) memcpy(nd, buf->data, (size_t)old_cap * sizeof(IrBlock));
    for (int64_t i = old_cap; i < new_cap; i++) nd[i] = ir_make_empty_block();
    free(buf->data);
    buf->data = nd;
    buf->cap = new_cap;
    buf->grow_count += 1;
}

static int64_t ir_block_buf_push(IrBlockBuf *buf, IrBlock blk) {
    if (buf->len >= buf->cap) ir_block_buf_grow(buf);
    int64_t idx = buf->len;
    buf->data[idx] = blk;
    buf->len = idx + 1;
    return idx;
}

static void ir_vreg_buf_init(IrVregBuf *buf, int64_t init_cap) {
    buf->data = (IrVreg *)ir_xcalloc((size_t)init_cap, sizeof(IrVreg));
    for (int64_t i = 0; i < init_cap; i++) buf->data[i] = ir_make_empty_vreg();
    buf->len = 0;
    buf->cap = init_cap;
    buf->grow_count = 0;
}

static void ir_vreg_buf_grow(IrVregBuf *buf) {
    int64_t old_cap = buf->cap;
    int64_t new_cap = (old_cap <= 0) ? 32 : old_cap * 2;
    IrVreg *nd = (IrVreg *)ir_xcalloc((size_t)new_cap, sizeof(IrVreg));
    if (old_cap > 0) memcpy(nd, buf->data, (size_t)old_cap * sizeof(IrVreg));
    for (int64_t i = old_cap; i < new_cap; i++) nd[i] = ir_make_empty_vreg();
    free(buf->data);
    buf->data = nd;
    buf->cap = new_cap;
    buf->grow_count += 1;
}

static int64_t ir_vreg_buf_push(IrVregBuf *buf, IrVreg vr) {
    if (buf->len >= buf->cap) ir_vreg_buf_grow(buf);
    int64_t idx = buf->len;
    buf->data[idx] = vr;
    buf->len = idx + 1;
    return idx;
}

static void ir_edge_buf_init(IrEdgeBuf *buf, int64_t init_cap) {
    buf->data = (IrEdge *)ir_xcalloc((size_t)init_cap, sizeof(IrEdge));
    buf->len = 0;
    buf->cap = init_cap;
    buf->grow_count = 0;
}

static void ir_edge_buf_grow(IrEdgeBuf *buf) {
    int64_t old_cap = buf->cap;
    int64_t new_cap = (old_cap <= 0) ? 32 : old_cap * 2;
    IrEdge *nd = (IrEdge *)ir_xcalloc((size_t)new_cap, sizeof(IrEdge));
    if (old_cap > 0) memcpy(nd, buf->data, (size_t)old_cap * sizeof(IrEdge));
    free(buf->data);
    buf->data = nd;
    buf->cap = new_cap;
    buf->grow_count += 1;
}

static int64_t ir_edge_buf_push(IrEdgeBuf *buf, IrEdge e) {
    if (buf->len >= buf->cap) ir_edge_buf_grow(buf);
    int64_t idx = buf->len;
    buf->data[idx] = e;
    buf->len = idx + 1;
    return idx;
}

static void ir_mir_buf_init(IrMirBuf *buf, int64_t init_cap) {
    buf->data = (IrMirOp *)ir_xcalloc((size_t)init_cap, sizeof(IrMirOp));
    buf->len = 0;
    buf->cap = init_cap;
    buf->grow_count = 0;
}

static void ir_mir_buf_grow(IrMirBuf *buf) {
    int64_t old_cap = buf->cap;
    int64_t new_cap = (old_cap <= 0) ? 32 : old_cap * 2;
    IrMirOp *nd = (IrMirOp *)ir_xcalloc((size_t)new_cap, sizeof(IrMirOp));
    if (old_cap > 0) memcpy(nd, buf->data, (size_t)old_cap * sizeof(IrMirOp));
    free(buf->data);
    buf->data = nd;
    buf->cap = new_cap;
    buf->grow_count += 1;
}

static int64_t ir_mir_buf_push(IrMirBuf *buf, IrMirOp mop) {
    if (buf->len >= buf->cap) ir_mir_buf_grow(buf);
    int64_t idx = buf->len;
    buf->data[idx] = mop;
    buf->len = idx + 1;
    return idx;
}

static void ir_work_buf_init(IrWorkBuf *buf, int64_t init_cap) {
    buf->data = (IrWorkItem *)ir_xcalloc((size_t)init_cap, sizeof(IrWorkItem));
    buf->len = 0;
    buf->cap = init_cap;
    buf->grow_count = 0;
}

static void ir_work_buf_grow(IrWorkBuf *buf) {
    int64_t old_cap = buf->cap;
    int64_t new_cap = (old_cap <= 0) ? 32 : old_cap * 2;
    IrWorkItem *nd = (IrWorkItem *)ir_xcalloc((size_t)new_cap, sizeof(IrWorkItem));
    if (old_cap > 0) memcpy(nd, buf->data, (size_t)old_cap * sizeof(IrWorkItem));
    free(buf->data);
    buf->data = nd;
    buf->cap = new_cap;
    buf->grow_count += 1;
}

static int64_t ir_work_buf_push(IrWorkBuf *buf, IrWorkItem item) {
    if (buf->len >= buf->cap) ir_work_buf_grow(buf);
    int64_t idx = buf->len;
    buf->data[idx] = item;
    buf->len = idx + 1;
    return idx;
}

static void ir_i64_buf_init(IrI64Buf *buf, int64_t init_cap) {
    buf->data = (int64_t *)ir_xcalloc((size_t)init_cap, sizeof(int64_t));
    buf->len = 0;
    buf->cap = init_cap;
    buf->grow_count = 0;
}

static void ir_i64_buf_grow(IrI64Buf *buf) {
    int64_t old_cap = buf->cap;
    int64_t new_cap = (old_cap <= 0) ? 32 : old_cap * 2;
    int64_t *nd = (int64_t *)ir_xcalloc((size_t)new_cap, sizeof(int64_t));
    if (old_cap > 0) memcpy(nd, buf->data, (size_t)old_cap * sizeof(int64_t));
    free(buf->data);
    buf->data = nd;
    buf->cap = new_cap;
    buf->grow_count += 1;
}

static int64_t ir_i64_buf_push(IrI64Buf *buf, int64_t val) {
    if (buf->len >= buf->cap) ir_i64_buf_grow(buf);
    int64_t idx = buf->len;
    buf->data[idx] = val;
    buf->len = idx + 1;
    return idx;
}

static void ir_gvn_table_init(IrGvnTable *tab, int64_t init_cap) {
    tab->slots = (IrGvnEntry *)ir_xcalloc((size_t)init_cap, sizeof(IrGvnEntry));
    for (int64_t i = 0; i < init_cap; i++) tab->slots[i] = ir_make_empty_gvn_entry();
    tab->len = 0;
    tab->cap = init_cap;
    tab->epoch = 1;
    tab->rehash_count = 0;
}

static void ir_gvn_rehash(IrGvnTable *tab) {
    int64_t old_cap = tab->cap;
    int64_t new_cap = old_cap * 2;
    uint64_t new_mask = (uint64_t)(new_cap - 1);
    int32_t cur_epoch = tab->epoch;
    IrGvnEntry *ns = (IrGvnEntry *)ir_xcalloc((size_t)new_cap, sizeof(IrGvnEntry));
    for (int64_t i = 0; i < new_cap; i++) ns[i] = ir_make_empty_gvn_entry();
    for (int64_t k = 0; k < old_cap; k++) {
        IrGvnEntry e = tab->slots[k];
        if (e.epoch == cur_epoch) {
            int64_t pos = (int64_t)(e.key & new_mask);
            for (int64_t step = 0; step < new_cap; step++) {
                if (ns[pos].epoch != cur_epoch) {
                    ns[pos] = e;
                    break;
                }
                pos = (int64_t)(((uint64_t)(pos + 1)) & new_mask);
            }
        }
    }
    free(tab->slots);
    tab->slots = ns;
    tab->cap = new_cap;
    tab->rehash_count += 1;
}

static int32_t ir_gvn_insert(IrGvnTable *tab, uint64_t key, int32_t instr_id) {
    if ((tab->len + 1) * 10 >= tab->cap * 7) ir_gvn_rehash(tab);
    uint64_t mask = (uint64_t)(tab->cap - 1);
    int64_t pos = (int64_t)(key & mask);
    int32_t ep = tab->epoch;
    for (int64_t step = 0; step < tab->cap; step++) {
        IrGvnEntry *ent = &tab->slots[pos];
        if (ent->epoch != ep) {
            ent->key = key;
            ent->instr_id = instr_id;
            ent->epoch = ep;
            ent->hits = 1;
            tab->len += 1;
            return instr_id;
        }
        if (ent->key == key) {
            ent->hits += 1;
            return ent->instr_id;
        }
        pos = (int64_t)(((uint64_t)(pos + 1)) & mask);
    }
    return instr_id;
}

static void ir_gvn_reset_epoch(IrGvnTable *tab) {
    tab->epoch += 1;
    tab->len = 0;
}

static IrModule *ir_module_alloc(void) {
    IrModule *m = (IrModule *)ir_xcalloc(1, sizeof(IrModule));
    ir_type_buf_init(&m->types, 4);
    ir_instr_buf_init(&m->instrs, 32);
    ir_block_buf_init(&m->blocks, 16);
    ir_vreg_buf_init(&m->vregs, 32);
    ir_edge_buf_init(&m->edges, 32);
    ir_mir_buf_init(&m->mir, 32);
    ir_work_buf_init(&m->work, 32);
    ir_gvn_table_init(&m->gvn, 64);
    ir_i64_buf_init(&m->doms, 16);
    ir_i64_buf_init(&m->stage_hits, 32);
    ir_i64_buf_init(&m->stage_fn_masks, 32);
    for (int64_t i = 0; i < IR_STAGE_COUNT; i++) {
        (void)ir_i64_buf_push(&m->stage_hits, 0);
        (void)ir_i64_buf_push(&m->stage_fn_masks, 0);
    }
    m->stats.checksum = IR_HASH_BASIS;
    return m;
}

static void ir_module_free(IrModule *m) {
    free(m->types.data);
    free(m->instrs.data);
    free(m->blocks.data);
    free(m->vregs.data);
    free(m->edges.data);
    free(m->mir.data);
    free(m->work.data);
    free(m->gvn.slots);
    free(m->doms.data);
    free(m->stage_hits.data);
    free(m->stage_fn_masks.data);
    free(m);
}

static void ir_module_reset_for_round(IrModule *m) {
    m->types.len = 0;
    m->instrs.len = 0;
    m->blocks.len = 0;
    m->vregs.len = 0;
    m->edges.len = 0;
    m->mir.len = 0;
    m->work.len = 0;
    m->doms.len = 0;
    ir_gvn_reset_epoch(&m->gvn);
}

static void ir_record_stage_exec(IrModule *m, int64_t stage_id, int64_t fn_mask) {
    m->stage_hits.data[stage_id] += 1;
    m->stage_fn_masks.data[stage_id] |= fn_mask;
    m->stats.stage_calls += 1;
}

#endif
