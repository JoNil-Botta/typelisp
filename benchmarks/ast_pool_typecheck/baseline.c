/* benchmarks/ast_pool_typecheck/baseline.c - clang C11 baseline for ast_pool_typecheck.
 *
 * Equivalent to benchmarks/ast_pool_typecheck/bench.tl. Models a realistic
 * compiler frontend/middle-end over a segmented 40-byte AstExpr / AstType pool
 * with span unwrapping, lexical TypeEnvView (128 B) and ResolvedBinding (64 B)
 * lookups, 48-arm AstExpr and 25-arm AstType recursive dispatchers with fast
 * zero-call leaf arms, and an algebraic/constant-folding rewriter returning
 * 224-byte RewriteOutcome values. Enforces layout, alias-acyclicity, type
 * soundness, loop-control, and post-rewrite subject-reduction invariants and
 * folds all pass outputs into a wrapping 64-bit FNV-1a checksum.
 */
#include <inttypes.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#define AST_HASH_BASIS 0xcbf29ce484222325ULL
#define AST_HASH_PRIME 1099511628211ULL

#define POOL_SEG_SHIFT 10
#define POOL_SEG_SIZE 1024
#define POOL_SEG_MASK 1023
#define POOL_MAX_EXPR_SEGS 64
#define POOL_MAX_TYPE_SEGS 8
#define POOL_EXPR_CAP 65536
#define POOL_TYPE_CAP 8192
#define POOL_BIND_CAP 4096
#define POOL_MAX_FUNCS 256

#define TY_ID_I64 0
#define TY_ID_I32 1
#define TY_ID_I16 2
#define TY_ID_I8 3
#define TY_ID_U64 4
#define TY_ID_U32 5
#define TY_ID_U8 6
#define TY_ID_F64 7
#define TY_ID_F32 8
#define TY_ID_BOOL 9
#define TY_ID_CHAR 10
#define TY_ID_UNIT 11
#define TY_ID_STRING 12
#define TY_ID_NEVER 13

#define TY_ID_SPANNED_I64 14
#define TY_ID_SPANNED_BOOL 15
#define TY_ID_SPANNED_U64 16
#define TY_ID_SPANNED_F64 17
#define TY_ID_SPANNED_UNIT 18
#define TY_ID_ALIAS_I64 19
#define TY_ID_ALIAS_BOOL 20
#define TY_ID_REF_I64 21
#define TY_ID_REF_MUT_I64 22
#define TY_ID_PTR_I64 23
#define TY_ID_BOX_I64 24
#define TY_ID_SLICE_I64 25
#define TY_ID_ARRAY_I64 26
#define TY_ID_TUPLE_I64_BOOL 27
#define TY_ID_TUPLE_I64_I64 28
#define TY_ID_FN_II_I 29
#define TY_ID_FN_IB_I 30
#define TY_ID_STRUCT_PAIR 31
#define TY_ID_STRUCT_NODE 32
#define TY_ID_ENUM_OPT 33
#define TY_ID_SPANNED_STRUCT 34
#define TY_ID_SPANNED_TUPLE 35
#define TY_ID_SPANNED_ARRAY 36
#define TY_ID_SPANNED_FN 37
#define TY_ID_SPANNED_REF 38
#define TY_ID_DOUBLE_SPAN_I64 39

#define TY_CLASS_SINT 0
#define TY_CLASS_UINT 1
#define TY_CLASS_FLOAT 2
#define TY_CLASS_BOOL 3
#define TY_CLASS_CHAR 4
#define TY_CLASS_UNIT 5
#define TY_CLASS_STRING 6
#define TY_CLASS_NEVER 7
#define TY_CLASS_DEREF 8
#define TY_CLASS_INDEX 9
#define TY_CLASS_TUPLE 10
#define TY_CLASS_FN 11
#define TY_CLASS_STRUCT 12
#define TY_CLASS_ENUM 13

#define BIND_KIND_LOCAL 0
#define BIND_KIND_PARAM 1
#define BIND_KIND_GLOBAL 2
#define BIND_KIND_CONST 3
#define BIND_KIND_FN 4

typedef enum {
    TY_SPANNED = 0,
    TY_ALIAS = 1,
    TY_I64 = 2,
    TY_I32 = 3,
    TY_I16 = 4,
    TY_I8 = 5,
    TY_U64 = 6,
    TY_U32 = 7,
    TY_U8 = 8,
    TY_F64 = 9,
    TY_F32 = 10,
    TY_BOOL = 11,
    TY_CHAR = 12,
    TY_UNIT = 13,
    TY_STRING = 14,
    TY_NEVER = 15,
    TY_REF = 16,
    TY_PTR = 17,
    TY_BOX = 18,
    TY_SLICE = 19,
    TY_ARRAY = 20,
    TY_TUPLE2 = 21,
    TY_FN2 = 22,
    TY_STRUCT = 23,
    TY_ENUM = 24
} AstTypeTag;

typedef struct {
    int64_t tag;
    union {
        struct {
            int64_t inner_id;
            int32_t span_lo;
            int32_t span_hi;
            int32_t file_id;
            int32_t flags;
            int64_t cached_norm;
        } spanned;
        struct {
            int64_t alias_id;
            int64_t target_id;
            int64_t arg0_id;
            int64_t flags;
        } alias;
        struct {
            int32_t flags;
            int32_t align_hint;
        } prim;
        struct {
            int64_t inner_id;
            int64_t lifetime_id;
            int32_t is_mut;
            int32_t flags;
        } ref_ty;
        struct {
            int64_t inner_id;
            int32_t is_mut;
            int32_t nullable;
            int64_t flags;
        } ptr_ty;
        struct {
            int64_t inner_id;
            int64_t arena_id;
        } box_ty;
        struct {
            int64_t elem_id;
            int32_t is_mut;
            int32_t flags;
        } slice_ty;
        struct {
            int64_t elem_id;
            int64_t elem_count;
            int64_t elem_stride;
            int64_t flags;
        } array_ty;
        struct {
            int64_t fst_id;
            int64_t snd_id;
            int64_t size_cache;
            int64_t align_cache;
        } tuple2;
        struct {
            int64_t arg0_id;
            int64_t arg1_id;
            int64_t ret_id;
            int64_t abi_flags;
        } fn2;
        struct {
            int64_t struct_id;
            int64_t field0_type;
            int64_t field1_type;
            int64_t repr_flags;
        } struct_ty;
        struct {
            int64_t enum_id;
            int64_t payload_type;
            int64_t variant_count;
            int64_t repr_flags;
        } enum_ty;
    } u;
} AstType;

typedef enum {
    EX_SPANNED = 0,
    EX_LIT_INT = 1,
    EX_LIT_UINT = 2,
    EX_LIT_BOOL = 3,
    EX_LIT_CHAR = 4,
    EX_LIT_FLOAT = 5,
    EX_LIT_UNIT = 6,
    EX_LIT_STRING = 7,
    EX_LIT_NULL = 8,
    EX_LOCAL_VAR = 9,
    EX_PARAM_VAR = 10,
    EX_GLOBAL_VAR = 11,
    EX_CONST_REF = 12,
    EX_ENUM_UNIT_LIT = 13,
    EX_SIZE_OF_TYPE = 14,
    EX_BREAK = 15,
    EX_CONTINUE = 16,
    EX_WILDCARD = 17,
    EX_NEG = 18,
    EX_BIT_NOT = 19,
    EX_LOG_NOT = 20,
    EX_CAST = 21,
    EX_TYPE_ANN = 22,
    EX_BORROW_SHARED = 23,
    EX_BORROW_MUT = 24,
    EX_DEREF = 25,
    EX_BOX_ALLOC = 26,
    EX_FIELD_GET = 27,
    EX_TUPLE_GET = 28,
    EX_RETURN = 29,
    EX_ADD = 30,
    EX_SUB = 31,
    EX_MUL = 32,
    EX_DIV_MOD = 33,
    EX_BIT_OP = 34,
    EX_CMP_OP = 35,
    EX_LOG_AND = 36,
    EX_LOG_OR = 37,
    EX_INDEX_GET = 38,
    EX_ASSIGN = 39,
    EX_LET_BIND = 40,
    EX_IF = 41,
    EX_SEQ2 = 42,
    EX_WHILE = 43,
    EX_CALL_DIRECT = 44,
    EX_CALL_INDIRECT = 45,
    EX_STRUCT_INIT = 46,
    EX_MATCH2 = 47
} AstExprTag;

typedef struct {
    int64_t tag;
    union {
        struct {
            int64_t inner_id;
            int32_t span_lo;
            int32_t span_hi;
            int32_t file_id;
            int32_t flags;
            int64_t aux_type;
        } spanned;
        struct {
            int64_t val;
            int32_t width;
            int32_t is_signed;
        } lit_int;
        struct {
            uint64_t val;
            int32_t width;
            int32_t flags;
        } lit_uint;
        struct {
            int32_t val;
            int32_t flags;
        } lit_bool;
        struct {
            uint32_t codepoint;
            int32_t flags;
        } lit_char;
        struct {
            int64_t bits;
            int32_t is_f64;
            int32_t flags;
        } lit_float;
        struct {
            int32_t tag_hint;
            int32_t flags;
        } lit_unit;
        struct {
            int64_t sym_id;
            int32_t byte_len;
            int32_t flags;
        } lit_string;
        struct {
            int64_t type_id;
            int32_t flags;
        } lit_null;
        struct {
            int32_t slot;
            int32_t scope_depth;
            int64_t sym_id;
            int64_t cached_type;
        } var_ref;
        struct {
            int32_t const_id;
            int32_t kind;
            int64_t value;
            int64_t type_id;
        } const_ref;
        struct {
            int32_t enum_id;
            int32_t variant_idx;
            int64_t type_id;
        } enum_lit;
        struct {
            int64_t type_id;
            int32_t align_mode;
            int32_t flags;
        } size_of;
        struct {
            int32_t loop_depth;
            int32_t flags;
        } ctrl;
        struct {
            int64_t hint_type;
            int32_t flags;
        } wildcard;
        struct {
            int64_t operand;
            int64_t aux;
        } unary2;
        struct {
            int64_t operand;
        } unary1;
        struct {
            int64_t operand;
            int64_t target_type;
            int32_t cast_kind;
            int32_t flags;
        } cast_expr;
        struct {
            int64_t operand;
            int32_t a;
            int32_t b;
        } unary_i32;
        struct {
            int64_t base;
            int32_t field_idx;
            int32_t field_hash;
            int64_t cached_type;
        } field_get;
        struct {
            int64_t lhs;
            int64_t rhs;
            int32_t mode;
            int32_t flags;
        } binary;
        struct {
            int64_t lhs;
            int64_t rhs;
        } binary_plain;
        struct {
            int64_t a;
            int64_t b;
            int64_t c;
            int64_t d;
        } quad;
    } u;
} AstExpr;

typedef struct {
    int64_t sym_id;
    int64_t type_id;
    int64_t def_expr_id;
    int64_t const_val;
    int32_t scope_depth;
    int32_t slot_idx;
    int32_t binding_kind;
    int32_t mut_flags;
    int64_t use_count;
    uint64_t hash_tag;
} ResolvedBinding;

typedef struct {
    int64_t scope_depth;
    int64_t loop_depth;
    int64_t expected_ret_type;
    int64_t parent_frame_idx;
    int64_t binding_base;
    int64_t binding_count;
    uint64_t flags;
    uint64_t env_hash;
    int64_t fast_syms[4];
    int64_t fast_types[4];
} TypeEnvView;

typedef struct {
    int64_t new_expr_id;
    int64_t orig_expr_id;
    int64_t result_type_id;
    int64_t const_value;
    int32_t changed;
    int32_t is_const;
    int32_t is_pure;
    int32_t cost_delta;
    int64_t nodes_visited;
    int64_t nodes_allocated;
    int64_t folds_applied;
    int64_t spans_stripped;
    int64_t branch_prunes;
    int64_t identity_elims;
    int64_t cse_hits;
    uint64_t checksum;
    ResolvedBinding inferred_binding;
    int64_t trace_words[6];
} RewriteOutcome;

typedef struct {
    int64_t expr_count;
    int64_t expr_cap;
    int64_t expr_seg_count;
    int64_t type_count;
    int64_t type_cap;
    int64_t type_seg_count;
    int64_t binding_count;
    int64_t binding_cap;
    int64_t fn_count;
    uint64_t rng;
    uint64_t checksum;
    int64_t total_typechecks;
    int64_t total_rewrites;
    int64_t total_folds;
    int64_t total_spans_stripped;
    int64_t total_branch_prunes;
    int64_t total_identity_elims;
    int64_t round;
    int64_t fn_roots[POOL_MAX_FUNCS];
    int64_t fn_ret_types[POOL_MAX_FUNCS];
    int64_t fn_p0_types[POOL_MAX_FUNCS];
    int64_t fn_p1_types[POOL_MAX_FUNCS];
} PoolState;

_Static_assert(sizeof(AstExpr) == 40, "AstExpr must be 40 bytes");
_Static_assert(_Alignof(AstExpr) == 8, "AstExpr must be 8-byte aligned");
_Static_assert(sizeof(AstType) == 40, "AstType must be 40 bytes");
_Static_assert(_Alignof(AstType) == 8, "AstType must be 8-byte aligned");
_Static_assert(sizeof(ResolvedBinding) == 64, "ResolvedBinding must be 64 bytes");
_Static_assert(_Alignof(ResolvedBinding) == 8, "ResolvedBinding must be 8-byte aligned");
_Static_assert(sizeof(TypeEnvView) == 128, "TypeEnvView must be 128 bytes");
_Static_assert(_Alignof(TypeEnvView) == 8, "TypeEnvView must be 8-byte aligned");
_Static_assert(sizeof(RewriteOutcome) == 224, "RewriteOutcome must be 224 bytes");
_Static_assert(_Alignof(RewriteOutcome) == 8, "RewriteOutcome must be 8-byte aligned");
_Static_assert(offsetof(RewriteOutcome, inferred_binding) == 112,
               "RewriteOutcome.inferred_binding offset must be 112");
_Static_assert(offsetof(RewriteOutcome, trace_words) == 176,
               "RewriteOutcome.trace_words offset must be 176");

static void ast_fail(const char *msg) {
    fprintf(stderr, "%s\n", msg);
    abort();
}

static uint64_t ast_mix(uint64_t h, uint64_t v) {
    return (h ^ v) * AST_HASH_PRIME;
}

static uint64_t ast_next_rng(uint64_t state) {
    return state * 6364136223846793005ULL + 1442695040888963407ULL;
}

static int64_t ast_wrap_add(int64_t a, int64_t b) {
    return (int64_t)((uint64_t)a + (uint64_t)b);
}

static int64_t ast_wrap_sub(int64_t a, int64_t b) {
    return (int64_t)((uint64_t)a - (uint64_t)b);
}

static int64_t ast_wrap_mul(int64_t a, int64_t b) {
    return (int64_t)((uint64_t)a * (uint64_t)b);
}

static int64_t ast_wrap_neg(int64_t a) {
    return (int64_t)(0ULL - (uint64_t)a);
}

static uint64_t ast_pool_mix_key(const int64_t *seg_bases, int64_t id, int64_t tag, uint64_t salt) {
    int64_t seg_idx = id >> POOL_SEG_SHIFT;
    int64_t slot = id & POOL_SEG_MASK;
    int64_t base = seg_bases[seg_idx];
    uint64_t phys = (uint64_t)(base + slot);
    uint64_t k0 = salt ^ (phys + ((uint64_t)tag << 32));
    uint64_t k1 = (k0 ^ (k0 >> 17)) * AST_HASH_PRIME;
    uint64_t k2 = k1 ^ (uint64_t)(seg_idx * 131 + slot);
    return k2 * AST_HASH_PRIME;
}

static AstExpr ast_expr_pool_get(AstExpr *const *seg_ptrs, int64_t id) {
    int64_t seg_idx = id >> POOL_SEG_SHIFT;
    int64_t slot = id & POOL_SEG_MASK;
    AstExpr *seg = seg_ptrs[seg_idx];
    return seg[slot];
}

static AstType ast_type_pool_get(AstType *const *seg_ptrs, int64_t id) {
    int64_t seg_idx = id >> POOL_SEG_SHIFT;
    int64_t slot = id & POOL_SEG_MASK;
    AstType *seg = seg_ptrs[seg_idx];
    return seg[slot];
}

static AstExpr ast_expr_unspan(AstExpr *const *seg_ptrs, AstExpr expr) {
    AstExpr cur = expr;
    for (int64_t hops = 0; hops < 16; hops++) {
        if (cur.tag == EX_SPANNED) {
            cur = ast_expr_pool_get(seg_ptrs, cur.u.spanned.inner_id);
        } else {
            return cur;
        }
    }
    ast_fail("ast_pool_typecheck: cyclic expr span");
    return cur;
}

static AstType ast_type_unspan(AstType *const *seg_ptrs, AstType ty) {
    AstType cur = ty;
    for (int64_t hops = 0; hops < 16; hops++) {
        if (cur.tag == TY_SPANNED) {
            cur = ast_type_pool_get(seg_ptrs, cur.u.spanned.inner_id);
        } else {
            return cur;
        }
    }
    ast_fail("ast_pool_typecheck: cyclic type span");
    return cur;
}

static int64_t ast_expr_pool_push(PoolState *pool, int64_t *seg_bases, AstExpr **seg_ptrs,
                                  AstExpr *nodes, AstExpr expr) {
    int64_t id = pool->expr_count;
    if (id >= pool->expr_cap) {
        ast_fail("ast_pool_typecheck: expr pool overflow");
    }
    int64_t seg_idx = id >> POOL_SEG_SHIFT;
    int64_t slot = id & POOL_SEG_MASK;
    if (slot == 0) {
        int64_t phys_seg = seg_idx ^ (pool->round & 1);
        int64_t phys_off = phys_seg << POOL_SEG_SHIFT;
        seg_bases[seg_idx] = phys_off;
        seg_ptrs[seg_idx] = nodes + phys_off;
        pool->expr_seg_count = seg_idx + 1;
    }
    seg_ptrs[seg_idx][slot] = expr;
    pool->expr_count = id + 1;
    return id;
}

static int64_t ast_type_pool_push(PoolState *pool, int64_t *seg_bases, AstType **seg_ptrs,
                                  AstType *nodes, AstType ty) {
    int64_t id = pool->type_count;
    if (id >= pool->type_cap) {
        ast_fail("ast_pool_typecheck: type pool overflow");
    }
    int64_t seg_idx = id >> POOL_SEG_SHIFT;
    int64_t slot = id & POOL_SEG_MASK;
    if (slot == 0) {
        int64_t phys_seg = seg_idx ^ (pool->round & 1);
        int64_t phys_off = phys_seg << POOL_SEG_SHIFT;
        seg_bases[seg_idx] = phys_off;
        seg_ptrs[seg_idx] = nodes + phys_off;
        pool->type_seg_count = seg_idx + 1;
    }
    seg_ptrs[seg_idx][slot] = ty;
    pool->type_count = id + 1;
    return id;
}

static int64_t ast_bind_push(PoolState *pool, ResolvedBinding *bindings, ResolvedBinding b) {
    int64_t idx = pool->binding_count;
    if (idx >= pool->binding_cap) {
        ast_fail("ast_pool_typecheck: binding table overflow");
    }
    bindings[idx] = b;
    pool->binding_count = idx + 1;
    return idx;
}

static ResolvedBinding ast_make_empty_binding(void) {
    ResolvedBinding b;
    b.sym_id = -1;
    b.type_id = TY_ID_I64;
    b.def_expr_id = -1;
    b.const_val = 0;
    b.scope_depth = 0;
    b.slot_idx = 0;
    b.binding_kind = BIND_KIND_LOCAL;
    b.mut_flags = 0;
    b.use_count = 0;
    b.hash_tag = 0ULL;
    return b;
}

static TypeEnvView ast_env_make_fn(int64_t ret_type, int64_t p0_sym, int64_t p0_type,
                                   int64_t p1_sym, int64_t p1_type,
                                   int64_t base_bindings, int64_t fn_idx) {
    TypeEnvView env;
    env.scope_depth = 1;
    env.loop_depth = 0;
    env.expected_ret_type = ret_type;
    env.parent_frame_idx = fn_idx;
    env.binding_base = 0;
    env.binding_count = base_bindings;
    env.flags = 1ULL;
    uint64_t h0 = ast_mix(AST_HASH_BASIS, (uint64_t)fn_idx);
    env.env_hash = ast_mix(h0, (uint64_t)ret_type);
    env.fast_syms[0] = p0_sym;
    env.fast_syms[1] = p1_sym;
    env.fast_syms[2] = -1;
    env.fast_syms[3] = -1;
    env.fast_types[0] = p0_type;
    env.fast_types[1] = p1_type;
    env.fast_types[2] = TY_ID_UNIT;
    env.fast_types[3] = TY_ID_UNIT;
    return env;
}

static TypeEnvView ast_env_push_local(TypeEnvView env, int64_t sym_id,
                                      int64_t type_id, int64_t new_bind_count) {
    TypeEnvView out;
    out.scope_depth = env.scope_depth + 1;
    out.loop_depth = env.loop_depth;
    out.expected_ret_type = env.expected_ret_type;
    out.parent_frame_idx = env.parent_frame_idx;
    out.binding_base = env.binding_base;
    out.binding_count = new_bind_count;
    out.flags = env.flags | 2ULL;
    uint64_t h0 = ast_mix(env.env_hash, (uint64_t)sym_id);
    out.env_hash = ast_mix(h0, (uint64_t)type_id);
    out.fast_syms[0] = sym_id;
    out.fast_syms[1] = env.fast_syms[0];
    out.fast_syms[2] = env.fast_syms[1];
    out.fast_syms[3] = env.fast_syms[2];
    out.fast_types[0] = type_id;
    out.fast_types[1] = env.fast_types[0];
    out.fast_types[2] = env.fast_types[1];
    out.fast_types[3] = env.fast_types[2];
    return out;
}

static TypeEnvView ast_env_enter_loop(TypeEnvView env) {
    TypeEnvView out = env;
    out.scope_depth = env.scope_depth + 1;
    out.loop_depth = env.loop_depth + 1;
    out.flags = env.flags | 4ULL;
    out.env_hash = ast_mix(env.env_hash, (uint64_t)(env.loop_depth + 97));
    return out;
}

static ResolvedBinding ast_env_lookup_binding(const ResolvedBinding *bindings,
                                              TypeEnvView env,
                                              int64_t sym_id,
                                              int64_t fallback_type) {
    for (int64_t i = 0; i < 4; i++) {
        if (env.fast_syms[i] == sym_id) {
            int64_t ft = env.fast_types[i];
            uint64_t ht = ast_mix(env.env_hash, (uint64_t)(sym_id * 17 + ft));
            ResolvedBinding b;
            b.sym_id = sym_id;
            b.type_id = ft;
            b.def_expr_id = -1;
            b.const_val = 0;
            b.scope_depth = (int32_t)env.scope_depth;
            b.slot_idx = (int32_t)i;
            b.binding_kind = BIND_KIND_LOCAL;
            b.mut_flags = 1;
            b.use_count = 1;
            b.hash_tag = ht;
            return b;
        }
    }
    for (int64_t idx = env.binding_count - 1; idx >= 0; idx--) {
        ResolvedBinding cand = bindings[idx];
        if (cand.sym_id == sym_id) {
            return cand;
        }
    }
    ResolvedBinding fb;
    fb.sym_id = sym_id;
    fb.type_id = fallback_type;
    fb.def_expr_id = -1;
    fb.const_val = 0;
    fb.scope_depth = 0;
    fb.slot_idx = -1;
    fb.binding_kind = BIND_KIND_GLOBAL;
    fb.mut_flags = 0;
    fb.use_count = 0;
    fb.hash_tag = ast_mix(env.env_hash, (uint64_t)sym_id);
    return fb;
}

static int64_t ast_type_resolve_id(AstType *const *type_seg_ptrs, int64_t type_id) {
    int64_t cur = type_id;
    for (int64_t hops = 0; hops < 16; hops++) {
        AstType node = ast_type_pool_get(type_seg_ptrs, cur);
        if (node.tag == TY_SPANNED) {
            cur = node.u.spanned.inner_id;
        } else if (node.tag == TY_ALIAS) {
            cur = node.u.alias.target_id;
        } else {
            return cur;
        }
    }
    ast_fail("ast_pool_typecheck: cyclic type alias/span");
    return cur;
}

static int64_t ast_pack_layout(int64_t size, int64_t align, int64_t cls) {
    return (size << 16) | (align << 8) | cls;
}

static int64_t ast_layout_size(int64_t packed) {
    return packed >> 16;
}

static int64_t ast_layout_align(int64_t packed) {
    return (packed >> 8) & 255;
}

static int64_t ast_layout_class(int64_t packed) {
    return packed & 255;
}

/* 25-arm AstType dispatcher: 14 primitive leaf arms execute zero calls */
static int64_t ast_type_layout_node(AstType *const *type_seg_ptrs, const AstType *ty) {
    switch (ty->tag) {
    case TY_I64: return (8LL << 16) | (8LL << 8) | TY_CLASS_SINT;
    case TY_I32: return (4LL << 16) | (4LL << 8) | TY_CLASS_SINT;
    case TY_I16: return (2LL << 16) | (2LL << 8) | TY_CLASS_SINT;
    case TY_I8: return (1LL << 16) | (1LL << 8) | TY_CLASS_SINT;
    case TY_U64: return (8LL << 16) | (8LL << 8) | TY_CLASS_UINT;
    case TY_U32: return (4LL << 16) | (4LL << 8) | TY_CLASS_UINT;
    case TY_U8: return (1LL << 16) | (1LL << 8) | TY_CLASS_UINT;
    case TY_F64: return (8LL << 16) | (8LL << 8) | TY_CLASS_FLOAT;
    case TY_F32: return (4LL << 16) | (4LL << 8) | TY_CLASS_FLOAT;
    case TY_BOOL: return (1LL << 16) | (1LL << 8) | TY_CLASS_BOOL;
    case TY_CHAR: return (4LL << 16) | (4LL << 8) | TY_CLASS_CHAR;
    case TY_UNIT: return (0LL << 16) | (1LL << 8) | TY_CLASS_UNIT;
    case TY_STRING: return (16LL << 16) | (8LL << 8) | TY_CLASS_STRING;
    case TY_NEVER: return (0LL << 16) | (1LL << 8) | TY_CLASS_NEVER;
    case TY_SPANNED: {
        AstType raw = ast_type_pool_get(type_seg_ptrs, ty->u.spanned.inner_id);
        AstType un = ast_type_unspan(type_seg_ptrs, raw);
        return ast_type_layout_node(type_seg_ptrs, &un);
    }
    case TY_ALIAS: {
        AstType raw = ast_type_pool_get(type_seg_ptrs, ty->u.alias.target_id);
        AstType un = ast_type_unspan(type_seg_ptrs, raw);
        return ast_type_layout_node(type_seg_ptrs, &un);
    }
    case TY_REF: {
        AstType raw = ast_type_pool_get(type_seg_ptrs, ty->u.ref_ty.inner_id);
        AstType un = ast_type_unspan(type_seg_ptrs, raw);
        int64_t inner_l = ast_type_layout_node(type_seg_ptrs, &un);
        return (ast_layout_align(inner_l) < 1) ? ast_pack_layout(8, 8, TY_CLASS_DEREF)
                                               : ast_pack_layout(8, 8, TY_CLASS_DEREF);
    }
    case TY_PTR: {
        AstType raw = ast_type_pool_get(type_seg_ptrs, ty->u.ptr_ty.inner_id);
        AstType un = ast_type_unspan(type_seg_ptrs, raw);
        (void)ast_type_layout_node(type_seg_ptrs, &un);
        return ast_pack_layout(8, 8, TY_CLASS_DEREF);
    }
    case TY_BOX: {
        AstType raw = ast_type_pool_get(type_seg_ptrs, ty->u.box_ty.inner_id);
        AstType un = ast_type_unspan(type_seg_ptrs, raw);
        (void)ast_type_layout_node(type_seg_ptrs, &un);
        return ast_pack_layout(8, 8, TY_CLASS_DEREF);
    }
    case TY_SLICE: {
        AstType raw = ast_type_pool_get(type_seg_ptrs, ty->u.slice_ty.elem_id);
        AstType un = ast_type_unspan(type_seg_ptrs, raw);
        (void)ast_type_layout_node(type_seg_ptrs, &un);
        return ast_pack_layout(16, 8, TY_CLASS_INDEX);
    }
    case TY_ARRAY: {
        AstType raw = ast_type_pool_get(type_seg_ptrs, ty->u.array_ty.elem_id);
        AstType un = ast_type_unspan(type_seg_ptrs, raw);
        int64_t el = ast_type_layout_node(type_seg_ptrs, &un);
        int64_t es = ast_layout_size(el);
        int64_t ea = ast_layout_align(el);
        return ast_pack_layout(es * ty->u.array_ty.elem_count, ea, TY_CLASS_INDEX);
    }
    case TY_TUPLE2: {
        AstType r0 = ast_type_pool_get(type_seg_ptrs, ty->u.tuple2.fst_id);
        AstType u0 = ast_type_unspan(type_seg_ptrs, r0);
        int64_t l0 = ast_type_layout_node(type_seg_ptrs, &u0);
        AstType r1 = ast_type_pool_get(type_seg_ptrs, ty->u.tuple2.snd_id);
        AstType u1 = ast_type_unspan(type_seg_ptrs, r1);
        int64_t l1 = ast_type_layout_node(type_seg_ptrs, &u1);
        int64_t a0 = ast_layout_align(l0);
        int64_t a1 = ast_layout_align(l1);
        int64_t ma = a0 > a1 ? a0 : a1;
        int64_t s0 = ast_layout_size(l0);
        int64_t off1 = (s0 + (a1 - 1)) & ~(a1 - 1);
        int64_t raw_sz = off1 + ast_layout_size(l1);
        int64_t tot = (raw_sz + (ma - 1)) & ~(ma - 1);
        return ast_pack_layout(tot, ma, TY_CLASS_TUPLE);
    }
    case TY_FN2: {
        AstType r0 = ast_type_pool_get(type_seg_ptrs, ty->u.fn2.arg0_id);
        AstType u0 = ast_type_unspan(type_seg_ptrs, r0);
        (void)ast_type_layout_node(type_seg_ptrs, &u0);
        AstType r1 = ast_type_pool_get(type_seg_ptrs, ty->u.fn2.arg1_id);
        AstType u1 = ast_type_unspan(type_seg_ptrs, r1);
        (void)ast_type_layout_node(type_seg_ptrs, &u1);
        AstType rr = ast_type_pool_get(type_seg_ptrs, ty->u.fn2.ret_id);
        AstType ur = ast_type_unspan(type_seg_ptrs, rr);
        (void)ast_type_layout_node(type_seg_ptrs, &ur);
        return ast_pack_layout(8, 8, TY_CLASS_FN);
    }
    case TY_STRUCT: {
        AstType r0 = ast_type_pool_get(type_seg_ptrs, ty->u.struct_ty.field0_type);
        AstType u0 = ast_type_unspan(type_seg_ptrs, r0);
        int64_t l0 = ast_type_layout_node(type_seg_ptrs, &u0);
        AstType r1 = ast_type_pool_get(type_seg_ptrs, ty->u.struct_ty.field1_type);
        AstType u1 = ast_type_unspan(type_seg_ptrs, r1);
        int64_t l1 = ast_type_layout_node(type_seg_ptrs, &u1);
        int64_t a0 = ast_layout_align(l0);
        int64_t a1 = ast_layout_align(l1);
        int64_t ma = a0 > a1 ? a0 : a1;
        int64_t s0 = ast_layout_size(l0);
        int64_t off1 = (s0 + (a1 - 1)) & ~(a1 - 1);
        int64_t raw_sz = off1 + ast_layout_size(l1);
        int64_t tot = (raw_sz + (ma - 1)) & ~(ma - 1);
        return ast_pack_layout(tot, ma, TY_CLASS_STRUCT);
    }
    case TY_ENUM: {
        AstType rp = ast_type_pool_get(type_seg_ptrs, ty->u.enum_ty.payload_type);
        AstType up = ast_type_unspan(type_seg_ptrs, rp);
        int64_t lp = ast_type_layout_node(type_seg_ptrs, &up);
        int64_t ps = ast_layout_size(lp);
        int64_t tot = ((8 + ps) + 7) & ~7LL;
        return ast_pack_layout(tot, 8, TY_CLASS_ENUM);
    }
    default:
        ast_fail("ast_pool_typecheck: invalid AstType tag");
        return 0;
    }
}

static int64_t ast_type_layout_id(AstType *const *type_seg_ptrs, int64_t type_id) {
    AstType raw = ast_type_pool_get(type_seg_ptrs, type_id);
    AstType un = raw.tag == TY_SPANNED ? ast_type_unspan(type_seg_ptrs, raw) : raw;
    return ast_type_layout_node(type_seg_ptrs, &un);
}

static int64_t ast_type_deref_elem(AstType *const *type_seg_ptrs, int64_t type_id) {
    int64_t res = ast_type_resolve_id(type_seg_ptrs, type_id);
    AstType node = ast_type_pool_get(type_seg_ptrs, res);
    if (node.tag == TY_REF) return ast_type_resolve_id(type_seg_ptrs, node.u.ref_ty.inner_id);
    if (node.tag == TY_PTR) return ast_type_resolve_id(type_seg_ptrs, node.u.ptr_ty.inner_id);
    if (node.tag == TY_BOX) return ast_type_resolve_id(type_seg_ptrs, node.u.box_ty.inner_id);
    ast_fail("ast_pool_typecheck: deref of non-pointer type");
    return TY_ID_NEVER;
}

static int64_t ast_type_index_elem(AstType *const *type_seg_ptrs, int64_t type_id) {
    int64_t res = ast_type_resolve_id(type_seg_ptrs, type_id);
    AstType node = ast_type_pool_get(type_seg_ptrs, res);
    if (node.tag == TY_ARRAY) return ast_type_resolve_id(type_seg_ptrs, node.u.array_ty.elem_id);
    if (node.tag == TY_SLICE) return ast_type_resolve_id(type_seg_ptrs, node.u.slice_ty.elem_id);
    ast_fail("ast_pool_typecheck: index of non-array/slice type");
    return TY_ID_NEVER;
}

static int64_t ast_type_field_type(AstType *const *type_seg_ptrs, int64_t type_id,
                                   int32_t field_idx) {
    int64_t res = ast_type_resolve_id(type_seg_ptrs, type_id);
    AstType node = ast_type_pool_get(type_seg_ptrs, res);
    if (node.tag == TY_STRUCT) {
        return ast_type_resolve_id(type_seg_ptrs,
                                   field_idx == 0 ? node.u.struct_ty.field0_type
                                                  : node.u.struct_ty.field1_type);
    }
    ast_fail("ast_pool_typecheck: field-get on non-struct type");
    return TY_ID_NEVER;
}

static int64_t ast_type_tuple_elem(AstType *const *type_seg_ptrs, int64_t type_id,
                                   int32_t elem_idx) {
    int64_t res = ast_type_resolve_id(type_seg_ptrs, type_id);
    AstType node = ast_type_pool_get(type_seg_ptrs, res);
    if (node.tag == TY_TUPLE2) {
        return ast_type_resolve_id(type_seg_ptrs,
                                   elem_idx == 0 ? node.u.tuple2.fst_id
                                                 : node.u.tuple2.snd_id);
    }
    ast_fail("ast_pool_typecheck: tuple-get on non-tuple type");
    return TY_ID_NEVER;
}

static int64_t ast_type_fn_part(AstType *const *type_seg_ptrs, int64_t type_id,
                                int32_t which) {
    int64_t res = ast_type_resolve_id(type_seg_ptrs, type_id);
    AstType node = ast_type_pool_get(type_seg_ptrs, res);
    if (node.tag == TY_FN2) {
        if (which == 0) return ast_type_resolve_id(type_seg_ptrs, node.u.fn2.arg0_id);
        if (which == 1) return ast_type_resolve_id(type_seg_ptrs, node.u.fn2.arg1_id);
        return ast_type_resolve_id(type_seg_ptrs, node.u.fn2.ret_id);
    }
    ast_fail("ast_pool_typecheck: call on non-fn type");
    return TY_ID_NEVER;
}

static bool ast_type_compatible(AstType *const *type_seg_ptrs, int64_t a_id, int64_t b_id) {
    int64_t ra = ast_type_resolve_id(type_seg_ptrs, a_id);
    int64_t rb = ast_type_resolve_id(type_seg_ptrs, b_id);
    if (ra == rb || ra == TY_ID_NEVER || rb == TY_ID_NEVER) {
        return true;
    }
    return ast_type_layout_id(type_seg_ptrs, ra) == ast_type_layout_id(type_seg_ptrs, rb);
}

static int64_t ast_binding_check_type(AstType *const *type_seg_ptrs, ResolvedBinding b,
                                      int64_t cached_type) {
    if (!ast_type_compatible(type_seg_ptrs, b.type_id, cached_type)) {
        ast_fail("ast_pool_typecheck: variable binding type mismatch");
    }
    return ast_type_resolve_id(type_seg_ptrs, b.type_id);
}

static int64_t ast_effect_pack(int64_t pure, int64_t ctrl, int64_t cost, int64_t mix) {
    int64_t c = cost > 65535 ? 65535 : cost;
    return (pure & 1) | ((ctrl & 1) << 1) | (c << 8) | ((mix & 1048575) << 28);
}

static int64_t ast_effect_combine(int64_t a, int64_t b, int64_t extra_cost, int64_t tag) {
    int64_t pure = (a & b) & 1;
    int64_t ctrl = ((a | b) >> 1) & 1;
    int64_t ca = (a >> 8) & 65535;
    int64_t cb = (b >> 8) & 65535;
    int64_t ma = (a >> 28) & 1048575;
    int64_t mb = (b >> 28) & 1048575;
    int64_t m = (((ma * 3) + mb) ^ tag) & 1048575;
    return ast_effect_pack(pure, ctrl, ca + cb + extra_cost, m);
}

/* 48-arm AstExpr purity/effect/cost walker: all 17 leaf arms execute zero calls */
static int64_t ast_expr_effect_node(AstExpr *const *expr_seg_ptrs, const AstExpr *expr) {
    switch (expr->tag) {
    case EX_LIT_INT:
        return 1LL | (1LL << 8) | (((expr->u.lit_int.val & 1048575LL) ^ 11LL) << 28);
    case EX_LIT_UINT:
        return 1LL | (1LL << 8) | ((((int64_t)(expr->u.lit_uint.val & 1048575ULL)) ^ 13LL) << 28);
    case EX_LIT_BOOL:
        return 1LL | (1LL << 8) | ((int64_t)((expr->u.lit_bool.val & 1) + 17) << 28);
    case EX_LIT_CHAR:
        return 1LL | (1LL << 8) | ((int64_t)(expr->u.lit_char.codepoint & 1048575U) << 28);
    case EX_LIT_FLOAT:
        return 1LL | (1LL << 8) | ((expr->u.lit_float.bits & 1048575LL) << 28);
    case EX_LIT_UNIT:
        return 1LL | (1LL << 8) | ((int64_t)((expr->u.lit_unit.tag_hint & 255) + 23) << 28);
    case EX_LIT_STRING:
        return 1LL | (1LL << 8) |
               ((((expr->u.lit_string.sym_id & 65535LL) +
                  (int64_t)(expr->u.lit_string.byte_len & 65535)) &
                 1048575LL) << 28);
    case EX_LIT_NULL:
        return 1LL | (1LL << 8) | ((((expr->u.lit_null.type_id & 65535LL) + 29LL) & 1048575LL) << 28);
    case EX_LOCAL_VAR:
        return 1LL | (2LL << 8) |
               ((((expr->u.var_ref.sym_id & 65535LL) + (int64_t)(expr->u.var_ref.slot & 65535)) &
                 1048575LL) << 28);
    case EX_PARAM_VAR:
        return 1LL | (2LL << 8) |
               ((((expr->u.var_ref.sym_id & 65535LL) + (int64_t)(expr->u.var_ref.slot & 65535)) &
                 1048575LL) << 28);
    case EX_GLOBAL_VAR:
        return 1LL | (3LL << 8) |
               ((((expr->u.var_ref.sym_id & 65535LL) + (int64_t)(expr->u.var_ref.slot & 65535)) &
                 1048575LL) << 28);
    case EX_CONST_REF:
        return 1LL | (1LL << 8) |
               ((((expr->u.const_ref.value & 65535LL) +
                  (int64_t)(expr->u.const_ref.const_id & 65535)) &
                 1048575LL) << 28);
    case EX_ENUM_UNIT_LIT:
        return 1LL | (1LL << 8) |
               (((int64_t)((expr->u.enum_lit.enum_id & 255) * 31 +
                           (expr->u.enum_lit.variant_idx & 255)) &
                 1048575LL) << 28);
    case EX_SIZE_OF_TYPE:
        return 1LL | (1LL << 8) | ((((expr->u.size_of.type_id & 65535LL) + 37LL) & 1048575LL) << 28);
    case EX_BREAK:
        return 2LL | (2LL << 8) | ((int64_t)((expr->u.ctrl.loop_depth & 255) + 41) << 28);
    case EX_CONTINUE:
        return 2LL | (2LL << 8) | ((int64_t)((expr->u.ctrl.loop_depth & 255) + 43) << 28);
    case EX_WILDCARD:
        return 1LL | (1LL << 8) |
               ((((expr->u.wildcard.hint_type & 65535LL) + 47LL) & 1048575LL) << 28);
    case EX_SPANNED: {
        AstExpr raw = ast_expr_pool_get(expr_seg_ptrs, expr->u.spanned.inner_id);
        AstExpr un = ast_expr_unspan(expr_seg_ptrs, raw);
        return ast_expr_effect_node(expr_seg_ptrs, &un);
    }
    case EX_NEG: {
        AstExpr raw = ast_expr_pool_get(expr_seg_ptrs, expr->u.unary2.operand);
        AstExpr un = ast_expr_unspan(expr_seg_ptrs, raw);
        int64_t e = ast_expr_effect_node(expr_seg_ptrs, &un);
        return ast_effect_combine(e, 1, 2, 18);
    }
    case EX_BIT_NOT: {
        AstExpr raw = ast_expr_pool_get(expr_seg_ptrs, expr->u.unary2.operand);
        AstExpr un = ast_expr_unspan(expr_seg_ptrs, raw);
        int64_t e = ast_expr_effect_node(expr_seg_ptrs, &un);
        return ast_effect_combine(e, 1, 2, 19);
    }
    case EX_LOG_NOT: {
        AstExpr raw = ast_expr_pool_get(expr_seg_ptrs, expr->u.unary1.operand);
        AstExpr un = ast_expr_unspan(expr_seg_ptrs, raw);
        int64_t e = ast_expr_effect_node(expr_seg_ptrs, &un);
        return ast_effect_combine(e, 1, 2, 20);
    }
    case EX_CAST: {
        AstExpr raw = ast_expr_pool_get(expr_seg_ptrs, expr->u.cast_expr.operand);
        AstExpr un = ast_expr_unspan(expr_seg_ptrs, raw);
        int64_t e = ast_expr_effect_node(expr_seg_ptrs, &un);
        return ast_effect_combine(e, 1, 2, 21);
    }
    case EX_TYPE_ANN: {
        AstExpr raw = ast_expr_pool_get(expr_seg_ptrs, expr->u.unary2.operand);
        AstExpr un = ast_expr_unspan(expr_seg_ptrs, raw);
        int64_t e = ast_expr_effect_node(expr_seg_ptrs, &un);
        return ast_effect_combine(e, 1, 1, 22);
    }
    case EX_BORROW_SHARED: {
        AstExpr raw = ast_expr_pool_get(expr_seg_ptrs, expr->u.unary2.operand);
        AstExpr un = ast_expr_unspan(expr_seg_ptrs, raw);
        int64_t e = ast_expr_effect_node(expr_seg_ptrs, &un);
        return ast_effect_combine(e, 1, 2, 23);
    }
    case EX_BORROW_MUT: {
        AstExpr raw = ast_expr_pool_get(expr_seg_ptrs, expr->u.unary2.operand);
        AstExpr un = ast_expr_unspan(expr_seg_ptrs, raw);
        int64_t e = ast_expr_effect_node(expr_seg_ptrs, &un);
        return ast_effect_combine(e, 1, 2, 24);
    }
    case EX_DEREF: {
        AstExpr raw = ast_expr_pool_get(expr_seg_ptrs, expr->u.unary_i32.operand);
        AstExpr un = ast_expr_unspan(expr_seg_ptrs, raw);
        int64_t e = ast_expr_effect_node(expr_seg_ptrs, &un);
        return ast_effect_combine(e, 1, 3, 25);
    }
    case EX_BOX_ALLOC: {
        AstExpr raw = ast_expr_pool_get(expr_seg_ptrs, expr->u.unary_i32.operand);
        AstExpr un = ast_expr_unspan(expr_seg_ptrs, raw);
        int64_t e = ast_expr_effect_node(expr_seg_ptrs, &un);
        return ast_effect_combine(e, 1, 4, 26);
    }
    case EX_FIELD_GET: {
        AstExpr raw = ast_expr_pool_get(expr_seg_ptrs, expr->u.field_get.base);
        AstExpr un = ast_expr_unspan(expr_seg_ptrs, raw);
        int64_t e = ast_expr_effect_node(expr_seg_ptrs, &un);
        return ast_effect_combine(e, 1, 2, 27);
    }
    case EX_TUPLE_GET: {
        AstExpr raw = ast_expr_pool_get(expr_seg_ptrs, expr->u.unary_i32.operand);
        AstExpr un = ast_expr_unspan(expr_seg_ptrs, raw);
        int64_t e = ast_expr_effect_node(expr_seg_ptrs, &un);
        return ast_effect_combine(e, 1, 2, 28);
    }
    case EX_RETURN: {
        AstExpr raw = ast_expr_pool_get(expr_seg_ptrs, expr->u.unary2.operand);
        AstExpr un = ast_expr_unspan(expr_seg_ptrs, raw);
        int64_t e = ast_expr_effect_node(expr_seg_ptrs, &un);
        return ast_effect_combine(e, 2, 3, 29);
    }
    case EX_ADD: {
        AstExpr rl = ast_expr_pool_get(expr_seg_ptrs, expr->u.binary.lhs);
        AstExpr ul = ast_expr_unspan(expr_seg_ptrs, rl);
        int64_t el = ast_expr_effect_node(expr_seg_ptrs, &ul);
        AstExpr rr = ast_expr_pool_get(expr_seg_ptrs, expr->u.binary.rhs);
        AstExpr ur = ast_expr_unspan(expr_seg_ptrs, rr);
        int64_t er = ast_expr_effect_node(expr_seg_ptrs, &ur);
        return ast_effect_combine(el, er, 2, 30);
    }
    case EX_SUB: {
        AstExpr rl = ast_expr_pool_get(expr_seg_ptrs, expr->u.binary.lhs);
        AstExpr ul = ast_expr_unspan(expr_seg_ptrs, rl);
        int64_t el = ast_expr_effect_node(expr_seg_ptrs, &ul);
        AstExpr rr = ast_expr_pool_get(expr_seg_ptrs, expr->u.binary.rhs);
        AstExpr ur = ast_expr_unspan(expr_seg_ptrs, rr);
        int64_t er = ast_expr_effect_node(expr_seg_ptrs, &ur);
        return ast_effect_combine(el, er, 2, 31);
    }
    case EX_MUL: {
        AstExpr rl = ast_expr_pool_get(expr_seg_ptrs, expr->u.binary.lhs);
        AstExpr ul = ast_expr_unspan(expr_seg_ptrs, rl);
        int64_t el = ast_expr_effect_node(expr_seg_ptrs, &ul);
        AstExpr rr = ast_expr_pool_get(expr_seg_ptrs, expr->u.binary.rhs);
        AstExpr ur = ast_expr_unspan(expr_seg_ptrs, rr);
        int64_t er = ast_expr_effect_node(expr_seg_ptrs, &ur);
        return ast_effect_combine(el, er, 3, 32);
    }
    case EX_DIV_MOD: {
        AstExpr rl = ast_expr_pool_get(expr_seg_ptrs, expr->u.binary.lhs);
        AstExpr ul = ast_expr_unspan(expr_seg_ptrs, rl);
        int64_t el = ast_expr_effect_node(expr_seg_ptrs, &ul);
        AstExpr rr = ast_expr_pool_get(expr_seg_ptrs, expr->u.binary.rhs);
        AstExpr ur = ast_expr_unspan(expr_seg_ptrs, rr);
        int64_t er = ast_expr_effect_node(expr_seg_ptrs, &ur);
        return ast_effect_combine(el, er, 6, 33) & ~1LL;
    }
    case EX_BIT_OP: {
        AstExpr rl = ast_expr_pool_get(expr_seg_ptrs, expr->u.binary.lhs);
        AstExpr ul = ast_expr_unspan(expr_seg_ptrs, rl);
        int64_t el = ast_expr_effect_node(expr_seg_ptrs, &ul);
        AstExpr rr = ast_expr_pool_get(expr_seg_ptrs, expr->u.binary.rhs);
        AstExpr ur = ast_expr_unspan(expr_seg_ptrs, rr);
        int64_t er = ast_expr_effect_node(expr_seg_ptrs, &ur);
        return ast_effect_combine(el, er, 2, 34);
    }
    case EX_CMP_OP: {
        AstExpr rl = ast_expr_pool_get(expr_seg_ptrs, expr->u.binary.lhs);
        AstExpr ul = ast_expr_unspan(expr_seg_ptrs, rl);
        int64_t el = ast_expr_effect_node(expr_seg_ptrs, &ul);
        AstExpr rr = ast_expr_pool_get(expr_seg_ptrs, expr->u.binary.rhs);
        AstExpr ur = ast_expr_unspan(expr_seg_ptrs, rr);
        int64_t er = ast_expr_effect_node(expr_seg_ptrs, &ur);
        return ast_effect_combine(el, er, 2, 35);
    }
    case EX_LOG_AND: {
        AstExpr rl = ast_expr_pool_get(expr_seg_ptrs, expr->u.binary_plain.lhs);
        AstExpr ul = ast_expr_unspan(expr_seg_ptrs, rl);
        int64_t el = ast_expr_effect_node(expr_seg_ptrs, &ul);
        AstExpr rr = ast_expr_pool_get(expr_seg_ptrs, expr->u.binary_plain.rhs);
        AstExpr ur = ast_expr_unspan(expr_seg_ptrs, rr);
        int64_t er = ast_expr_effect_node(expr_seg_ptrs, &ur);
        return ast_effect_combine(el, er, 2, 36);
    }
    case EX_LOG_OR: {
        AstExpr rl = ast_expr_pool_get(expr_seg_ptrs, expr->u.binary_plain.lhs);
        AstExpr ul = ast_expr_unspan(expr_seg_ptrs, rl);
        int64_t el = ast_expr_effect_node(expr_seg_ptrs, &ul);
        AstExpr rr = ast_expr_pool_get(expr_seg_ptrs, expr->u.binary_plain.rhs);
        AstExpr ur = ast_expr_unspan(expr_seg_ptrs, rr);
        int64_t er = ast_expr_effect_node(expr_seg_ptrs, &ur);
        return ast_effect_combine(el, er, 2, 37);
    }
    case EX_INDEX_GET: {
        AstExpr ra = ast_expr_pool_get(expr_seg_ptrs, expr->u.binary.lhs);
        AstExpr ua = ast_expr_unspan(expr_seg_ptrs, ra);
        int64_t ea = ast_expr_effect_node(expr_seg_ptrs, &ua);
        AstExpr ri = ast_expr_pool_get(expr_seg_ptrs, expr->u.binary.rhs);
        AstExpr ui = ast_expr_unspan(expr_seg_ptrs, ri);
        int64_t ei = ast_expr_effect_node(expr_seg_ptrs, &ui);
        return ast_effect_combine(ea, ei, 3, 38);
    }
    case EX_ASSIGN: {
        AstExpr rl = ast_expr_pool_get(expr_seg_ptrs, expr->u.binary.lhs);
        AstExpr ul = ast_expr_unspan(expr_seg_ptrs, rl);
        int64_t el = ast_expr_effect_node(expr_seg_ptrs, &ul);
        AstExpr rr = ast_expr_pool_get(expr_seg_ptrs, expr->u.binary.rhs);
        AstExpr ur = ast_expr_unspan(expr_seg_ptrs, rr);
        int64_t er = ast_expr_effect_node(expr_seg_ptrs, &ur);
        return ast_effect_combine(el, er, 3, 39) & ~1LL;
    }
    case EX_LET_BIND: {
        AstExpr ri = ast_expr_pool_get(expr_seg_ptrs, expr->u.quad.b);
        AstExpr ui = ast_expr_unspan(expr_seg_ptrs, ri);
        int64_t ei = ast_expr_effect_node(expr_seg_ptrs, &ui);
        AstExpr rb = ast_expr_pool_get(expr_seg_ptrs, expr->u.quad.c);
        AstExpr ub = ast_expr_unspan(expr_seg_ptrs, rb);
        int64_t eb = ast_expr_effect_node(expr_seg_ptrs, &ub);
        return ast_effect_combine(ei, eb, 2, 40);
    }
    case EX_IF: {
        AstExpr rc = ast_expr_pool_get(expr_seg_ptrs, expr->u.quad.a);
        AstExpr uc = ast_expr_unspan(expr_seg_ptrs, rc);
        int64_t ec = ast_expr_effect_node(expr_seg_ptrs, &uc);
        AstExpr rt = ast_expr_pool_get(expr_seg_ptrs, expr->u.quad.b);
        AstExpr ut = ast_expr_unspan(expr_seg_ptrs, rt);
        int64_t et = ast_expr_effect_node(expr_seg_ptrs, &ut);
        AstExpr re = ast_expr_pool_get(expr_seg_ptrs, expr->u.quad.c);
        AstExpr ue = ast_expr_unspan(expr_seg_ptrs, re);
        int64_t ee = ast_expr_effect_node(expr_seg_ptrs, &ue);
        int64_t eb = ast_effect_combine(et, ee, 2, 41);
        return ast_effect_combine(ec, eb, 2, 41);
    }
    case EX_SEQ2: {
        AstExpr r0 = ast_expr_pool_get(expr_seg_ptrs, expr->u.binary.lhs);
        AstExpr u0 = ast_expr_unspan(expr_seg_ptrs, r0);
        int64_t e0 = ast_expr_effect_node(expr_seg_ptrs, &u0);
        AstExpr r1 = ast_expr_pool_get(expr_seg_ptrs, expr->u.binary.rhs);
        AstExpr u1 = ast_expr_unspan(expr_seg_ptrs, r1);
        int64_t e1 = ast_expr_effect_node(expr_seg_ptrs, &u1);
        return ast_effect_combine(e0, e1, 1, 42);
    }
    case EX_WHILE: {
        AstExpr rc = ast_expr_pool_get(expr_seg_ptrs, expr->u.binary.lhs);
        AstExpr uc = ast_expr_unspan(expr_seg_ptrs, rc);
        int64_t ec = ast_expr_effect_node(expr_seg_ptrs, &uc);
        AstExpr rb = ast_expr_pool_get(expr_seg_ptrs, expr->u.binary.rhs);
        AstExpr ub = ast_expr_unspan(expr_seg_ptrs, rb);
        int64_t eb = ast_expr_effect_node(expr_seg_ptrs, &ub);
        return ast_effect_combine(ec, eb, 5, 43) & ~1LL;
    }
    case EX_CALL_DIRECT: {
        AstExpr r0 = ast_expr_pool_get(expr_seg_ptrs, expr->u.quad.b);
        AstExpr u0 = ast_expr_unspan(expr_seg_ptrs, r0);
        int64_t e0 = ast_expr_effect_node(expr_seg_ptrs, &u0);
        AstExpr r1 = ast_expr_pool_get(expr_seg_ptrs, expr->u.quad.c);
        AstExpr u1 = ast_expr_unspan(expr_seg_ptrs, r1);
        int64_t e1 = ast_expr_effect_node(expr_seg_ptrs, &u1);
        return ast_effect_combine(e0, e1, 8, 44) & ~1LL;
    }
    case EX_CALL_INDIRECT: {
        AstExpr rf = ast_expr_pool_get(expr_seg_ptrs, expr->u.quad.a);
        AstExpr uf = ast_expr_unspan(expr_seg_ptrs, rf);
        int64_t ef = ast_expr_effect_node(expr_seg_ptrs, &uf);
        AstExpr r0 = ast_expr_pool_get(expr_seg_ptrs, expr->u.quad.b);
        AstExpr u0 = ast_expr_unspan(expr_seg_ptrs, r0);
        int64_t e0 = ast_expr_effect_node(expr_seg_ptrs, &u0);
        AstExpr r1 = ast_expr_pool_get(expr_seg_ptrs, expr->u.quad.c);
        AstExpr u1 = ast_expr_unspan(expr_seg_ptrs, r1);
        int64_t e1 = ast_expr_effect_node(expr_seg_ptrs, &u1);
        int64_t ea = ast_effect_combine(e0, e1, 4, 45);
        return ast_effect_combine(ef, ea, 6, 45) & ~1LL;
    }
    case EX_STRUCT_INIT: {
        AstExpr r0 = ast_expr_pool_get(expr_seg_ptrs, expr->u.quad.b);
        AstExpr u0 = ast_expr_unspan(expr_seg_ptrs, r0);
        int64_t e0 = ast_expr_effect_node(expr_seg_ptrs, &u0);
        AstExpr r1 = ast_expr_pool_get(expr_seg_ptrs, expr->u.quad.c);
        AstExpr u1 = ast_expr_unspan(expr_seg_ptrs, r1);
        int64_t e1 = ast_expr_effect_node(expr_seg_ptrs, &u1);
        return ast_effect_combine(e0, e1, 3, 46);
    }
    case EX_MATCH2: {
        AstExpr rs = ast_expr_pool_get(expr_seg_ptrs, expr->u.quad.a);
        AstExpr us = ast_expr_unspan(expr_seg_ptrs, rs);
        int64_t es = ast_expr_effect_node(expr_seg_ptrs, &us);
        AstExpr r0 = ast_expr_pool_get(expr_seg_ptrs, expr->u.quad.b);
        AstExpr u0 = ast_expr_unspan(expr_seg_ptrs, r0);
        int64_t e0 = ast_expr_effect_node(expr_seg_ptrs, &u0);
        AstExpr r1 = ast_expr_pool_get(expr_seg_ptrs, expr->u.quad.c);
        AstExpr u1 = ast_expr_unspan(expr_seg_ptrs, r1);
        int64_t e1 = ast_expr_effect_node(expr_seg_ptrs, &u1);
        int64_t ea = ast_effect_combine(e0, e1, 2, 47);
        return ast_effect_combine(es, ea, 3, 47);
    }
    default:
        ast_fail("ast_pool_typecheck: invalid AstExpr tag in effect");
        return 0;
    }
}

static int64_t ast_expr_effect_id(AstExpr *const *expr_seg_ptrs, int64_t id) {
    AstExpr raw = ast_expr_pool_get(expr_seg_ptrs, id);
    AstExpr un = raw.tag == EX_SPANNED ? ast_expr_unspan(expr_seg_ptrs, raw) : raw;
    return ast_expr_effect_node(expr_seg_ptrs, &un);
}

static int64_t ast_tc_infer_id(AstExpr *const *expr_seg_ptrs, AstType *const *type_seg_ptrs,
                               const ResolvedBinding *bindings, TypeEnvView env,
                               int64_t expr_id);

/* 48-arm AstExpr typechecker: 13 leaf arms execute zero calls */
static int64_t ast_tc_infer_node(AstExpr *const *expr_seg_ptrs, AstType *const *type_seg_ptrs,
                                 const ResolvedBinding *bindings, TypeEnvView env,
                                 const AstExpr *expr) {
    switch (expr->tag) {
    case EX_LIT_INT:
        return expr->u.lit_int.width == 32 ? TY_ID_I32 : TY_ID_I64;
    case EX_LIT_UINT:
        return expr->u.lit_uint.width == 32 ? TY_ID_U32 : TY_ID_U64;
    case EX_LIT_BOOL:
        return TY_ID_BOOL;
    case EX_LIT_CHAR:
        return TY_ID_CHAR;
    case EX_LIT_FLOAT:
        return expr->u.lit_float.is_f64 != 0 ? TY_ID_F64 : TY_ID_F32;
    case EX_LIT_UNIT:
        return TY_ID_UNIT;
    case EX_LIT_STRING:
        return TY_ID_STRING;
    case EX_LIT_NULL:
        return expr->u.lit_null.type_id;
    case EX_CONST_REF:
        return expr->u.const_ref.type_id;
    case EX_ENUM_UNIT_LIT:
        return expr->u.enum_lit.type_id;
    case EX_BREAK:
        return env.loop_depth > 0 ? TY_ID_NEVER : -1;
    case EX_CONTINUE:
        return env.loop_depth > 0 ? TY_ID_NEVER : -1;
    case EX_WILDCARD:
        return expr->u.wildcard.hint_type;
    case EX_LOCAL_VAR: {
        ResolvedBinding b = ast_env_lookup_binding(bindings, env, expr->u.var_ref.sym_id,
                                                   expr->u.var_ref.cached_type);
        return ast_binding_check_type(type_seg_ptrs, b, expr->u.var_ref.cached_type);
    }
    case EX_PARAM_VAR: {
        ResolvedBinding b = ast_env_lookup_binding(bindings, env, expr->u.var_ref.sym_id,
                                                   expr->u.var_ref.cached_type);
        return ast_binding_check_type(type_seg_ptrs, b, expr->u.var_ref.cached_type);
    }
    case EX_GLOBAL_VAR: {
        ResolvedBinding b = ast_env_lookup_binding(bindings, env, expr->u.var_ref.sym_id,
                                                   expr->u.var_ref.cached_type);
        return ast_binding_check_type(type_seg_ptrs, b, expr->u.var_ref.cached_type);
    }
    case EX_SIZE_OF_TYPE: {
        int64_t lay = ast_type_layout_id(type_seg_ptrs, expr->u.size_of.type_id);
        if (ast_layout_align(lay) < 1) {
            ast_fail("ast_pool_typecheck: invalid SizeOfType layout");
        }
        return TY_ID_I64;
    }
    case EX_SPANNED: {
        AstExpr raw = ast_expr_pool_get(expr_seg_ptrs, expr->u.spanned.inner_id);
        AstExpr un = ast_expr_unspan(expr_seg_ptrs, raw);
        return ast_tc_infer_node(expr_seg_ptrs, type_seg_ptrs, bindings, env, &un);
    }
    case EX_NEG: {
        int64_t ot = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env,
                                     expr->u.unary2.operand);
        int64_t cls = ast_layout_class(ast_type_layout_id(type_seg_ptrs, ot));
        if (!(cls == TY_CLASS_SINT || cls == TY_CLASS_FLOAT || cls == TY_CLASS_NEVER)) {
            ast_fail("ast_pool_typecheck: Neg requires signed or float operand");
        }
        return ot;
    }
    case EX_BIT_NOT: {
        int64_t ot = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env,
                                     expr->u.unary2.operand);
        int64_t cls = ast_layout_class(ast_type_layout_id(type_seg_ptrs, ot));
        if (!(cls == TY_CLASS_SINT || cls == TY_CLASS_UINT || cls == TY_CLASS_NEVER)) {
            ast_fail("ast_pool_typecheck: BitNot requires integer operand");
        }
        return ot;
    }
    case EX_LOG_NOT: {
        int64_t ot = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env,
                                     expr->u.unary1.operand);
        if (!ast_type_compatible(type_seg_ptrs, ot, TY_ID_BOOL)) {
            ast_fail("ast_pool_typecheck: LogNot requires bool");
        }
        return TY_ID_BOOL;
    }
    case EX_CAST: {
        int64_t ot = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env,
                                     expr->u.cast_expr.operand);
        (void)ast_type_layout_id(type_seg_ptrs, ot);
        int64_t rt = ast_type_resolve_id(type_seg_ptrs, expr->u.cast_expr.target_type);
        (void)ast_type_layout_id(type_seg_ptrs, rt);
        return rt;
    }
    case EX_TYPE_ANN: {
        int64_t ot = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env,
                                     expr->u.unary2.operand);
        int64_t rt = ast_type_resolve_id(type_seg_ptrs, expr->u.unary2.aux);
        if (!ast_type_compatible(type_seg_ptrs, ot, rt)) {
            ast_fail("ast_pool_typecheck: TypeAnn mismatch");
        }
        return rt;
    }
    case EX_BORROW_SHARED: {
        int64_t ot = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env,
                                     expr->u.unary2.operand);
        if (!ast_type_compatible(type_seg_ptrs, ot, TY_ID_I64)) {
            ast_fail("ast_pool_typecheck: BorrowShared operand mismatch");
        }
        return TY_ID_REF_I64;
    }
    case EX_BORROW_MUT: {
        int64_t ot = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env,
                                     expr->u.unary2.operand);
        if (!ast_type_compatible(type_seg_ptrs, ot, TY_ID_I64)) {
            ast_fail("ast_pool_typecheck: BorrowMut operand mismatch");
        }
        return TY_ID_REF_MUT_I64;
    }
    case EX_DEREF: {
        int64_t ot = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env,
                                     expr->u.unary_i32.operand);
        return ast_type_deref_elem(type_seg_ptrs, ot);
    }
    case EX_BOX_ALLOC: {
        int64_t ot = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env,
                                     expr->u.unary_i32.operand);
        if (!ast_type_compatible(type_seg_ptrs, ot, TY_ID_I64)) {
            ast_fail("ast_pool_typecheck: BoxAlloc operand mismatch");
        }
        return TY_ID_BOX_I64;
    }
    case EX_FIELD_GET: {
        int64_t bt = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env,
                                     expr->u.field_get.base);
        int64_t ft = ast_type_field_type(type_seg_ptrs, bt, expr->u.field_get.field_idx);
        if (!ast_type_compatible(type_seg_ptrs, ft, expr->u.field_get.cached_type)) {
            ast_fail("ast_pool_typecheck: FieldGet cached mismatch");
        }
        return ft;
    }
    case EX_TUPLE_GET: {
        int64_t bt = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env,
                                     expr->u.unary_i32.operand);
        return ast_type_tuple_elem(type_seg_ptrs, bt, expr->u.unary_i32.a);
    }
    case EX_RETURN: {
        int64_t vt = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env,
                                     expr->u.unary2.operand);
        if (!ast_type_compatible(type_seg_ptrs, vt, env.expected_ret_type)) {
            ast_fail("ast_pool_typecheck: ReturnExpr type mismatch");
        }
        return TY_ID_NEVER;
    }
    case EX_ADD:
    case EX_SUB:
    case EX_MUL:
    case EX_DIV_MOD:
    case EX_BIT_OP: {
        int64_t lt = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env,
                                     expr->u.binary.lhs);
        int64_t rt = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env,
                                     expr->u.binary.rhs);
        if (!ast_type_compatible(type_seg_ptrs, lt, rt)) {
            ast_fail("ast_pool_typecheck: binary op operand mismatch");
        }
        return lt == TY_ID_NEVER ? rt : lt;
    }
    case EX_CMP_OP: {
        int64_t lt = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env,
                                     expr->u.binary.lhs);
        int64_t rt = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env,
                                     expr->u.binary.rhs);
        if (!ast_type_compatible(type_seg_ptrs, lt, rt)) {
            ast_fail("ast_pool_typecheck: CmpOp operand mismatch");
        }
        return TY_ID_BOOL;
    }
    case EX_LOG_AND:
    case EX_LOG_OR: {
        int64_t lt = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env,
                                     expr->u.binary_plain.lhs);
        int64_t rt = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env,
                                     expr->u.binary_plain.rhs);
        if (!ast_type_compatible(type_seg_ptrs, lt, TY_ID_BOOL) ||
            !ast_type_compatible(type_seg_ptrs, rt, TY_ID_BOOL)) {
            ast_fail("ast_pool_typecheck: logical op requires bool");
        }
        return TY_ID_BOOL;
    }
    case EX_INDEX_GET: {
        int64_t at = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env,
                                     expr->u.binary.lhs);
        int64_t it = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env,
                                     expr->u.binary.rhs);
        if (!ast_type_compatible(type_seg_ptrs, it, TY_ID_I64)) {
            ast_fail("ast_pool_typecheck: IndexGet index requires i64");
        }
        return ast_type_index_elem(type_seg_ptrs, at);
    }
    case EX_ASSIGN: {
        int64_t lt = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env,
                                     expr->u.binary.lhs);
        int64_t rt = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env,
                                     expr->u.binary.rhs);
        if (!ast_type_compatible(type_seg_ptrs, lt, rt)) {
            ast_fail("ast_pool_typecheck: AssignExpr mismatch");
        }
        return TY_ID_UNIT;
    }
    case EX_LET_BIND: {
        int64_t it = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env,
                                     expr->u.quad.b);
        int64_t ra = ast_type_resolve_id(type_seg_ptrs, expr->u.quad.d);
        if (!ast_type_compatible(type_seg_ptrs, it, ra)) {
            ast_fail("ast_pool_typecheck: LetBind init mismatch");
        }
        TypeEnvView child_env = ast_env_push_local(env, expr->u.quad.a, ra, env.binding_count);
        return ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, child_env, expr->u.quad.c);
    }
    case EX_IF: {
        int64_t ct = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env,
                                     expr->u.quad.a);
        if (!ast_type_compatible(type_seg_ptrs, ct, TY_ID_BOOL)) {
            ast_fail("ast_pool_typecheck: IfExpr condition requires bool");
        }
        int64_t tt = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env,
                                     expr->u.quad.b);
        int64_t et = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env,
                                     expr->u.quad.c);
        int64_t rm = ast_type_resolve_id(type_seg_ptrs, expr->u.quad.d);
        if (!ast_type_compatible(type_seg_ptrs, tt, rm) ||
            !ast_type_compatible(type_seg_ptrs, et, rm)) {
            ast_fail("ast_pool_typecheck: IfExpr branch mismatch");
        }
        return rm;
    }
    case EX_SEQ2: {
        (void)ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env, expr->u.binary.lhs);
        return ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env, expr->u.binary.rhs);
    }
    case EX_WHILE: {
        int64_t ct = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env,
                                     expr->u.binary.lhs);
        if (!ast_type_compatible(type_seg_ptrs, ct, TY_ID_BOOL)) {
            ast_fail("ast_pool_typecheck: WhileLoop condition requires bool");
        }
        TypeEnvView loop_env = ast_env_enter_loop(env);
        (void)ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, loop_env, expr->u.binary.rhs);
        return TY_ID_UNIT;
    }
    case EX_CALL_DIRECT: {
        ResolvedBinding cb = ast_env_lookup_binding(bindings, env, expr->u.quad.a, TY_ID_FN_II_I);
        int64_t p0t = ast_type_fn_part(type_seg_ptrs, cb.type_id, 0);
        int64_t p1t = ast_type_fn_part(type_seg_ptrs, cb.type_id, 1);
        int64_t rt = ast_type_fn_part(type_seg_ptrs, cb.type_id, 2);
        int64_t t0 = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env, expr->u.quad.b);
        int64_t t1 = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env, expr->u.quad.c);
        if (!ast_type_compatible(type_seg_ptrs, t0, p0t) ||
            !ast_type_compatible(type_seg_ptrs, t1, p1t) ||
            !ast_type_compatible(type_seg_ptrs, rt, expr->u.quad.d)) {
            ast_fail("ast_pool_typecheck: CallDirect signature mismatch");
        }
        return rt;
    }
    case EX_CALL_INDIRECT: {
        int64_t ft = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env, expr->u.quad.a);
        if (!ast_type_compatible(type_seg_ptrs, ft, expr->u.quad.d)) {
            ast_fail("ast_pool_typecheck: CallIndirect fn type mismatch");
        }
        int64_t p0t = ast_type_fn_part(type_seg_ptrs, ft, 0);
        int64_t p1t = ast_type_fn_part(type_seg_ptrs, ft, 1);
        int64_t rt = ast_type_fn_part(type_seg_ptrs, ft, 2);
        int64_t t0 = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env, expr->u.quad.b);
        int64_t t1 = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env, expr->u.quad.c);
        if (!ast_type_compatible(type_seg_ptrs, t0, p0t) ||
            !ast_type_compatible(type_seg_ptrs, t1, p1t)) {
            ast_fail("ast_pool_typecheck: CallIndirect arg mismatch");
        }
        return rt;
    }
    case EX_STRUCT_INIT: {
        int64_t rt = ast_type_resolve_id(type_seg_ptrs, expr->u.quad.d);
        int64_t ef0 = ast_type_field_type(type_seg_ptrs, rt, 0);
        int64_t ef1 = ast_type_field_type(type_seg_ptrs, rt, 1);
        int64_t t0 = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env, expr->u.quad.b);
        int64_t t1 = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env, expr->u.quad.c);
        if (!ast_type_compatible(type_seg_ptrs, t0, ef0) ||
            !ast_type_compatible(type_seg_ptrs, t1, ef1)) {
            ast_fail("ast_pool_typecheck: StructInit field mismatch");
        }
        return rt;
    }
    case EX_MATCH2: {
        int64_t st = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env, expr->u.quad.a);
        (void)ast_type_layout_id(type_seg_ptrs, st);
        TypeEnvView arm_env = ast_env_push_local(env, 900 + expr->u.quad.d, TY_ID_I64,
                                                 env.binding_count);
        int64_t t0 = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, arm_env,
                                     expr->u.quad.b);
        int64_t t1 = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, arm_env,
                                     expr->u.quad.c);
        if (!ast_type_compatible(type_seg_ptrs, t0, t1)) {
            ast_fail("ast_pool_typecheck: Match2 arm mismatch");
        }
        return t0 == TY_ID_NEVER ? t1 : t0;
    }
    default:
        ast_fail("ast_pool_typecheck: invalid AstExpr tag in typecheck");
        return -1;
    }
}

static int64_t ast_tc_infer_id(AstExpr *const *expr_seg_ptrs, AstType *const *type_seg_ptrs,
                               const ResolvedBinding *bindings, TypeEnvView env,
                               int64_t expr_id) {
    AstExpr raw = ast_expr_pool_get(expr_seg_ptrs, expr_id);
    AstExpr un = raw.tag == EX_SPANNED ? ast_expr_unspan(expr_seg_ptrs, raw) : raw;
    int64_t res = ast_tc_infer_node(expr_seg_ptrs, type_seg_ptrs, bindings, env, &un);
    if (res < 0) {
        ast_fail("ast_pool_typecheck: break/continue outside loop");
    }
    return res;
}

static RewriteOutcome ast_rw_make_leaf(int64_t new_id, int64_t orig_id, int64_t tid,
                                       int64_t const_val, int32_t changed, int32_t is_const,
                                       int32_t is_pure, int32_t cost_delta,
                                       int64_t allocated, int64_t folds, int64_t spans,
                                       ResolvedBinding binding, uint64_t hash_key) {
    RewriteOutcome out;
    out.new_expr_id = new_id;
    out.orig_expr_id = orig_id;
    out.result_type_id = tid;
    out.const_value = const_val;
    out.changed = changed;
    out.is_const = is_const;
    out.is_pure = is_pure;
    out.cost_delta = cost_delta;
    out.nodes_visited = 1;
    out.nodes_allocated = allocated;
    out.folds_applied = folds;
    out.spans_stripped = spans;
    out.branch_prunes = 0;
    out.identity_elims = 0;
    out.cse_hits = 0;
    out.checksum = hash_key;
    out.inferred_binding = binding;
    out.trace_words[0] = new_id;
    out.trace_words[1] = orig_id;
    out.trace_words[2] = tid;
    out.trace_words[3] = const_val;
    out.trace_words[4] = folds + spans;
    out.trace_words[5] = (int64_t)changed;
    return out;
}

static RewriteOutcome ast_rw_combine2(int64_t new_id, int64_t orig_id, int64_t tid,
                                      int64_t const_val, int32_t changed, int32_t is_const,
                                      int32_t is_pure, int32_t cost_delta,
                                      int64_t extra_alloc, int64_t extra_folds, int64_t spans,
                                      int64_t extra_prunes, int64_t extra_idents,
                                      RewriteOutcome a, RewriteOutcome b,
                                      uint64_t hash_key) {
    RewriteOutcome out;
    out.new_expr_id = new_id;
    out.orig_expr_id = orig_id;
    out.result_type_id = tid;
    out.const_value = const_val;
    out.changed = changed;
    out.is_const = is_const;
    out.is_pure = is_pure;
    out.cost_delta = cost_delta;
    out.nodes_visited = a.nodes_visited + b.nodes_visited + 1;
    out.nodes_allocated = a.nodes_allocated + b.nodes_allocated + extra_alloc;
    out.folds_applied = a.folds_applied + b.folds_applied + extra_folds;
    out.spans_stripped = a.spans_stripped + b.spans_stripped + spans;
    out.branch_prunes = a.branch_prunes + b.branch_prunes + extra_prunes;
    out.identity_elims = a.identity_elims + b.identity_elims + extra_idents;
    out.cse_hits = a.cse_hits + b.cse_hits;
    out.checksum = ast_mix(ast_mix(a.checksum, b.checksum), hash_key);
    out.inferred_binding = a.inferred_binding;
    out.trace_words[0] = new_id;
    out.trace_words[1] = orig_id;
    out.trace_words[2] = tid;
    out.trace_words[3] = a.trace_words[0];
    out.trace_words[4] = b.trace_words[0];
    out.trace_words[5] = a.folds_applied + b.folds_applied + extra_folds;
    return out;
}

static RewriteOutcome ast_rw_from_child(int64_t new_id, int64_t orig_id, int64_t tid,
                                        int64_t const_val, int32_t changed, int32_t is_const,
                                        int32_t is_pure, int32_t cost_delta,
                                        int64_t extra_alloc, int64_t extra_folds, int64_t spans,
                                        int64_t extra_prunes, int64_t extra_idents,
                                        RewriteOutcome child, uint64_t hash_key) {
    RewriteOutcome out;
    out.new_expr_id = new_id;
    out.orig_expr_id = orig_id;
    out.result_type_id = tid;
    out.const_value = const_val;
    out.changed = changed;
    out.is_const = is_const;
    out.is_pure = is_pure;
    out.cost_delta = cost_delta;
    out.nodes_visited = child.nodes_visited + 1;
    out.nodes_allocated = child.nodes_allocated + extra_alloc;
    out.folds_applied = child.folds_applied + extra_folds;
    out.spans_stripped = child.spans_stripped + spans;
    out.branch_prunes = child.branch_prunes + extra_prunes;
    out.identity_elims = child.identity_elims + extra_idents;
    out.cse_hits = child.cse_hits;
    out.checksum = ast_mix(child.checksum, hash_key);
    out.inferred_binding = child.inferred_binding;
    out.trace_words[0] = new_id;
    out.trace_words[1] = orig_id;
    out.trace_words[2] = tid;
    out.trace_words[3] = child.trace_words[0];
    out.trace_words[4] = child.trace_words[2];
    out.trace_words[5] = child.folds_applied + extra_folds;
    return out;
}

static int64_t ast_rw_fold_bitop(int32_t op_code, int64_t a, int64_t b) {
    uint64_t ua = (uint64_t)a;
    uint64_t ub = (uint64_t)b;
    uint64_t sh = ub & 63ULL;
    if (op_code == 0) return (int64_t)(ua & ub);
    if (op_code == 1) return (int64_t)(ua | ub);
    if (op_code == 2) return (int64_t)(ua ^ ub);
    if (op_code == 3) return (int64_t)(ua << sh);
    return (int64_t)(ua >> sh);
}

static int32_t ast_rw_fold_cmp(int32_t cmp_code, int64_t a, int64_t b) {
    if (cmp_code == 0) return a == b ? 1 : 0;
    if (cmp_code == 1) return a != b ? 1 : 0;
    if (cmp_code == 2) return a < b ? 1 : 0;
    if (cmp_code == 3) return a <= b ? 1 : 0;
    if (cmp_code == 4) return a > b ? 1 : 0;
    return a >= b ? 1 : 0;
}

static uint64_t ast_rw_fold_checksum(uint64_t acc, RewriteOutcome out,
                                     const int64_t *expr_seg_bases, int64_t inferred,
                                     int64_t post_ty, int64_t eff, int64_t post_eff) {
    uint64_t a0 = ast_mix(acc, (uint64_t)inferred);
    uint64_t a1 = ast_mix(a0, (uint64_t)post_ty);
    uint64_t a2 = ast_mix(a1, (uint64_t)eff);
    uint64_t a3 = ast_mix(a2, (uint64_t)post_eff);
    uint64_t a4 = ast_mix(a3, out.checksum);
    uint64_t a5 = ast_mix(a4, out.inferred_binding.hash_tag);
    uint64_t a6 = ast_mix(a5, (uint64_t)((out.new_expr_id + out.nodes_visited) +
                                         ((out.folds_applied + out.spans_stripped) + out.cse_hits)));
    uint64_t a7 = ast_mix(a6, (uint64_t)(out.trace_words[0] + out.trace_words[5]));
    return ast_pool_mix_key(expr_seg_bases, out.new_expr_id, post_ty, a7);
}

static RewriteOutcome ast_rw_identity_from2(RewriteOutcome kept, RewriteOutcome dropped,
                                            int64_t orig_id, int64_t res_ty, int64_t spans,
                                            int64_t extra_prunes, int64_t extra_idents,
                                            uint64_t hash_key) {
    RewriteOutcome out = kept;
    out.orig_expr_id = orig_id;
    out.result_type_id = res_ty;
    out.changed = 1;
    out.cost_delta = out.cost_delta - 2;
    out.nodes_visited = kept.nodes_visited + dropped.nodes_visited + 1;
    out.nodes_allocated = kept.nodes_allocated + dropped.nodes_allocated;
    out.folds_applied = kept.folds_applied + dropped.folds_applied;
    out.spans_stripped = kept.spans_stripped + dropped.spans_stripped + spans;
    out.branch_prunes = kept.branch_prunes + dropped.branch_prunes + extra_prunes;
    out.identity_elims = kept.identity_elims + dropped.identity_elims + extra_idents;
    out.cse_hits = kept.cse_hits + dropped.cse_hits;
    out.checksum = ast_mix(ast_mix(kept.checksum, dropped.checksum), hash_key);
    return out;
}

static RewriteOutcome ast_rw_identity_from1(RewriteOutcome kept, int64_t orig_id, int64_t res_ty,
                                            int64_t spans, uint64_t hash_key) {
    RewriteOutcome out = kept;
    out.orig_expr_id = orig_id;
    out.result_type_id = res_ty;
    out.changed = 1;
    out.cost_delta = out.cost_delta - 1;
    out.nodes_visited = kept.nodes_visited + 1;
    out.spans_stripped = kept.spans_stripped + spans;
    out.identity_elims = kept.identity_elims + 1;
    out.checksum = ast_mix(kept.checksum, hash_key);
    return out;
}

static AstExpr make_lit_int(int64_t val, int32_t width, int32_t is_signed) {
    AstExpr e;
    e.tag = EX_LIT_INT;
    e.u.lit_int.val = val;
    e.u.lit_int.width = width;
    e.u.lit_int.is_signed = is_signed;
    return e;
}

static AstExpr make_lit_bool(int32_t val, int32_t flags) {
    AstExpr e;
    e.tag = EX_LIT_BOOL;
    e.u.lit_bool.val = val;
    e.u.lit_bool.flags = flags;
    return e;
}

static AstExpr make_lit_unit(int32_t hint, int32_t flags) {
    AstExpr e;
    e.tag = EX_LIT_UNIT;
    e.u.lit_unit.tag_hint = hint;
    e.u.lit_unit.flags = flags;
    return e;
}

static RewriteOutcome ast_rw_expr_id(PoolState *pool, int64_t *expr_seg_bases,
                                     AstExpr **expr_seg_ptrs, AstExpr *expr_nodes,
                                     AstType *const *type_seg_ptrs, ResolvedBinding *bindings,
                                     RewriteOutcome *rw_cache, TypeEnvView env, int64_t expr_id);

static RewriteOutcome ast_rw_expr_node(PoolState *pool, int64_t *expr_seg_bases,
                                       AstExpr **expr_seg_ptrs, AstExpr *expr_nodes,
                                       AstType *const *type_seg_ptrs, ResolvedBinding *bindings,
                                       RewriteOutcome *rw_cache, TypeEnvView env, int64_t cur_id,
                                       int64_t orig_id, int64_t spans, const AstExpr *expr) {
    uint64_t hkey = ast_pool_mix_key(expr_seg_bases, cur_id, spans, env.env_hash);
    int32_t span_ch = spans > 0 ? 1 : 0;

    switch (expr->tag) {
    case EX_LIT_INT:
        return ast_rw_make_leaf(cur_id, orig_id,
                                expr->u.lit_int.width == 32 ? TY_ID_I32 : TY_ID_I64,
                                expr->u.lit_int.val, span_ch, 1, 1, 0, 0, 0, spans,
                                ast_make_empty_binding(), hkey);
    case EX_LIT_UINT:
        return ast_rw_make_leaf(cur_id, orig_id,
                                expr->u.lit_uint.width == 32 ? TY_ID_U32 : TY_ID_U64,
                                (int64_t)expr->u.lit_uint.val, span_ch, 1, 1, 0, 0, 0, spans,
                                ast_make_empty_binding(), hkey);
    case EX_LIT_BOOL:
        return ast_rw_make_leaf(cur_id, orig_id, TY_ID_BOOL, (int64_t)expr->u.lit_bool.val,
                                span_ch, 1, 1, 0, 0, 0, spans, ast_make_empty_binding(), hkey);
    case EX_LIT_CHAR:
        return ast_rw_make_leaf(cur_id, orig_id, TY_ID_CHAR, (int64_t)expr->u.lit_char.codepoint,
                                span_ch, 1, 1, 0, 0, 0, spans, ast_make_empty_binding(), hkey);
    case EX_LIT_FLOAT:
        return ast_rw_make_leaf(cur_id, orig_id,
                                expr->u.lit_float.is_f64 != 0 ? TY_ID_F64 : TY_ID_F32,
                                expr->u.lit_float.bits, span_ch, 0, 1, 0, 0, 0, spans,
                                ast_make_empty_binding(), hkey);
    case EX_LIT_UNIT:
        return ast_rw_make_leaf(cur_id, orig_id, TY_ID_UNIT, 0, span_ch, 1, 1, 0, 0, 0, spans,
                                ast_make_empty_binding(), hkey);
    case EX_LIT_STRING:
        return ast_rw_make_leaf(cur_id, orig_id, TY_ID_STRING, expr->u.lit_string.sym_id,
                                span_ch, 0, 1, 0, 0, 0, spans, ast_make_empty_binding(), hkey);
    case EX_LIT_NULL:
        return ast_rw_make_leaf(cur_id, orig_id,
                                ast_type_resolve_id(type_seg_ptrs, expr->u.lit_null.type_id), 0,
                                span_ch, 0, 1, 0, 0, 0, spans, ast_make_empty_binding(), hkey);
    case EX_LOCAL_VAR: {
        ResolvedBinding b = ast_env_lookup_binding(bindings, env, expr->u.var_ref.sym_id,
                                                   expr->u.var_ref.cached_type);
        int64_t rt = ast_type_resolve_id(type_seg_ptrs, b.type_id);
        if (b.binding_kind == BIND_KIND_CONST && rt == TY_ID_I64) {
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                             make_lit_int(b.const_val, 64, 1));
            return ast_rw_make_leaf(nid, orig_id, TY_ID_I64, b.const_val, 1, 1, 1, -1, 1, 1,
                                    spans, b, hkey);
        }
        return ast_rw_make_leaf(cur_id, orig_id, rt, 0, span_ch, 0, 1, 0, 0, 0, spans, b, hkey);
    }
    case EX_PARAM_VAR: {
        ResolvedBinding b = ast_env_lookup_binding(bindings, env, expr->u.var_ref.sym_id,
                                                   expr->u.var_ref.cached_type);
        int64_t rt = ast_type_resolve_id(type_seg_ptrs, b.type_id);
        return ast_rw_make_leaf(cur_id, orig_id, rt, 0, span_ch, 0, 1, 0, 0, 0, spans, b, hkey);
    }
    case EX_GLOBAL_VAR: {
        ResolvedBinding b = ast_env_lookup_binding(bindings, env, expr->u.var_ref.sym_id,
                                                   expr->u.var_ref.cached_type);
        int64_t rt = ast_type_resolve_id(type_seg_ptrs, b.type_id);
        if (b.binding_kind == BIND_KIND_CONST && rt == TY_ID_I64) {
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                             make_lit_int(b.const_val, 64, 1));
            return ast_rw_make_leaf(nid, orig_id, TY_ID_I64, b.const_val, 1, 1, 1, -1, 1, 1,
                                    spans, b, hkey);
        }
        return ast_rw_make_leaf(cur_id, orig_id, rt, 0, span_ch, 0, 1, 0, 0, 0, spans, b, hkey);
    }
    case EX_CONST_REF: {
        int64_t rt = ast_type_resolve_id(type_seg_ptrs, expr->u.const_ref.type_id);
        if (rt == TY_ID_I64) {
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                             make_lit_int(expr->u.const_ref.value, 64, 1));
            return ast_rw_make_leaf(nid, orig_id, TY_ID_I64, expr->u.const_ref.value, 1, 1, 1, -1,
                                    1, 1, spans, ast_make_empty_binding(), hkey);
        }
        return ast_rw_make_leaf(cur_id, orig_id, rt, expr->u.const_ref.value, span_ch, 0, 1, 0, 0,
                                0, spans, ast_make_empty_binding(), hkey);
    }
    case EX_ENUM_UNIT_LIT:
        return ast_rw_make_leaf(cur_id, orig_id,
                                ast_type_resolve_id(type_seg_ptrs, expr->u.enum_lit.type_id),
                                (int64_t)expr->u.enum_lit.variant_idx, span_ch, 0, 1, 0, 0, 0,
                                spans, ast_make_empty_binding(), hkey);
    case EX_SIZE_OF_TYPE: {
        int64_t lay = ast_type_layout_id(type_seg_ptrs, expr->u.size_of.type_id);
        int64_t val = expr->u.size_of.align_mode == 0 ? ast_layout_size(lay)
                                                      : ast_layout_align(lay);
        int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                         make_lit_int(val, 64, 1));
        return ast_rw_make_leaf(nid, orig_id, TY_ID_I64, val, 1, 1, 1, -1, 1, 1, spans,
                                ast_make_empty_binding(), hkey);
    }
    case EX_BREAK:
    case EX_CONTINUE:
        return ast_rw_make_leaf(cur_id, orig_id, TY_ID_NEVER, 0, span_ch, 0, 0, 0, 0, 0, spans,
                                ast_make_empty_binding(), hkey);
    case EX_WILDCARD:
        return ast_rw_make_leaf(cur_id, orig_id,
                                ast_type_resolve_id(type_seg_ptrs, expr->u.wildcard.hint_type), 0,
                                span_ch, 0, 1, 0, 0, 0, spans, ast_make_empty_binding(), hkey);
    case EX_SPANNED:
        return ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, type_seg_ptrs,
                              bindings, rw_cache, env, expr->u.spanned.inner_id);
    case EX_NEG: {
        RewriteOutcome co = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.unary2.operand);
        if (co.is_const != 0 && co.result_type_id == TY_ID_I64) {
            int64_t nv = ast_wrap_neg(co.const_value);
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                             make_lit_int(nv, 64, 1));
            return ast_rw_from_child(nid, orig_id, TY_ID_I64, nv, 1, 1, 1, -2, 1, 1, spans, 0, 0,
                                     co, hkey);
        }
        AstExpr inner_node = ast_expr_pool_get(expr_seg_ptrs, co.new_expr_id);
        if (inner_node.tag == EX_NEG) {
            return ast_rw_from_child(inner_node.u.unary2.operand, orig_id, co.result_type_id, 0, 1,
                                     0, co.is_pure, -2, 0, 0, spans, 0, 1, co, hkey);
        }
        if (co.changed != 0) {
            AstExpr ne;
            ne.tag = EX_NEG;
            ne.u.unary2.operand = co.new_expr_id;
            ne.u.unary2.aux = expr->u.unary2.aux;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_from_child(nid, orig_id, co.result_type_id, 0, 1, 0, co.is_pure, 0, 1, 0,
                                     spans, 0, 0, co, hkey);
        }
        return ast_rw_from_child(cur_id, orig_id, co.result_type_id, 0, span_ch, 0, co.is_pure, 0,
                                 0, 0, spans, 0, 0, co, hkey);
    }
    case EX_BIT_NOT: {
        RewriteOutcome co = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.unary2.operand);
        if (co.is_const != 0 && co.result_type_id == TY_ID_I64) {
            int64_t nv = (int64_t)(~(uint64_t)co.const_value);
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                             make_lit_int(nv, 64, 1));
            return ast_rw_from_child(nid, orig_id, TY_ID_I64, nv, 1, 1, 1, -2, 1, 1, spans, 0, 0,
                                     co, hkey);
        }
        AstExpr inner_node = ast_expr_pool_get(expr_seg_ptrs, co.new_expr_id);
        if (inner_node.tag == EX_BIT_NOT) {
            return ast_rw_from_child(inner_node.u.unary2.operand, orig_id, co.result_type_id, 0, 1,
                                     0, co.is_pure, -2, 0, 0, spans, 0, 1, co, hkey);
        }
        if (co.changed != 0) {
            AstExpr ne;
            ne.tag = EX_BIT_NOT;
            ne.u.unary2.operand = co.new_expr_id;
            ne.u.unary2.aux = expr->u.unary2.aux;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_from_child(nid, orig_id, co.result_type_id, 0, 1, 0, co.is_pure, 0, 1, 0,
                                     spans, 0, 0, co, hkey);
        }
        return ast_rw_from_child(cur_id, orig_id, co.result_type_id, 0, span_ch, 0, co.is_pure, 0,
                                 0, 0, spans, 0, 0, co, hkey);
    }
    case EX_LOG_NOT: {
        RewriteOutcome co = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.unary1.operand);
        if (co.is_const != 0 && co.result_type_id == TY_ID_BOOL) {
            int32_t nv = co.const_value == 0 ? 1 : 0;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                             make_lit_bool(nv, 0));
            return ast_rw_from_child(nid, orig_id, TY_ID_BOOL, (int64_t)nv, 1, 1, 1, -2, 1, 1,
                                     spans, 0, 0, co, hkey);
        }
        AstExpr inner_node = ast_expr_pool_get(expr_seg_ptrs, co.new_expr_id);
        if (inner_node.tag == EX_LOG_NOT) {
            return ast_rw_from_child(inner_node.u.unary1.operand, orig_id, TY_ID_BOOL, 0, 1, 0,
                                     co.is_pure, -2, 0, 0, spans, 0, 1, co, hkey);
        }
        if (co.changed != 0) {
            AstExpr ne;
            ne.tag = EX_LOG_NOT;
            ne.u.unary1.operand = co.new_expr_id;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_from_child(nid, orig_id, TY_ID_BOOL, 0, 1, 0, co.is_pure, 0, 1, 0,
                                     spans, 0, 0, co, hkey);
        }
        return ast_rw_from_child(cur_id, orig_id, TY_ID_BOOL, 0, span_ch, 0, co.is_pure, 0, 0, 0,
                                 spans, 0, 0, co, hkey);
    }
    case EX_CAST: {
        RewriteOutcome co = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.cast_expr.operand);
        int64_t rt = ast_type_resolve_id(type_seg_ptrs, expr->u.cast_expr.target_type);
        if (co.result_type_id == rt) {
            return ast_rw_identity_from1(co, orig_id, rt, spans, hkey);
        }
        if (co.changed != 0) {
            AstExpr ne;
            ne.tag = EX_CAST;
            ne.u.cast_expr.operand = co.new_expr_id;
            ne.u.cast_expr.target_type = rt;
            ne.u.cast_expr.cast_kind = expr->u.cast_expr.cast_kind;
            ne.u.cast_expr.flags = expr->u.cast_expr.flags;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_from_child(nid, orig_id, rt, 0, 1, 0, co.is_pure, 0, 1, 0, spans, 0, 0,
                                     co, hkey);
        }
        return ast_rw_from_child(cur_id, orig_id, rt, 0, span_ch, 0, co.is_pure, 0, 0, 0, spans, 0,
                                 0, co, hkey);
    }
    case EX_TYPE_ANN: {
        RewriteOutcome co = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.unary2.operand);
        int64_t rt = ast_type_resolve_id(type_seg_ptrs, expr->u.unary2.aux);
        if (co.result_type_id == rt) {
            return ast_rw_identity_from1(co, orig_id, rt, spans, hkey);
        }
        if (co.changed != 0) {
            AstExpr ne;
            ne.tag = EX_TYPE_ANN;
            ne.u.unary2.operand = co.new_expr_id;
            ne.u.unary2.aux = rt;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_from_child(nid, orig_id, rt, 0, 1, 0, co.is_pure, 0, 1, 0, spans, 0, 0,
                                     co, hkey);
        }
        return ast_rw_from_child(cur_id, orig_id, rt, 0, span_ch, 0, co.is_pure, 0, 0, 0, spans, 0,
                                 0, co, hkey);
    }
    case EX_BORROW_SHARED: {
        RewriteOutcome co = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.unary2.operand);
        if (co.changed != 0) {
            AstExpr ne;
            ne.tag = EX_BORROW_SHARED;
            ne.u.unary2.operand = co.new_expr_id;
            ne.u.unary2.aux = expr->u.unary2.aux;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_from_child(nid, orig_id, TY_ID_REF_I64, 0, 1, 0, co.is_pure, 0, 1, 0,
                                     spans, 0, 0, co, hkey);
        }
        return ast_rw_from_child(cur_id, orig_id, TY_ID_REF_I64, 0, span_ch, 0, co.is_pure, 0, 0, 0,
                                 spans, 0, 0, co, hkey);
    }
    case EX_BORROW_MUT: {
        RewriteOutcome co = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.unary2.operand);
        if (co.changed != 0) {
            AstExpr ne;
            ne.tag = EX_BORROW_MUT;
            ne.u.unary2.operand = co.new_expr_id;
            ne.u.unary2.aux = expr->u.unary2.aux;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_from_child(nid, orig_id, TY_ID_REF_MUT_I64, 0, 1, 0, co.is_pure, 0, 1, 0,
                                     spans, 0, 0, co, hkey);
        }
        return ast_rw_from_child(cur_id, orig_id, TY_ID_REF_MUT_I64, 0, span_ch, 0, co.is_pure, 0,
                                 0, 0, spans, 0, 0, co, hkey);
    }
    case EX_DEREF: {
        RewriteOutcome co = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.unary_i32.operand);
        int64_t elem_ty = ast_type_deref_elem(type_seg_ptrs, co.result_type_id);
        if (co.changed != 0) {
            AstExpr ne;
            ne.tag = EX_DEREF;
            ne.u.unary_i32.operand = co.new_expr_id;
            ne.u.unary_i32.a = expr->u.unary_i32.a;
            ne.u.unary_i32.b = expr->u.unary_i32.b;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_from_child(nid, orig_id, elem_ty, 0, 1, 0, co.is_pure, 0, 1, 0, spans, 0,
                                     0, co, hkey);
        }
        return ast_rw_from_child(cur_id, orig_id, elem_ty, 0, span_ch, 0, co.is_pure, 0, 0, 0,
                                 spans, 0, 0, co, hkey);
    }
    case EX_BOX_ALLOC: {
        RewriteOutcome co = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.unary_i32.operand);
        if (co.changed != 0) {
            AstExpr ne;
            ne.tag = EX_BOX_ALLOC;
            ne.u.unary_i32.operand = co.new_expr_id;
            ne.u.unary_i32.a = expr->u.unary_i32.a;
            ne.u.unary_i32.b = expr->u.unary_i32.b;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_from_child(nid, orig_id, TY_ID_BOX_I64, 0, 1, 0, co.is_pure, 0, 1, 0,
                                     spans, 0, 0, co, hkey);
        }
        return ast_rw_from_child(cur_id, orig_id, TY_ID_BOX_I64, 0, span_ch, 0, co.is_pure, 0, 0, 0,
                                 spans, 0, 0, co, hkey);
    }
    case EX_FIELD_GET: {
        RewriteOutcome co = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.field_get.base);
        int64_t ft = ast_type_field_type(type_seg_ptrs, co.result_type_id,
                                         expr->u.field_get.field_idx);
        if (co.changed != 0) {
            AstExpr ne;
            ne.tag = EX_FIELD_GET;
            ne.u.field_get.base = co.new_expr_id;
            ne.u.field_get.field_idx = expr->u.field_get.field_idx;
            ne.u.field_get.field_hash = expr->u.field_get.field_hash;
            ne.u.field_get.cached_type = expr->u.field_get.cached_type;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_from_child(nid, orig_id, ft, 0, 1, 0, co.is_pure, 0, 1, 0, spans, 0, 0,
                                     co, hkey);
        }
        return ast_rw_from_child(cur_id, orig_id, ft, 0, span_ch, 0, co.is_pure, 0, 0, 0, spans, 0,
                                 0, co, hkey);
    }
    case EX_TUPLE_GET: {
        RewriteOutcome co = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.unary_i32.operand);
        int64_t et = ast_type_tuple_elem(type_seg_ptrs, co.result_type_id, expr->u.unary_i32.a);
        if (co.changed != 0) {
            AstExpr ne;
            ne.tag = EX_TUPLE_GET;
            ne.u.unary_i32.operand = co.new_expr_id;
            ne.u.unary_i32.a = expr->u.unary_i32.a;
            ne.u.unary_i32.b = expr->u.unary_i32.b;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_from_child(nid, orig_id, et, 0, 1, 0, co.is_pure, 0, 1, 0, spans, 0, 0,
                                     co, hkey);
        }
        return ast_rw_from_child(cur_id, orig_id, et, 0, span_ch, 0, co.is_pure, 0, 0, 0, spans, 0,
                                 0, co, hkey);
    }
    case EX_RETURN: {
        RewriteOutcome co = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.unary2.operand);
        if (co.changed != 0) {
            AstExpr ne;
            ne.tag = EX_RETURN;
            ne.u.unary2.operand = co.new_expr_id;
            ne.u.unary2.aux = expr->u.unary2.aux;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_from_child(nid, orig_id, TY_ID_NEVER, 0, 1, 0, 0, 0, 1, 0, spans, 0, 0,
                                     co, hkey);
        }
        return ast_rw_from_child(cur_id, orig_id, TY_ID_NEVER, 0, span_ch, 0, 0, 0, 0, 0, spans, 0,
                                 0, co, hkey);
    }
    case EX_ADD: {
        RewriteOutcome lo = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.binary.lhs);
        RewriteOutcome ro = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.binary.rhs);
        int64_t res_ty = lo.result_type_id == TY_ID_NEVER ? ro.result_type_id : lo.result_type_id;
        int32_t both_pure = (lo.is_pure != 0 && ro.is_pure != 0) ? 1 : 0;
        if (res_ty == TY_ID_I64 && lo.is_const != 0 && ro.is_const != 0) {
            int64_t nv = ast_wrap_add(lo.const_value, ro.const_value);
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                             make_lit_int(nv, 64, 1));
            return ast_rw_combine2(nid, orig_id, TY_ID_I64, nv, 1, 1, 1, -3, 1, 1, spans, 0, 0,
                                   lo, ro, hkey);
        }
        if (res_ty == TY_ID_I64 && ro.is_const != 0 && ro.const_value == 0) {
            return ast_rw_identity_from2(lo, ro, orig_id, res_ty, spans, 0, 1, hkey);
        }
        if (res_ty == TY_ID_I64 && lo.is_const != 0 && lo.const_value == 0) {
            return ast_rw_identity_from2(ro, lo, orig_id, res_ty, spans, 0, 1, hkey);
        }
        if (lo.changed != 0 || ro.changed != 0) {
            AstExpr ne;
            ne.tag = EX_ADD;
            ne.u.binary.lhs = lo.new_expr_id;
            ne.u.binary.rhs = ro.new_expr_id;
            ne.u.binary.mode = expr->u.binary.mode;
            ne.u.binary.flags = expr->u.binary.flags;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_combine2(nid, orig_id, res_ty, 0, 1, 0, both_pure, 0, 1, 0, spans, 0, 0,
                                   lo, ro, hkey);
        }
        return ast_rw_combine2(cur_id, orig_id, res_ty, 0, span_ch, 0, both_pure, 0, 0, 0, spans, 0,
                               0, lo, ro, hkey);
    }
    case EX_SUB: {
        RewriteOutcome lo = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.binary.lhs);
        RewriteOutcome ro = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.binary.rhs);
        int64_t res_ty = lo.result_type_id == TY_ID_NEVER ? ro.result_type_id : lo.result_type_id;
        int32_t both_pure = (lo.is_pure != 0 && ro.is_pure != 0) ? 1 : 0;
        if (res_ty == TY_ID_I64 && lo.is_const != 0 && ro.is_const != 0) {
            int64_t nv = ast_wrap_sub(lo.const_value, ro.const_value);
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                             make_lit_int(nv, 64, 1));
            return ast_rw_combine2(nid, orig_id, TY_ID_I64, nv, 1, 1, 1, -3, 1, 1, spans, 0, 0,
                                   lo, ro, hkey);
        }
        if (res_ty == TY_ID_I64 && ro.is_const != 0 && ro.const_value == 0) {
            return ast_rw_identity_from2(lo, ro, orig_id, res_ty, spans, 0, 1, hkey);
        }
        if (res_ty == TY_ID_I64 && lo.new_expr_id == ro.new_expr_id && both_pure != 0) {
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                             make_lit_int(0, 64, 1));
            return ast_rw_combine2(nid, orig_id, TY_ID_I64, 0, 1, 1, 1, -3, 1, 0, spans, 0, 1,
                                   lo, ro, hkey);
        }
        if (lo.changed != 0 || ro.changed != 0) {
            AstExpr ne;
            ne.tag = EX_SUB;
            ne.u.binary.lhs = lo.new_expr_id;
            ne.u.binary.rhs = ro.new_expr_id;
            ne.u.binary.mode = expr->u.binary.mode;
            ne.u.binary.flags = expr->u.binary.flags;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_combine2(nid, orig_id, res_ty, 0, 1, 0, both_pure, 0, 1, 0, spans, 0, 0,
                                   lo, ro, hkey);
        }
        return ast_rw_combine2(cur_id, orig_id, res_ty, 0, span_ch, 0, both_pure, 0, 0, 0, spans, 0,
                               0, lo, ro, hkey);
    }
    case EX_MUL: {
        RewriteOutcome lo = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.binary.lhs);
        RewriteOutcome ro = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.binary.rhs);
        int64_t res_ty = lo.result_type_id == TY_ID_NEVER ? ro.result_type_id : lo.result_type_id;
        int32_t both_pure = (lo.is_pure != 0 && ro.is_pure != 0) ? 1 : 0;
        if (res_ty == TY_ID_I64 && lo.is_const != 0 && ro.is_const != 0) {
            int64_t nv = ast_wrap_mul(lo.const_value, ro.const_value);
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                             make_lit_int(nv, 64, 1));
            return ast_rw_combine2(nid, orig_id, TY_ID_I64, nv, 1, 1, 1, -4, 1, 1, spans, 0, 0,
                                   lo, ro, hkey);
        }
        if (res_ty == TY_ID_I64 && ro.is_const != 0 && ro.const_value == 1) {
            return ast_rw_identity_from2(lo, ro, orig_id, res_ty, spans, 0, 1, hkey);
        }
        if (res_ty == TY_ID_I64 && lo.is_const != 0 && lo.const_value == 1) {
            return ast_rw_identity_from2(ro, lo, orig_id, res_ty, spans, 0, 1, hkey);
        }
        if (res_ty == TY_ID_I64 && ro.is_const != 0 && ro.const_value == 0 &&
            (ast_expr_effect_id(expr_seg_ptrs, lo.new_expr_id) & 1) != 0) {
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                             make_lit_int(0, 64, 1));
            return ast_rw_combine2(nid, orig_id, TY_ID_I64, 0, 1, 1, 1, -4, 1, 0, spans, 0, 1,
                                   lo, ro, hkey);
        }
        if (res_ty == TY_ID_I64 && lo.is_const != 0 && lo.const_value == 0 &&
            (ast_expr_effect_id(expr_seg_ptrs, ro.new_expr_id) & 1) != 0) {
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                             make_lit_int(0, 64, 1));
            return ast_rw_combine2(nid, orig_id, TY_ID_I64, 0, 1, 1, 1, -4, 1, 0, spans, 0, 1,
                                   lo, ro, hkey);
        }
        if (lo.changed != 0 || ro.changed != 0) {
            AstExpr ne;
            ne.tag = EX_MUL;
            ne.u.binary.lhs = lo.new_expr_id;
            ne.u.binary.rhs = ro.new_expr_id;
            ne.u.binary.mode = expr->u.binary.mode;
            ne.u.binary.flags = expr->u.binary.flags;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_combine2(nid, orig_id, res_ty, 0, 1, 0, both_pure, 0, 1, 0, spans, 0, 0,
                                   lo, ro, hkey);
        }
        return ast_rw_combine2(cur_id, orig_id, res_ty, 0, span_ch, 0, both_pure, 0, 0, 0, spans, 0,
                               0, lo, ro, hkey);
    }
    case EX_DIV_MOD: {
        RewriteOutcome lo = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.binary.lhs);
        RewriteOutcome ro = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.binary.rhs);
        int64_t res_ty = lo.result_type_id == TY_ID_NEVER ? ro.result_type_id : lo.result_type_id;
        bool safe_div = ro.const_value != 0 &&
                        (lo.const_value != (-9223372036854775807LL - 1LL) || ro.const_value != -1);
        if (res_ty == TY_ID_I64 && lo.is_const != 0 && ro.is_const != 0 && safe_div) {
            int64_t nv = expr->u.binary.mode == 0 ? (lo.const_value / ro.const_value)
                                                  : (lo.const_value % ro.const_value);
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                             make_lit_int(nv, 64, 1));
            return ast_rw_combine2(nid, orig_id, TY_ID_I64, nv, 1, 1, 1, -5, 1, 1, spans, 0, 0,
                                   lo, ro, hkey);
        }
        if (res_ty == TY_ID_I64 && expr->u.binary.mode == 0 && ro.is_const != 0 &&
            ro.const_value == 1) {
            return ast_rw_identity_from2(lo, ro, orig_id, res_ty, spans, 0, 1, hkey);
        }
        if (lo.changed != 0 || ro.changed != 0) {
            AstExpr ne;
            ne.tag = EX_DIV_MOD;
            ne.u.binary.lhs = lo.new_expr_id;
            ne.u.binary.rhs = ro.new_expr_id;
            ne.u.binary.mode = expr->u.binary.mode;
            ne.u.binary.flags = expr->u.binary.flags;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_combine2(nid, orig_id, res_ty, 0, 1, 0, 0, 0, 1, 0, spans, 0, 0,
                                   lo, ro, hkey);
        }
        return ast_rw_combine2(cur_id, orig_id, res_ty, 0, span_ch, 0, 0, 0, 0, 0, spans, 0, 0,
                               lo, ro, hkey);
    }
    case EX_BIT_OP: {
        RewriteOutcome lo = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.binary.lhs);
        RewriteOutcome ro = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.binary.rhs);
        int64_t res_ty = lo.result_type_id == TY_ID_NEVER ? ro.result_type_id : lo.result_type_id;
        int32_t both_pure = (lo.is_pure != 0 && ro.is_pure != 0) ? 1 : 0;
        int32_t op_code = expr->u.binary.mode;
        if (res_ty == TY_ID_I64 && lo.is_const != 0 && ro.is_const != 0) {
            int64_t nv = ast_rw_fold_bitop(op_code, lo.const_value, ro.const_value);
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                             make_lit_int(nv, 64, 1));
            return ast_rw_combine2(nid, orig_id, TY_ID_I64, nv, 1, 1, 1, -3, 1, 1, spans, 0, 0,
                                   lo, ro, hkey);
        }
        if (res_ty == TY_ID_I64 && ro.is_const != 0 && ro.const_value == 0 &&
            (op_code == 1 || op_code == 2 || op_code == 3 || op_code == 4)) {
            return ast_rw_identity_from2(lo, ro, orig_id, res_ty, spans, 0, 1, hkey);
        }
        if (res_ty == TY_ID_I64 && op_code == 0 && ro.is_const != 0 && ro.const_value == 0 &&
            lo.is_pure != 0) {
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                             make_lit_int(0, 64, 1));
            return ast_rw_combine2(nid, orig_id, TY_ID_I64, 0, 1, 1, 1, -3, 1, 0, spans, 0, 1,
                                   lo, ro, hkey);
        }
        if (lo.changed != 0 || ro.changed != 0) {
            AstExpr ne;
            ne.tag = EX_BIT_OP;
            ne.u.binary.lhs = lo.new_expr_id;
            ne.u.binary.rhs = ro.new_expr_id;
            ne.u.binary.mode = op_code;
            ne.u.binary.flags = expr->u.binary.flags;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_combine2(nid, orig_id, res_ty, 0, 1, 0, both_pure, 0, 1, 0, spans, 0, 0,
                                   lo, ro, hkey);
        }
        return ast_rw_combine2(cur_id, orig_id, res_ty, 0, span_ch, 0, both_pure, 0, 0, 0, spans, 0,
                               0, lo, ro, hkey);
    }
    case EX_CMP_OP: {
        RewriteOutcome lo = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.binary.lhs);
        RewriteOutcome ro = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.binary.rhs);
        int32_t both_pure = (lo.is_pure != 0 && ro.is_pure != 0) ? 1 : 0;
        if (lo.result_type_id == TY_ID_I64 && lo.is_const != 0 && ro.is_const != 0) {
            int32_t bv = ast_rw_fold_cmp(expr->u.binary.mode, lo.const_value, ro.const_value);
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                             make_lit_bool(bv, 0));
            return ast_rw_combine2(nid, orig_id, TY_ID_BOOL, (int64_t)bv, 1, 1, 1, -3, 1, 1, spans,
                                   0, 0, lo, ro, hkey);
        }
        if (lo.changed != 0 || ro.changed != 0) {
            AstExpr ne;
            ne.tag = EX_CMP_OP;
            ne.u.binary.lhs = lo.new_expr_id;
            ne.u.binary.rhs = ro.new_expr_id;
            ne.u.binary.mode = expr->u.binary.mode;
            ne.u.binary.flags = expr->u.binary.flags;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_combine2(nid, orig_id, TY_ID_BOOL, 0, 1, 0, both_pure, 0, 1, 0, spans, 0,
                                   0, lo, ro, hkey);
        }
        return ast_rw_combine2(cur_id, orig_id, TY_ID_BOOL, 0, span_ch, 0, both_pure, 0, 0, 0,
                               spans, 0, 0, lo, ro, hkey);
    }
    case EX_LOG_AND: {
        RewriteOutcome lo = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.binary_plain.lhs);
        if (lo.is_const != 0 && lo.const_value == 0) {
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                             make_lit_bool(0, 0));
            return ast_rw_from_child(nid, orig_id, TY_ID_BOOL, 0, 1, 1, 1, -3, 1, 1, spans, 1, 0,
                                     lo, hkey);
        }
        RewriteOutcome ro = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.binary_plain.rhs);
        int32_t both_pure = (lo.is_pure != 0 && ro.is_pure != 0) ? 1 : 0;
        if (lo.is_const != 0 && lo.const_value != 0) {
            return ast_rw_identity_from2(ro, lo, orig_id, TY_ID_BOOL, spans, 0, 1, hkey);
        }
        if (lo.changed != 0 || ro.changed != 0) {
            AstExpr ne;
            ne.tag = EX_LOG_AND;
            ne.u.binary_plain.lhs = lo.new_expr_id;
            ne.u.binary_plain.rhs = ro.new_expr_id;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_combine2(nid, orig_id, TY_ID_BOOL, 0, 1, 0, both_pure, 0, 1, 0, spans, 0,
                                   0, lo, ro, hkey);
        }
        return ast_rw_combine2(cur_id, orig_id, TY_ID_BOOL, 0, span_ch, 0, both_pure, 0, 0, 0,
                               spans, 0, 0, lo, ro, hkey);
    }
    case EX_LOG_OR: {
        RewriteOutcome lo = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.binary_plain.lhs);
        if (lo.is_const != 0 && lo.const_value != 0) {
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                             make_lit_bool(1, 0));
            return ast_rw_from_child(nid, orig_id, TY_ID_BOOL, 1, 1, 1, 1, -3, 1, 1, spans, 1, 0,
                                     lo, hkey);
        }
        RewriteOutcome ro = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.binary_plain.rhs);
        int32_t both_pure = (lo.is_pure != 0 && ro.is_pure != 0) ? 1 : 0;
        if (lo.is_const != 0 && lo.const_value == 0) {
            return ast_rw_identity_from2(ro, lo, orig_id, TY_ID_BOOL, spans, 0, 1, hkey);
        }
        if (lo.changed != 0 || ro.changed != 0) {
            AstExpr ne;
            ne.tag = EX_LOG_OR;
            ne.u.binary_plain.lhs = lo.new_expr_id;
            ne.u.binary_plain.rhs = ro.new_expr_id;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_combine2(nid, orig_id, TY_ID_BOOL, 0, 1, 0, both_pure, 0, 1, 0, spans, 0,
                                   0, lo, ro, hkey);
        }
        return ast_rw_combine2(cur_id, orig_id, TY_ID_BOOL, 0, span_ch, 0, both_pure, 0, 0, 0,
                               spans, 0, 0, lo, ro, hkey);
    }
    case EX_INDEX_GET: {
        RewriteOutcome ao = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.binary.lhs);
        RewriteOutcome io_res = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                               type_seg_ptrs, bindings, rw_cache, env, expr->u.binary.rhs);
        int64_t elem_ty = ast_type_index_elem(type_seg_ptrs, ao.result_type_id);
        int32_t both_pure = (ao.is_pure != 0 && io_res.is_pure != 0) ? 1 : 0;
        if (ao.changed != 0 || io_res.changed != 0) {
            AstExpr ne;
            ne.tag = EX_INDEX_GET;
            ne.u.binary.lhs = ao.new_expr_id;
            ne.u.binary.rhs = io_res.new_expr_id;
            ne.u.binary.mode = expr->u.binary.mode;
            ne.u.binary.flags = expr->u.binary.flags;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_combine2(nid, orig_id, elem_ty, 0, 1, 0, both_pure, 0, 1, 0, spans, 0, 0,
                                   ao, io_res, hkey);
        }
        return ast_rw_combine2(cur_id, orig_id, elem_ty, 0, span_ch, 0, both_pure, 0, 0, 0, spans,
                               0, 0, ao, io_res, hkey);
    }
    case EX_ASSIGN: {
        RewriteOutcome lo = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.binary.lhs);
        RewriteOutcome ro = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.binary.rhs);
        if (lo.changed != 0 || ro.changed != 0) {
            AstExpr ne;
            ne.tag = EX_ASSIGN;
            ne.u.binary.lhs = lo.new_expr_id;
            ne.u.binary.rhs = ro.new_expr_id;
            ne.u.binary.mode = expr->u.binary.mode;
            ne.u.binary.flags = expr->u.binary.flags;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_combine2(nid, orig_id, TY_ID_UNIT, 0, 1, 0, 0, 0, 1, 0, spans, 0, 0,
                                   lo, ro, hkey);
        }
        return ast_rw_combine2(cur_id, orig_id, TY_ID_UNIT, 0, span_ch, 0, 0, 0, 0, 0, spans, 0, 0,
                               lo, ro, hkey);
    }
    case EX_LET_BIND: {
        int64_t sym = expr->u.quad.a;
        RewriteOutcome io_res = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                               type_seg_ptrs, bindings, rw_cache, env, expr->u.quad.b);
        int64_t ra = ast_type_resolve_id(type_seg_ptrs, expr->u.quad.d);
        int64_t saved_bind_count = pool->binding_count;
        int32_t bkind = (io_res.is_const != 0 && ra == TY_ID_I64) ? BIND_KIND_CONST
                                                                  : BIND_KIND_LOCAL;
        ResolvedBinding nb;
        nb.sym_id = sym;
        nb.type_id = ra;
        nb.def_expr_id = io_res.new_expr_id;
        nb.const_val = io_res.const_value;
        nb.scope_depth = (int32_t)(env.scope_depth + 1);
        nb.slot_idx = (int32_t)saved_bind_count;
        nb.binding_kind = bkind;
        nb.mut_flags = 0;
        nb.use_count = 0;
        nb.hash_tag = hkey;
        int64_t new_cnt = (pool->binding_count < pool->binding_cap)
                              ? (ast_bind_push(pool, bindings, nb) + 1)
                              : pool->binding_count;
        TypeEnvView child_env;
        if (bkind == BIND_KIND_CONST) {
            child_env = env;
            child_env.scope_depth = env.scope_depth + 1;
            child_env.binding_count = new_cnt;
            child_env.flags = env.flags | 8ULL;
            child_env.env_hash = ast_mix(env.env_hash, (uint64_t)sym);
            for (int64_t i = 0; i < 4; i++) {
                if (child_env.fast_syms[i] == sym) {
                    child_env.fast_syms[i] = -1;
                }
            }
        } else {
            child_env = ast_env_push_local(env, sym, ra, new_cnt);
        }
        RewriteOutcome bo = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, child_env, expr->u.quad.c);
        int32_t both_pure = (io_res.is_pure != 0 && bo.is_pure != 0) ? 1 : 0;
        pool->binding_count = saved_bind_count;
        if (io_res.changed != 0 || bo.changed != 0) {
            AstExpr ne;
            ne.tag = EX_LET_BIND;
            ne.u.quad.a = sym;
            ne.u.quad.b = io_res.new_expr_id;
            ne.u.quad.c = bo.new_expr_id;
            ne.u.quad.d = ra;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_combine2(nid, orig_id, bo.result_type_id, bo.const_value, 1, 0,
                                   both_pure, 0, 1, 0, spans, 0, 0, io_res, bo, hkey);
        }
        return ast_rw_combine2(cur_id, orig_id, bo.result_type_id, 0, span_ch, 0, both_pure, 0, 0,
                               0, spans, 0, 0, io_res, bo, hkey);
    }
    case EX_IF: {
        RewriteOutcome co = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.quad.a);
        int64_t rm = ast_type_resolve_id(type_seg_ptrs, expr->u.quad.d);
        if (co.is_const != 0) {
            int64_t taken_id = co.const_value != 0 ? expr->u.quad.b : expr->u.quad.c;
            RewriteOutcome to = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                               type_seg_ptrs, bindings, rw_cache, env, taken_id);
            return ast_rw_identity_from2(to, co, orig_id,
                                         to.result_type_id == TY_ID_NEVER ? rm : to.result_type_id,
                                         spans, 1, 0, hkey);
        }
        RewriteOutcome to = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.quad.b);
        RewriteOutcome eo = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.quad.c);
        int32_t br_pure = (to.is_pure != 0 && eo.is_pure != 0) ? 1 : 0;
        int32_t all_pure = (co.is_pure != 0 && br_pure != 0) ? 1 : 0;
        RewriteOutcome bcomb = ast_rw_combine2(to.new_expr_id, orig_id, rm, 0,
                                               (to.changed != 0 || eo.changed != 0) ? 1 : 0, 0,
                                               br_pure, 0, 0, 0, 0, 0, 0, to, eo, hkey);
        if (co.changed != 0 || bcomb.changed != 0) {
            AstExpr ne;
            ne.tag = EX_IF;
            ne.u.quad.a = co.new_expr_id;
            ne.u.quad.b = to.new_expr_id;
            ne.u.quad.c = eo.new_expr_id;
            ne.u.quad.d = rm;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_combine2(nid, orig_id, rm, 0, 1, 0, all_pure, 0, 1, 0, spans, 0, 0,
                                   co, bcomb, hkey);
        }
        return ast_rw_combine2(cur_id, orig_id, rm, 0, span_ch, 0, all_pure, 0, 0, 0, spans, 0, 0,
                               co, bcomb, hkey);
    }
    case EX_SEQ2: {
        RewriteOutcome fo = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.binary.lhs);
        RewriteOutcome so = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.binary.rhs);
        int64_t fst_eff = ast_expr_effect_id(expr_seg_ptrs, fo.new_expr_id);
        if ((fst_eff & 1) != 0) {
            return ast_rw_identity_from2(so, fo, orig_id, so.result_type_id, spans, 0, 1, hkey);
        }
        if (fo.changed != 0 || so.changed != 0) {
            AstExpr ne;
            ne.tag = EX_SEQ2;
            ne.u.binary.lhs = fo.new_expr_id;
            ne.u.binary.rhs = so.new_expr_id;
            ne.u.binary.mode = expr->u.binary.mode;
            ne.u.binary.flags = expr->u.binary.flags;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_combine2(nid, orig_id, so.result_type_id, 0, 1, 0, 0, 0, 1, 0, spans, 0,
                                   0, fo, so, hkey);
        }
        return ast_rw_combine2(cur_id, orig_id, so.result_type_id, 0, span_ch, 0, 0, 0, 0, 0,
                               spans, 0, 0, fo, so, hkey);
    }
    case EX_WHILE: {
        RewriteOutcome co = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.binary.lhs);
        if (co.is_const != 0 && co.const_value == 0) {
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                             make_lit_unit(0, 0));
            return ast_rw_from_child(nid, orig_id, TY_ID_UNIT, 0, 1, 1, 1, -5, 1, 0, spans, 1, 0,
                                     co, hkey);
        }
        TypeEnvView loop_env = ast_env_enter_loop(env);
        RewriteOutcome bo = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, loop_env, expr->u.binary.rhs);
        if (co.changed != 0 || bo.changed != 0) {
            AstExpr ne;
            ne.tag = EX_WHILE;
            ne.u.binary.lhs = co.new_expr_id;
            ne.u.binary.rhs = bo.new_expr_id;
            ne.u.binary.mode = expr->u.binary.mode;
            ne.u.binary.flags = expr->u.binary.flags;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_combine2(nid, orig_id, TY_ID_UNIT, 0, 1, 0, 0, 0, 1, 0, spans, 0, 0,
                                   co, bo, hkey);
        }
        return ast_rw_combine2(cur_id, orig_id, TY_ID_UNIT, 0, span_ch, 0, 0, 0, 0, 0, spans, 0, 0,
                               co, bo, hkey);
    }
    case EX_CALL_DIRECT: {
        RewriteOutcome o0 = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.quad.b);
        RewriteOutcome o1 = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.quad.c);
        int64_t rt = ast_type_resolve_id(type_seg_ptrs, expr->u.quad.d);
        if (o0.changed != 0 || o1.changed != 0) {
            AstExpr ne;
            ne.tag = EX_CALL_DIRECT;
            ne.u.quad.a = expr->u.quad.a;
            ne.u.quad.b = o0.new_expr_id;
            ne.u.quad.c = o1.new_expr_id;
            ne.u.quad.d = rt;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_combine2(nid, orig_id, rt, 0, 1, 0, 0, 0, 1, 0, spans, 0, 0, o0, o1,
                                   hkey);
        }
        return ast_rw_combine2(cur_id, orig_id, rt, 0, span_ch, 0, 0, 0, 0, 0, spans, 0, 0,
                               o0, o1, hkey);
    }
    case EX_CALL_INDIRECT: {
        RewriteOutcome of = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.quad.a);
        RewriteOutcome o0 = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.quad.b);
        RewriteOutcome o1 = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.quad.c);
        int64_t rt = ast_type_fn_part(type_seg_ptrs, of.result_type_id, 2);
        RewriteOutcome acomb = ast_rw_combine2(o0.new_expr_id, orig_id, rt, 0,
                                               (o0.changed != 0 || o1.changed != 0) ? 1 : 0, 0, 0,
                                               0, 0, 0, 0, 0, 0, o0, o1, hkey);
        if (of.changed != 0 || acomb.changed != 0) {
            AstExpr ne;
            ne.tag = EX_CALL_INDIRECT;
            ne.u.quad.a = of.new_expr_id;
            ne.u.quad.b = o0.new_expr_id;
            ne.u.quad.c = o1.new_expr_id;
            ne.u.quad.d = expr->u.quad.d;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_combine2(nid, orig_id, rt, 0, 1, 0, 0, 0, 1, 0, spans, 0, 0, of, acomb,
                                   hkey);
        }
        return ast_rw_combine2(cur_id, orig_id, rt, 0, span_ch, 0, 0, 0, 0, 0, spans, 0, 0,
                               of, acomb, hkey);
    }
    case EX_STRUCT_INIT: {
        RewriteOutcome o0 = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.quad.b);
        RewriteOutcome o1 = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.quad.c);
        int64_t rt = ast_type_resolve_id(type_seg_ptrs, expr->u.quad.d);
        int32_t both_pure = (o0.is_pure != 0 && o1.is_pure != 0) ? 1 : 0;
        if (o0.changed != 0 || o1.changed != 0) {
            AstExpr ne;
            ne.tag = EX_STRUCT_INIT;
            ne.u.quad.a = expr->u.quad.a;
            ne.u.quad.b = o0.new_expr_id;
            ne.u.quad.c = o1.new_expr_id;
            ne.u.quad.d = rt;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_combine2(nid, orig_id, rt, 0, 1, 0, both_pure, 0, 1, 0, spans, 0, 0,
                                   o0, o1, hkey);
        }
        return ast_rw_combine2(cur_id, orig_id, rt, 0, span_ch, 0, both_pure, 0, 0, 0, spans, 0, 0,
                               o0, o1, hkey);
    }
    case EX_MATCH2: {
        RewriteOutcome os = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, env, expr->u.quad.a);
        TypeEnvView arm_env = ast_env_push_local(env, 900 + expr->u.quad.d, TY_ID_I64,
                                                 env.binding_count);
        RewriteOutcome o0 = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, arm_env, expr->u.quad.b);
        RewriteOutcome o1 = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                           type_seg_ptrs, bindings, rw_cache, arm_env, expr->u.quad.c);
        int64_t rt = o0.result_type_id == TY_ID_NEVER ? o1.result_type_id : o0.result_type_id;
        int32_t arms_pure = (o0.is_pure != 0 && o1.is_pure != 0) ? 1 : 0;
        int32_t all_pure = (os.is_pure != 0 && arms_pure != 0) ? 1 : 0;
        RewriteOutcome acomb = ast_rw_combine2(o0.new_expr_id, orig_id, rt, 0,
                                               (o0.changed != 0 || o1.changed != 0) ? 1 : 0, 0,
                                               arms_pure, 0, 0, 0, 0, 0, 0, o0, o1, hkey);
        if (os.changed != 0 || acomb.changed != 0) {
            AstExpr ne;
            ne.tag = EX_MATCH2;
            ne.u.quad.a = os.new_expr_id;
            ne.u.quad.b = o0.new_expr_id;
            ne.u.quad.c = o1.new_expr_id;
            ne.u.quad.d = expr->u.quad.d;
            int64_t nid = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ne);
            return ast_rw_combine2(nid, orig_id, rt, 0, 1, 0, all_pure, 0, 1, 0, spans, 0, 0,
                                   os, acomb, hkey);
        }
        return ast_rw_combine2(cur_id, orig_id, rt, 0, span_ch, 0, all_pure, 0, 0, 0, spans, 0, 0,
                               os, acomb, hkey);
    }
    default:
        ast_fail("ast_pool_typecheck: invalid AstExpr tag in rewrite");
        return ast_rw_make_leaf(cur_id, orig_id, TY_ID_NEVER, 0, 0, 0, 0, 0, 0, 0, 0,
                                ast_make_empty_binding(), hkey);
    }
}

static RewriteOutcome ast_rw_expr_id(PoolState *pool, int64_t *expr_seg_bases,
                                     AstExpr **expr_seg_ptrs, AstExpr *expr_nodes,
                                     AstType *const *type_seg_ptrs, ResolvedBinding *bindings,
                                     RewriteOutcome *rw_cache, TypeEnvView env, int64_t expr_id) {
    int64_t slot = expr_id & 63;
    RewriteOutcome cached = rw_cache[slot];
    if (cached.orig_expr_id == expr_id && cached.is_pure != 0) {
        cached.cse_hits += 1;
        return cached;
    }
    int64_t cur_id = expr_id;
    AstExpr cur_expr = ast_expr_pool_get(expr_seg_ptrs, cur_id);
    int64_t spans = 0;
    while (spans < 16) {
        if (cur_expr.tag == EX_SPANNED) {
            cur_id = cur_expr.u.spanned.inner_id;
            cur_expr = ast_expr_pool_get(expr_seg_ptrs, cur_id);
            spans += 1;
        } else {
            break;
        }
    }
    if (spans >= 16) {
        ast_fail("ast_pool_typecheck: cyclic span during rewrite");
    }
    RewriteOutcome res = ast_rw_expr_node(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                          type_seg_ptrs, bindings, rw_cache, env, cur_id, expr_id,
                                          spans, &cur_expr);
    if (res.is_pure != 0) {
        rw_cache[slot] = res;
    }
    return res;
}

static uint64_t ast_pool_rand(PoolState *pool) {
    uint64_t r = ast_next_rng(pool->rng);
    pool->rng = r;
    return r;
}

static int64_t ast_maybe_wrap_span(PoolState *pool, int64_t *expr_seg_bases,
                                   AstExpr **expr_seg_ptrs, AstExpr *expr_nodes,
                                   int64_t id, int64_t aux_ty) {
    uint64_t r = ast_pool_rand(pool);
    uint64_t roll = (r >> 16) & 15ULL;
    if (roll < 4ULL) {
        int32_t lo = (int32_t)((r >> 24) & 65535ULL);
        AstExpr s;
        s.tag = EX_SPANNED;
        s.u.spanned.inner_id = id;
        s.u.spanned.span_lo = lo;
        s.u.spanned.span_hi = lo + 12;
        s.u.spanned.file_id = 1;
        s.u.spanned.flags = 0;
        s.u.spanned.aux_type = aux_ty;
        int64_t s1 = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, s);
        if (roll == 0ULL) {
            AstExpr s2;
            s2.tag = EX_SPANNED;
            s2.u.spanned.inner_id = s1;
            s2.u.spanned.span_lo = lo;
            s2.u.spanned.span_hi = lo + 24;
            s2.u.spanned.file_id = 1;
            s2.u.spanned.flags = 1;
            s2.u.spanned.aux_type = aux_ty;
            return ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, s2);
        }
        return s1;
    }
    return id;
}

static AstType make_prim_type(AstTypeTag tag, int32_t flags, int32_t align_hint) {
    AstType t;
    t.tag = tag;
    t.u.prim.flags = flags;
    t.u.prim.align_hint = align_hint;
    return t;
}

static AstType make_spanned_type(int64_t inner_id, int32_t lo, int32_t hi,
                                 int32_t file_id, int32_t flags, int64_t cached) {
    AstType t;
    t.tag = TY_SPANNED;
    t.u.spanned.inner_id = inner_id;
    t.u.spanned.span_lo = lo;
    t.u.spanned.span_hi = hi;
    t.u.spanned.file_id = file_id;
    t.u.spanned.flags = flags;
    t.u.spanned.cached_norm = cached;
    return t;
}

static void ast_init_types(PoolState *pool, int64_t *type_seg_bases, AstType **type_seg_ptrs,
                           AstType *type_nodes) {
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes, make_prim_type(TY_I64, 0, 8));
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes, make_prim_type(TY_I32, 0, 4));
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes, make_prim_type(TY_I16, 0, 2));
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes, make_prim_type(TY_I8, 0, 1));
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes, make_prim_type(TY_U64, 0, 8));
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes, make_prim_type(TY_U32, 0, 4));
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes, make_prim_type(TY_U8, 0, 1));
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes, make_prim_type(TY_F64, 0, 8));
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes, make_prim_type(TY_F32, 0, 4));
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes, make_prim_type(TY_BOOL, 0, 1));
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes, make_prim_type(TY_CHAR, 0, 4));
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes, make_prim_type(TY_UNIT, 0, 1));
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes, make_prim_type(TY_STRING, 0, 1));
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes, make_prim_type(TY_NEVER, 0, 0));

    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes,
                             make_spanned_type(TY_ID_I64, 10, 13, 1, 0, TY_ID_I64));
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes,
                             make_spanned_type(TY_ID_BOOL, 20, 24, 1, 0, TY_ID_BOOL));
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes,
                             make_spanned_type(TY_ID_U64, 30, 33, 1, 0, TY_ID_U64));
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes,
                             make_spanned_type(TY_ID_F64, 40, 43, 1, 0, TY_ID_F64));
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes,
                             make_spanned_type(TY_ID_UNIT, 50, 54, 1, 0, TY_ID_UNIT));

    AstType t;
    t.tag = TY_ALIAS;
    t.u.alias.alias_id = 1;
    t.u.alias.target_id = TY_ID_SPANNED_I64;
    t.u.alias.arg0_id = 0;
    t.u.alias.flags = 0;
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes, t);

    t.u.alias.alias_id = 2;
    t.u.alias.target_id = TY_ID_SPANNED_BOOL;
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes, t);

    t.tag = TY_REF;
    t.u.ref_ty.inner_id = TY_ID_I64;
    t.u.ref_ty.lifetime_id = 1;
    t.u.ref_ty.is_mut = 0;
    t.u.ref_ty.flags = 0;
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes, t);

    t.u.ref_ty.is_mut = 1;
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes, t);

    t.tag = TY_PTR;
    t.u.ptr_ty.inner_id = TY_ID_I64;
    t.u.ptr_ty.is_mut = 0;
    t.u.ptr_ty.nullable = 1;
    t.u.ptr_ty.flags = 0;
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes, t);

    t.tag = TY_BOX;
    t.u.box_ty.inner_id = TY_ID_I64;
    t.u.box_ty.arena_id = 0;
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes, t);

    t.tag = TY_SLICE;
    t.u.slice_ty.elem_id = TY_ID_I64;
    t.u.slice_ty.is_mut = 0;
    t.u.slice_ty.flags = 0;
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes, t);

    t.tag = TY_ARRAY;
    t.u.array_ty.elem_id = TY_ID_I64;
    t.u.array_ty.elem_count = 16;
    t.u.array_ty.elem_stride = 8;
    t.u.array_ty.flags = 0;
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes, t);

    t.tag = TY_TUPLE2;
    t.u.tuple2.fst_id = TY_ID_I64;
    t.u.tuple2.snd_id = TY_ID_BOOL;
    t.u.tuple2.size_cache = 16;
    t.u.tuple2.align_cache = 8;
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes, t);

    t.u.tuple2.snd_id = TY_ID_I64;
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes, t);

    t.tag = TY_FN2;
    t.u.fn2.arg0_id = TY_ID_I64;
    t.u.fn2.arg1_id = TY_ID_I64;
    t.u.fn2.ret_id = TY_ID_I64;
    t.u.fn2.abi_flags = 0;
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes, t);

    t.u.fn2.arg1_id = TY_ID_BOOL;
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes, t);

    t.tag = TY_STRUCT;
    t.u.struct_ty.struct_id = 1;
    t.u.struct_ty.field0_type = TY_ID_I64;
    t.u.struct_ty.field1_type = TY_ID_U64;
    t.u.struct_ty.repr_flags = 0;
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes, t);

    t.u.struct_ty.struct_id = 2;
    t.u.struct_ty.field1_type = TY_ID_BOOL;
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes, t);

    t.tag = TY_ENUM;
    t.u.enum_ty.enum_id = 1;
    t.u.enum_ty.payload_type = TY_ID_I64;
    t.u.enum_ty.variant_count = 2;
    t.u.enum_ty.repr_flags = 0;
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes, t);

    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes,
                             make_spanned_type(TY_ID_STRUCT_PAIR, 60, 70, 1, 0, TY_ID_STRUCT_PAIR));
    (void)ast_type_pool_push(
        pool, type_seg_bases, type_seg_ptrs, type_nodes,
        make_spanned_type(TY_ID_TUPLE_I64_I64, 70, 80, 1, 0, TY_ID_TUPLE_I64_I64));
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes,
                             make_spanned_type(TY_ID_ARRAY_I64, 80, 90, 1, 0, TY_ID_ARRAY_I64));
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes,
                             make_spanned_type(TY_ID_FN_II_I, 90, 100, 1, 0, TY_ID_FN_II_I));
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes,
                             make_spanned_type(TY_ID_REF_I64, 100, 110, 1, 0, TY_ID_REF_I64));
    (void)ast_type_pool_push(pool, type_seg_bases, type_seg_ptrs, type_nodes,
                             make_spanned_type(TY_ID_SPANNED_I64, 110, 120, 1, 1, TY_ID_I64));
}

static ResolvedBinding make_global_bind(int64_t sym, int64_t tid, int64_t cval,
                                        int32_t slot, int32_t kind, int32_t mut_f,
                                        uint64_t htag) {
    ResolvedBinding b;
    b.sym_id = sym;
    b.type_id = tid;
    b.def_expr_id = -1;
    b.const_val = cval;
    b.scope_depth = 0;
    b.slot_idx = slot;
    b.binding_kind = kind;
    b.mut_flags = mut_f;
    b.use_count = 0;
    b.hash_tag = htag;
    return b;
}

static void ast_init_globals(PoolState *pool, ResolvedBinding *bindings) {
    (void)ast_bind_push(pool, bindings, make_global_bind(10, TY_ID_I64, 0, 0, BIND_KIND_GLOBAL, 1, 101ULL));
    (void)ast_bind_push(pool, bindings, make_global_bind(11, TY_ID_I64, 7, 1, BIND_KIND_CONST, 0, 102ULL));
    (void)ast_bind_push(pool, bindings, make_global_bind(12, TY_ID_U64, 19, 2, BIND_KIND_GLOBAL, 0, 103ULL));
    (void)ast_bind_push(pool, bindings, make_global_bind(13, TY_ID_BOOL, 1, 3, BIND_KIND_GLOBAL, 0, 104ULL));
    (void)ast_bind_push(pool, bindings, make_global_bind(14, TY_ID_F64, 0, 4, BIND_KIND_GLOBAL, 0, 105ULL));
    (void)ast_bind_push(pool, bindings, make_global_bind(15, TY_ID_ARRAY_I64, 0, 5, BIND_KIND_GLOBAL, 0, 106ULL));
    (void)ast_bind_push(pool, bindings, make_global_bind(16, TY_ID_SLICE_I64, 0, 6, BIND_KIND_GLOBAL, 0, 107ULL));
    (void)ast_bind_push(pool, bindings, make_global_bind(17, TY_ID_TUPLE_I64_I64, 0, 7, BIND_KIND_GLOBAL, 0, 108ULL));
    (void)ast_bind_push(pool, bindings, make_global_bind(18, TY_ID_STRUCT_PAIR, 0, 8, BIND_KIND_GLOBAL, 0, 109ULL));
    (void)ast_bind_push(pool, bindings, make_global_bind(19, TY_ID_FN_II_I, 0, 9, BIND_KIND_FN, 0, 110ULL));
    (void)ast_bind_push(pool, bindings, make_global_bind(20, TY_ID_FN_IB_I, 0, 10, BIND_KIND_FN, 0, 111ULL));
    (void)ast_bind_push(pool, bindings, make_global_bind(21, TY_ID_I64, 0, 11, BIND_KIND_CONST, 0, 112ULL));
    (void)ast_bind_push(pool, bindings, make_global_bind(22, TY_ID_I64, 1, 12, BIND_KIND_CONST, 0, 113ULL));
    (void)ast_bind_push(pool, bindings, make_global_bind(23, TY_ID_ENUM_OPT, 0, 13, BIND_KIND_GLOBAL, 0, 114ULL));
    (void)ast_bind_push(pool, bindings, make_global_bind(24, TY_ID_REF_I64, 0, 14, BIND_KIND_GLOBAL, 0, 115ULL));
    (void)ast_bind_push(pool, bindings, make_global_bind(25, TY_ID_BOX_I64, 0, 15, BIND_KIND_GLOBAL, 0, 116ULL));
    (void)ast_bind_push(pool, bindings, make_global_bind(26, TY_ID_STRUCT_NODE, 0, 16, BIND_KIND_GLOBAL, 0, 117ULL));
    (void)ast_bind_push(pool, bindings, make_global_bind(27, TY_ID_TUPLE_I64_BOOL, 0, 17, BIND_KIND_GLOBAL, 0, 118ULL));
}

static AstExpr make_var(AstExprTag tag, int32_t slot, int32_t sdepth, int64_t sym, int64_t cached) {
    AstExpr e;
    e.tag = tag;
    e.u.var_ref.slot = slot;
    e.u.var_ref.scope_depth = sdepth;
    e.u.var_ref.sym_id = sym;
    e.u.var_ref.cached_type = cached;
    return e;
}

static int64_t ast_gen_leaf(PoolState *pool, int64_t *expr_seg_bases, AstExpr **expr_seg_ptrs,
                            AstExpr *expr_nodes, int64_t target_ty, int64_t loop_depth,
                            int64_t p0_sym, int64_t p1_sym, int64_t p1_ty, int64_t local_sym) {
    uint64_t r = ast_pool_rand(pool);
    int64_t pick = (int64_t)((r >> 8) & 15ULL);
    AstExpr node;

    if (target_ty == TY_ID_I64) {
        if (pick == 0) {
            node = make_lit_int(0, 64, 1);
        } else if (pick == 1) {
            node = make_lit_int(1, 64, 1);
        } else if (pick < 6) {
            node = make_lit_int((int64_t)(((r >> 16) & 63ULL) - 16ULL), 64, 1);
        } else if (pick < 8) {
            node = make_var(EX_PARAM_VAR, 0, 0, p0_sym, TY_ID_I64);
        } else if (pick < 10 && local_sym > 0) {
            node = make_var(EX_LOCAL_VAR, 0, 2, local_sym, TY_ID_I64);
        } else if (pick == 10) {
            node = make_var(EX_GLOBAL_VAR, 0, 0, 10, TY_ID_I64);
        } else if (pick == 11) {
            node = make_var(EX_GLOBAL_VAR, 1, 1, 11, TY_ID_I64);
        } else if (pick == 12) {
            node.tag = EX_CONST_REF;
            node.u.const_ref.const_id = 1;
            node.u.const_ref.kind = 0;
            node.u.const_ref.value = (int64_t)((r >> 24) & 31ULL);
            node.u.const_ref.type_id = TY_ID_I64;
        } else if (pick == 13) {
            node.tag = EX_SIZE_OF_TYPE;
            node.u.size_of.type_id = (int64_t)((r >> 20) % 40ULL);
            node.u.size_of.align_mode = (int32_t)(r & 1ULL);
            node.u.size_of.flags = 0;
        } else if (pick == 14) {
            node.tag = EX_WILDCARD;
            node.u.wildcard.hint_type = TY_ID_I64;
            node.u.wildcard.flags = 0;
        } else {
            node = make_var(EX_GLOBAL_VAR, 11, 1, 21, TY_ID_I64);
        }
    } else if (target_ty == TY_ID_BOOL) {
        if (pick < 4) {
            node = make_lit_bool(1, 0);
        } else if (pick < 8) {
            node = make_lit_bool(0, 0);
        } else if (pick < 11 && p1_ty == TY_ID_BOOL) {
            node = make_var(EX_PARAM_VAR, 1, 0, p1_sym, TY_ID_BOOL);
        } else if (pick < 14) {
            node = make_var(EX_GLOBAL_VAR, 3, 0, 13, TY_ID_BOOL);
        } else {
            node.tag = EX_WILDCARD;
            node.u.wildcard.hint_type = TY_ID_BOOL;
            node.u.wildcard.flags = 0;
        }
    } else if (target_ty == TY_ID_U64) {
        if (pick < 8) {
            node.tag = EX_LIT_UINT;
            node.u.lit_uint.val = (r >> 16) & 255ULL;
            node.u.lit_uint.width = 64;
            node.u.lit_uint.flags = 0;
        } else if (pick < 13) {
            node = make_var(EX_GLOBAL_VAR, 2, 0, 12, TY_ID_U64);
        } else {
            node.tag = EX_WILDCARD;
            node.u.wildcard.hint_type = TY_ID_U64;
            node.u.wildcard.flags = 0;
        }
    } else if (target_ty == TY_ID_F64) {
        if (pick < 10) {
            node.tag = EX_LIT_FLOAT;
            node.u.lit_float.bits = (int64_t)((r >> 16) & 4095ULL);
            node.u.lit_float.is_f64 = 1;
            node.u.lit_float.flags = 0;
        } else {
            node = make_var(EX_GLOBAL_VAR, 4, 0, 14, TY_ID_F64);
        }
    } else if (target_ty == TY_ID_CHAR) {
        node.tag = EX_LIT_CHAR;
        node.u.lit_char.codepoint = (uint32_t)(65ULL + ((r >> 16) & 31ULL));
        node.u.lit_char.flags = 0;
    } else if (target_ty == TY_ID_STRING) {
        node.tag = EX_LIT_STRING;
        node.u.lit_string.sym_id = (int64_t)((r >> 16) & 1023ULL);
        node.u.lit_string.byte_len = 12;
        node.u.lit_string.flags = 0;
    } else if (target_ty == TY_ID_UNIT) {
        if (loop_depth > 0 && pick == 0) {
            node.tag = EX_BREAK;
            node.u.ctrl.loop_depth = (int32_t)loop_depth;
            node.u.ctrl.flags = 0;
        } else if (loop_depth > 0 && pick == 1) {
            node.tag = EX_CONTINUE;
            node.u.ctrl.loop_depth = (int32_t)loop_depth;
            node.u.ctrl.flags = 0;
        } else {
            node = make_lit_unit((int32_t)(pick & 7), 0);
        }
    } else if (target_ty == TY_ID_PTR_I64) {
        node.tag = EX_LIT_NULL;
        node.u.lit_null.type_id = TY_ID_PTR_I64;
        node.u.lit_null.flags = 0;
    } else if (target_ty == TY_ID_ENUM_OPT) {
        if (pick < 10) {
            node.tag = EX_ENUM_UNIT_LIT;
            node.u.enum_lit.enum_id = 1;
            node.u.enum_lit.variant_idx = (int32_t)(pick & 1);
            node.u.enum_lit.type_id = TY_ID_ENUM_OPT;
        } else {
            node = make_var(EX_GLOBAL_VAR, 13, 0, 23, TY_ID_ENUM_OPT);
        }
    } else if (target_ty == TY_ID_ARRAY_I64) {
        node = make_var(EX_GLOBAL_VAR, 5, 0, 15, TY_ID_ARRAY_I64);
    } else if (target_ty == TY_ID_SLICE_I64) {
        node = make_var(EX_GLOBAL_VAR, 6, 0, 16, TY_ID_SLICE_I64);
    } else if (target_ty == TY_ID_TUPLE_I64_I64) {
        node = make_var(EX_GLOBAL_VAR, 7, 0, 17, TY_ID_TUPLE_I64_I64);
    } else if (target_ty == TY_ID_STRUCT_PAIR) {
        node = make_var(EX_GLOBAL_VAR, 8, 0, 18, TY_ID_STRUCT_PAIR);
    } else if (target_ty == TY_ID_FN_II_I) {
        node = make_var(EX_GLOBAL_VAR, 9, 0, 19, TY_ID_FN_II_I);
    } else if (target_ty == TY_ID_REF_I64) {
        node = make_var(EX_GLOBAL_VAR, 14, 0, 24, TY_ID_REF_I64);
    } else if (target_ty == TY_ID_BOX_I64) {
        node = make_var(EX_GLOBAL_VAR, 15, 0, 25, TY_ID_BOX_I64);
    } else {
        node = make_lit_int(1, 64, 1);
    }

    int64_t id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, node);
    return ast_maybe_wrap_span(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, id, target_ty);
}

static int64_t ast_gen_expr(PoolState *pool, int64_t *expr_seg_bases, AstExpr **expr_seg_ptrs,
                            AstExpr *expr_nodes, int64_t target_ty, int64_t depth,
                            int64_t loop_depth, int64_t fn_ret_ty, int64_t p0_sym,
                            int64_t p1_sym, int64_t p1_ty, int64_t local_sym) {
    uint64_t r = ast_pool_rand(pool);
    uint64_t leaf_roll = (r >> 4) & 15ULL;
    if (depth <= 0 || leaf_roll < 4ULL) {
        return ast_gen_leaf(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, target_ty,
                            loop_depth, p0_sym, p1_sym, p1_ty, local_sym);
    }

    int64_t d1 = depth - 1;
    int64_t pick = (int64_t)((r >> 12) & 31ULL);
    int64_t id = 0;

    if (target_ty == TY_ID_I64) {
        if (pick < 3) {
            int64_t lhs = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_I64,
                                       d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            int64_t rhs = (r & 7ULL) == 0ULL
                              ? lhs
                              : ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                             TY_ID_I64, d1, loop_depth, fn_ret_ty, p0_sym, p1_sym,
                                             p1_ty, local_sym);
            AstExpr e;
            e.tag = EX_ADD;
            e.u.binary.lhs = lhs;
            e.u.binary.rhs = rhs;
            e.u.binary.mode = 0;
            e.u.binary.flags = 0;
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, e);
        } else if (pick < 5) {
            int64_t lhs = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_I64,
                                       d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            int64_t rhs = (r & 7ULL) == 0ULL
                              ? lhs
                              : ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                             TY_ID_I64, d1, loop_depth, fn_ret_ty, p0_sym, p1_sym,
                                             p1_ty, local_sym);
            AstExpr e;
            e.tag = EX_SUB;
            e.u.binary.lhs = lhs;
            e.u.binary.rhs = rhs;
            e.u.binary.mode = 0;
            e.u.binary.flags = 0;
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, e);
        } else if (pick < 7) {
            int64_t lhs = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_I64,
                                       d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            int64_t rhs = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_I64,
                                       d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            AstExpr e;
            e.tag = EX_MUL;
            e.u.binary.lhs = lhs;
            e.u.binary.rhs = rhs;
            e.u.binary.mode = 0;
            e.u.binary.flags = 0;
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, e);
        } else if (pick == 7) {
            int64_t lhs = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_I64,
                                       d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            int64_t rhs = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_I64,
                                       d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            AstExpr e;
            e.tag = EX_DIV_MOD;
            e.u.binary.lhs = lhs;
            e.u.binary.rhs = rhs;
            e.u.binary.mode = (int32_t)(r & 1ULL);
            e.u.binary.flags = 0;
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, e);
        } else if (pick < 10) {
            int64_t lhs = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_I64,
                                       d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            int64_t rhs = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_I64,
                                       d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            AstExpr e;
            e.tag = EX_BIT_OP;
            e.u.binary.lhs = lhs;
            e.u.binary.rhs = rhs;
            e.u.binary.mode = (int32_t)((r >> 20) % 5ULL);
            e.u.binary.flags = 0;
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, e);
        } else if (pick == 10) {
            int64_t op = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_I64,
                                      d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            AstExpr e;
            e.tag = EX_NEG;
            e.u.unary2.operand = op;
            e.u.unary2.aux = TY_ID_I64;
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, e);
        } else if (pick == 11) {
            int64_t op = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_I64,
                                      d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            AstExpr e;
            e.tag = EX_BIT_NOT;
            e.u.unary2.operand = op;
            e.u.unary2.aux = TY_ID_I64;
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, e);
        } else if (pick == 12) {
            int64_t src_ty = (r & 1ULL) == 0ULL ? TY_ID_I64 : TY_ID_U64;
            int64_t op = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, src_ty,
                                      d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            AstExpr e;
            e.tag = EX_CAST;
            e.u.cast_expr.operand = op;
            e.u.cast_expr.target_type = TY_ID_ALIAS_I64;
            e.u.cast_expr.cast_kind = 1;
            e.u.cast_expr.flags = 0;
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, e);
        } else if (pick == 13) {
            int64_t op = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_I64,
                                      d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            AstExpr e;
            e.tag = EX_TYPE_ANN;
            e.u.unary2.operand = op;
            e.u.unary2.aux = TY_ID_DOUBLE_SPAN_I64;
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, e);
        } else if (pick < 16) {
            int64_t ce = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_BOOL,
                                      d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            int64_t te = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_I64,
                                      d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            int64_t ee = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_I64,
                                      d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            AstExpr e;
            e.tag = EX_IF;
            e.u.quad.a = ce;
            e.u.quad.b = te;
            e.u.quad.c = ee;
            e.u.quad.d = TY_ID_SPANNED_I64;
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, e);
        } else if (pick < 19) {
            int64_t nsym = 200 + (int64_t)((r >> 20) & 63ULL);
            int64_t init = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_I64,
                                        d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            int64_t body = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_I64,
                                        d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, nsym);
            AstExpr e;
            e.tag = EX_LET_BIND;
            e.u.quad.a = nsym;
            e.u.quad.b = init;
            e.u.quad.c = body;
            e.u.quad.d = TY_ID_ALIAS_I64;
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, e);
        } else if (pick < 21) {
            int64_t fst = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_UNIT,
                                       d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            int64_t snd = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_I64,
                                       d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            AstExpr e;
            e.tag = EX_SEQ2;
            e.u.binary.lhs = fst;
            e.u.binary.rhs = snd;
            e.u.binary.mode = (int32_t)depth;
            e.u.binary.flags = 0;
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, e);
        } else if (pick == 21) {
            int64_t a0 = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_I64,
                                      d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            int64_t a1 = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_I64,
                                      d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            AstExpr e;
            e.tag = EX_CALL_DIRECT;
            e.u.quad.a = 19;
            e.u.quad.b = a0;
            e.u.quad.c = a1;
            e.u.quad.d = TY_ID_SPANNED_I64;
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, e);
        } else if (pick == 22) {
            int64_t fe = ast_gen_leaf(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                      TY_ID_FN_II_I, loop_depth, p0_sym, p1_sym, p1_ty, local_sym);
            int64_t a0 = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_I64,
                                      d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            int64_t a1 = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_I64,
                                      d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            AstExpr e;
            e.tag = EX_CALL_INDIRECT;
            e.u.quad.a = fe;
            e.u.quad.b = a0;
            e.u.quad.c = a1;
            e.u.quad.d = TY_ID_SPANNED_FN;
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, e);
        } else if (pick == 23) {
            int64_t f0 = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_I64,
                                      d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            int64_t f1 = ast_gen_leaf(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_U64,
                                      loop_depth, p0_sym, p1_sym, p1_ty, local_sym);
            AstExpr se;
            se.tag = EX_STRUCT_INIT;
            se.u.quad.a = 1;
            se.u.quad.b = f0;
            se.u.quad.c = f1;
            se.u.quad.d = TY_ID_SPANNED_STRUCT;
            int64_t st = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, se);
            AstExpr fg;
            fg.tag = EX_FIELD_GET;
            fg.u.field_get.base = st;
            fg.u.field_get.field_idx = 0;
            fg.u.field_get.field_hash = 17;
            fg.u.field_get.cached_type = TY_ID_I64;
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, fg);
        } else if (pick == 24) {
            int64_t tb = ast_gen_leaf(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                      TY_ID_TUPLE_I64_I64, loop_depth, p0_sym, p1_sym, p1_ty,
                                      local_sym);
            AstExpr e;
            e.tag = EX_TUPLE_GET;
            e.u.unary_i32.operand = tb;
            e.u.unary_i32.a = (int32_t)(r & 1ULL);
            e.u.unary_i32.b = 2;
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, e);
        } else if (pick == 25) {
            int64_t arr_ty = (r & 1ULL) == 0ULL ? TY_ID_ARRAY_I64 : TY_ID_SLICE_I64;
            int64_t arr = ast_gen_leaf(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, arr_ty,
                                       loop_depth, p0_sym, p1_sym, p1_ty, local_sym);
            int64_t idx = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_I64,
                                       d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            AstExpr e;
            e.tag = EX_INDEX_GET;
            e.u.binary.lhs = arr;
            e.u.binary.rhs = idx;
            e.u.binary.mode = 1;
            e.u.binary.flags = 0;
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, e);
        } else if (pick == 26) {
            int64_t inner = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_I64,
                                         d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty,
                                         local_sym);
            uint64_t ptr_kind = (r >> 20) & 3ULL;
            int64_t ref_id = 0;
            if (ptr_kind == 0ULL) {
                AstExpr pe;
                pe.tag = EX_BORROW_SHARED;
                pe.u.unary2.operand = inner;
                pe.u.unary2.aux = 1;
                ref_id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, pe);
            } else if (ptr_kind == 1ULL) {
                AstExpr pe;
                pe.tag = EX_BORROW_MUT;
                pe.u.unary2.operand = inner;
                pe.u.unary2.aux = 1;
                ref_id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, pe);
            } else if (ptr_kind == 2ULL) {
                AstExpr pe;
                pe.tag = EX_BOX_ALLOC;
                pe.u.unary_i32.operand = inner;
                pe.u.unary_i32.a = 0;
                pe.u.unary_i32.b = 0;
                ref_id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, pe);
            } else {
                ref_id = ast_gen_leaf(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                      TY_ID_PTR_I64, loop_depth, p0_sym, p1_sym, p1_ty, local_sym);
            }
            AstExpr de;
            de.tag = EX_DEREF;
            de.u.unary_i32.operand = ref_id;
            de.u.unary_i32.a = 1;
            de.u.unary_i32.b = 0;
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, de);
        } else if (pick < 29) {
            int64_t scr = ast_gen_leaf(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                       TY_ID_ENUM_OPT, loop_depth, p0_sym, p1_sym, p1_ty,
                                       local_sym);
            int64_t a0 = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_I64,
                                      d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            int64_t a1 = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_I64,
                                      d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            AstExpr e;
            e.tag = EX_MATCH2;
            e.u.quad.a = scr;
            e.u.quad.b = a0;
            e.u.quad.c = a1;
            e.u.quad.d = (int64_t)(r & 15ULL);
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, e);
        } else if (pick == 29) {
            int64_t val = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, fn_ret_ty,
                                       d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            AstExpr e;
            e.tag = EX_RETURN;
            e.u.unary2.operand = val;
            e.u.unary2.aux = fn_ret_ty;
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, e);
        } else {
            int64_t op = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_I64,
                                      d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            AstExpr n1e;
            n1e.tag = EX_NEG;
            n1e.u.unary2.operand = op;
            n1e.u.unary2.aux = TY_ID_I64;
            int64_t n1 = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, n1e);
            AstExpr n2e;
            n2e.tag = EX_NEG;
            n2e.u.unary2.operand = n1;
            n2e.u.unary2.aux = TY_ID_I64;
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, n2e);
        }
    } else if (target_ty == TY_ID_BOOL) {
        if (pick < 10) {
            int64_t lhs = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_I64,
                                       d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            int64_t rhs = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_I64,
                                       d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            AstExpr e;
            e.tag = EX_CMP_OP;
            e.u.binary.lhs = lhs;
            e.u.binary.rhs = rhs;
            e.u.binary.mode = (int32_t)((r >> 20) % 6ULL);
            e.u.binary.flags = 0;
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, e);
        } else if (pick < 16) {
            int64_t lhs = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_BOOL,
                                       d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            int64_t rhs = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_BOOL,
                                       d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            AstExpr e;
            e.tag = EX_LOG_AND;
            e.u.binary_plain.lhs = lhs;
            e.u.binary_plain.rhs = rhs;
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, e);
        } else if (pick < 22) {
            int64_t lhs = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_BOOL,
                                       d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            int64_t rhs = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_BOOL,
                                       d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            AstExpr e;
            e.tag = EX_LOG_OR;
            e.u.binary_plain.lhs = lhs;
            e.u.binary_plain.rhs = rhs;
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, e);
        } else if (pick < 27) {
            int64_t op = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_BOOL,
                                      d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            AstExpr e;
            e.tag = EX_LOG_NOT;
            e.u.unary1.operand = op;
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, e);
        } else {
            int64_t op = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_BOOL,
                                      d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            AstExpr e;
            e.tag = EX_TYPE_ANN;
            e.u.unary2.operand = op;
            e.u.unary2.aux = TY_ID_ALIAS_BOOL;
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, e);
        }
    } else if (target_ty == TY_ID_UNIT) {
        if (pick < 10) {
            int64_t ce = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_BOOL,
                                      d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            int64_t be = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_UNIT,
                                      d1, loop_depth + 1, fn_ret_ty, p0_sym, p1_sym, p1_ty,
                                      local_sym);
            AstExpr e;
            e.tag = EX_WHILE;
            e.u.binary.lhs = ce;
            e.u.binary.rhs = be;
            e.u.binary.mode = (int32_t)(loop_depth + 1);
            e.u.binary.flags = 0;
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, e);
        } else if (pick < 20) {
            int64_t lhs = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                             make_var(EX_GLOBAL_VAR, 0, 0, 10, TY_ID_I64));
            int64_t rhs = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_I64,
                                       d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            AstExpr e;
            e.tag = EX_ASSIGN;
            e.u.binary.lhs = lhs;
            e.u.binary.rhs = rhs;
            e.u.binary.mode = 0;
            e.u.binary.flags = 0;
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, e);
        } else if (pick < 26) {
            int64_t ce = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_BOOL,
                                      d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            int64_t te = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_UNIT,
                                      d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            int64_t ee = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_UNIT,
                                      d1, loop_depth, fn_ret_ty, p0_sym, p1_sym, p1_ty, local_sym);
            AstExpr e;
            e.tag = EX_IF;
            e.u.quad.a = ce;
            e.u.quad.b = te;
            e.u.quad.c = ee;
            e.u.quad.d = TY_ID_SPANNED_UNIT;
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, e);
        } else {
            int64_t fst = ast_gen_leaf(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_CHAR,
                                       loop_depth, p0_sym, p1_sym, p1_ty, local_sym);
            int64_t snd = ast_gen_leaf(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, TY_ID_UNIT,
                                       loop_depth, p0_sym, p1_sym, p1_ty, local_sym);
            AstExpr e;
            e.tag = EX_SEQ2;
            e.u.binary.lhs = fst;
            e.u.binary.rhs = snd;
            e.u.binary.mode = 0;
            e.u.binary.flags = 0;
            id = ast_expr_pool_push(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, e);
        }
    } else {
        id = ast_gen_leaf(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, target_ty, loop_depth,
                          p0_sym, p1_sym, p1_ty, local_sym);
    }

    return ast_maybe_wrap_span(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, id, target_ty);
}

static uint64_t ast_run_round(PoolState *pool, int64_t *expr_seg_bases, AstExpr **expr_seg_ptrs,
                              AstExpr *expr_nodes, int64_t *type_seg_bases, AstType **type_seg_ptrs,
                              AstType *type_nodes, ResolvedBinding *bindings,
                              RewriteOutcome *rw_cache, int64_t num_funcs, int64_t max_depth,
                              int64_t round_idx) {
    pool->expr_count = 0;
    pool->expr_seg_count = 0;
    pool->type_count = 0;
    pool->type_seg_count = 0;
    pool->binding_count = 0;
    pool->fn_count = num_funcs;
    pool->round = round_idx;
    pool->rng = 0x243f6a8885a308d3ULL ^ ((uint64_t)(round_idx + 1) * 0x9e3779b97f4a7c15ULL);
    for (int64_t ci = 0; ci < 64; ci++) {
        rw_cache[ci].orig_expr_id = -1;
    }

    ast_init_types(pool, type_seg_bases, type_seg_ptrs, type_nodes);
    ast_init_globals(pool, bindings);

    for (int64_t f = 0; f < num_funcs; f++) {
        int64_t ret_ty = TY_ID_I64;
        if (f % 7 == 0) ret_ty = TY_ID_BOOL;
        else if (f % 11 == 0) ret_ty = TY_ID_UNIT;
        int64_t p0_ty = TY_ID_I64;
        int64_t p1_ty = (f & 1) == 0 ? TY_ID_I64 : TY_ID_BOOL;
        int64_t root = ast_gen_expr(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, ret_ty,
                                    max_depth, 0, ret_ty, 100, 101, p1_ty, -1);
        pool->fn_roots[f] = root;
        pool->fn_ret_types[f] = ret_ty;
        pool->fn_p0_types[f] = p0_ty;
        pool->fn_p1_types[f] = p1_ty;
    }

    uint64_t acc = pool->checksum;
    for (int64_t t = 0; t < pool->type_count; t++) {
        int64_t resolved = ast_type_resolve_id(type_seg_ptrs, t);
        int64_t lay = ast_type_layout_id(type_seg_ptrs, t);
        int64_t sz = ast_layout_size(lay);
        int64_t al = ast_layout_align(lay);
        if (sz < 0 || al < 1 || al > 8) {
            ast_fail("ast_pool_typecheck: invalid type layout");
        }
        if ((al & (al - 1)) != 0) {
            ast_fail("ast_pool_typecheck: non-power-of-two type align");
        }
        acc = ast_pool_mix_key(type_seg_bases, t, resolved * 31 + lay, acc);
    }

    int64_t base_binds = pool->binding_count;
    for (int64_t f = 0; f < num_funcs; f++) {
        int64_t root = pool->fn_roots[f];
        int64_t ret_ty = pool->fn_ret_types[f];
        int64_t p0_ty = pool->fn_p0_types[f];
        int64_t p1_ty = pool->fn_p1_types[f];
        TypeEnvView env = ast_env_make_fn(ret_ty, 100, p0_ty, 101, p1_ty, base_binds, f);

        int64_t inferred = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env, root);
        int64_t eff = ast_expr_effect_id(expr_seg_ptrs, root);
        if (!ast_type_compatible(type_seg_ptrs, inferred, ret_ty)) {
            ast_fail("ast_pool_typecheck: Pass 2 root type mismatch");
        }
        pool->total_typechecks += 1;

        RewriteOutcome out = ast_rw_expr_id(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes,
                                            type_seg_ptrs, bindings, rw_cache, env, root);
        if (out.new_expr_id < 0 || out.new_expr_id >= pool->expr_count) {
            ast_fail("ast_pool_typecheck: rewritten expr id out of bounds");
        }
        if (out.nodes_visited <= 0) {
            ast_fail("ast_pool_typecheck: zero nodes visited");
        }

        int64_t post_ty = ast_tc_infer_id(expr_seg_ptrs, type_seg_ptrs, bindings, env,
                                          out.new_expr_id);
        int64_t post_eff = ast_expr_effect_id(expr_seg_ptrs, out.new_expr_id);
        if (!ast_type_compatible(type_seg_ptrs, post_ty, inferred)) {
            ast_fail("ast_pool_typecheck: subject reduction violated");
        }

        pool->total_rewrites += 1;
        pool->total_folds += out.folds_applied;
        pool->total_spans_stripped += out.spans_stripped;
        pool->total_branch_prunes += out.branch_prunes;
        pool->total_identity_elims += out.identity_elims;

        acc = ast_rw_fold_checksum(acc, out, expr_seg_bases, inferred, post_ty, eff, post_eff);
    }

    acc = ast_mix(acc, (uint64_t)pool->expr_count);
    acc = ast_mix(acc, (uint64_t)pool->total_folds);
    acc = ast_mix(acc, (uint64_t)pool->total_spans_stripped);
    acc = ast_mix(acc, (uint64_t)pool->total_branch_prunes);
    acc = ast_mix(acc, (uint64_t)pool->total_identity_elims);
    pool->checksum = acc;
    return acc;
}

static uint64_t ast_bench(int64_t num_funcs, int64_t max_depth, int64_t rounds) {
    if (num_funcs < 1 || num_funcs > POOL_MAX_FUNCS || max_depth < 2 || max_depth > 8 ||
        rounds < 1) {
        ast_fail("ast_pool_typecheck: invalid arguments");
    }

    PoolState *pool = (PoolState *)calloc(1, sizeof(PoolState));
    int64_t *expr_seg_bases = (int64_t *)calloc(POOL_MAX_EXPR_SEGS, sizeof(int64_t));
    AstExpr **expr_seg_ptrs = (AstExpr **)calloc(POOL_MAX_EXPR_SEGS, sizeof(AstExpr *));
    AstExpr *expr_nodes = (AstExpr *)calloc(POOL_EXPR_CAP, sizeof(AstExpr));
    int64_t *type_seg_bases = (int64_t *)calloc(POOL_MAX_TYPE_SEGS, sizeof(int64_t));
    AstType **type_seg_ptrs = (AstType **)calloc(POOL_MAX_TYPE_SEGS, sizeof(AstType *));
    AstType *type_nodes = (AstType *)calloc(POOL_TYPE_CAP, sizeof(AstType));
    ResolvedBinding *bindings = (ResolvedBinding *)calloc(POOL_BIND_CAP, sizeof(ResolvedBinding));
    RewriteOutcome *rw_cache = (RewriteOutcome *)calloc(64, sizeof(RewriteOutcome));
    if (!pool || !expr_seg_bases || !expr_seg_ptrs || !expr_nodes || !type_seg_bases ||
        !type_seg_ptrs || !type_nodes || !bindings || !rw_cache) {
        abort();
    }

    pool->expr_cap = POOL_EXPR_CAP;
    pool->type_cap = POOL_TYPE_CAP;
    pool->binding_cap = POOL_BIND_CAP;
    pool->checksum = AST_HASH_BASIS;

    for (int64_t r = 0; r < rounds; r++) {
        (void)ast_run_round(pool, expr_seg_bases, expr_seg_ptrs, expr_nodes, type_seg_bases,
                            type_seg_ptrs, type_nodes, bindings, rw_cache, num_funcs, max_depth, r);
    }

    if (pool->total_folds <= 0 || pool->total_spans_stripped <= 0 ||
        pool->total_branch_prunes <= 0 || pool->total_identity_elims <= 0) {
        ast_fail("ast_pool_typecheck: expected rewrites did not fire");
    }

    uint64_t result = pool->checksum;
    free(rw_cache);
    free(bindings);
    free(type_nodes);
    free(type_seg_ptrs);
    free(type_seg_bases);
    free(expr_nodes);
    free(expr_seg_ptrs);
    free(expr_seg_bases);
    free(pool);
    return result;
}

int main(int argc, char **argv) {
    int64_t num_funcs = argc > 1 ? strtoll(argv[1], 0, 10) : 0;
    int64_t max_depth = argc > 2 ? strtoll(argv[2], 0, 10) : 0;
    int64_t rounds = argc > 3 ? strtoll(argv[3], 0, 10) : 0;
    printf("%" PRIu64 "\n", ast_bench(num_funcs, max_depth, rounds));
    return 0;
}
