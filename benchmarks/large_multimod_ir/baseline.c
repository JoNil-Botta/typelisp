/* benchmarks/large_multimod_ir/baseline.c - clang C11 baseline for large_multimod_ir.
 *
 * Equivalent to benchmarks/large_multimod_ir/bench.tl: multi-module typed
 * SSA-like IR/DSL compiler & six-bank pass pipeline (frontend canonicalization,
 * scalar folding & strength reduction, GVN/CSE, loop/LICM, instruction
 * selection/MIR lowering, and register allocation/coalescing/scheduling) over
 * heap-allocated growable buffers with cold-tail grow-guards, verifying SSA,
 * CFG, MIR, grow-guard, and 100% stage/function execution invariants before
 * printing the final wrapping 64-bit FNV-1a checksum.
 */
#include <inttypes.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#include "ir_types.h"
#include "ir_access.h"
#include "ir_buf.h"
#include "ir_frontend.h"
#include "ir_analysis.h"
#include "ir_pipe_fe.h"
#include "ir_pipe_scalar.h"
#include "ir_pipe_gvn.h"
#include "ir_pipe_loop.h"
#include "ir_pipe_isel.h"
#include "ir_pipe_ra.h"
#include "ir_verify.h"

static uint64_t run_pipeline_bench(int64_t num_funcs, int64_t blocks_per_fn, int64_t rounds) {
    if (num_funcs < 6 || blocks_per_fn < 6 || rounds < 1) {
        ir_fail("large_multimod_ir: invalid arguments");
    }
    IrModule *m = ir_module_alloc();
    for (int64_t r = 0; r < rounds; r++) {
        ir_build_program(m, num_funcs, blocks_per_fn, r);
        ir_recompute_uses(m);
        ir_compute_dominators(m);
        ir_recompute_liveness(m);
        ir_worklist_seed(m, r * 17 + 3);
        run_fe_bank(m);
        ir_recompute_uses(m);
        run_scalar_bank(m);
        run_gvn_bank(m);
        ir_recompute_uses(m);
        ir_recompute_liveness(m);
        run_loop_bank(m);
        run_isel_bank(m);
        run_ra_bank(m);
        m->stats.round_count += 1;
        (void)verify_and_checksum(m, 1048575, (r + 1) == rounds);
    }
    uint64_t result = m->stats.checksum;
    ir_module_free(m);
    return result;
}

int main(int argc, char **argv) {
    int64_t num_funcs = argc > 1 ? strtoll(argv[1], 0, 10) : 0;
    int64_t blocks_per_fn = argc > 2 ? strtoll(argv[2], 0, 10) : 0;
    int64_t rounds = argc > 3 ? strtoll(argv[3], 0, 10) : 0;
    printf("%" PRIu64 "\n", run_pipeline_bench(num_funcs, blocks_per_fn, rounds));
    return 0;
}
