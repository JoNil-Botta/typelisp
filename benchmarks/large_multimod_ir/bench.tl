;# benchmarks/large_multimod_ir/bench.tl - Multi-module typed IR/DSL compiler & pass pipeline benchmark.
;#
;# Equivalent to benchmarks/large_multimod_ir/baseline.c. Builds a deterministic
;# multi-function typed SSA-like IR across growable typed buffers with cold-tail
;# grow-guards, runs CFG/dominator/liveness/use-def/worklist analyses and six
;# multi-module optimization & lowering banks (frontend canonicalization, scalar
;# folding & strength reduction, GVN/CSE, loop/LICM, instruction selection/MIR
;# lowering, and register allocation/coalescing/scheduling), verifies structural
;# SSA/CFG/MIR invariants and 100% stage/function execution coverage, and prints
;# the final wrapping 64-bit FNV-1a checksum.
(import ir_analysis)
(import ir_buf)
(import ir_frontend)
(import ir_pipe_fe)
(import ir_pipe_gvn)
(import ir_pipe_isel)
(import ir_pipe_loop)
(import ir_pipe_ra)
(import ir_pipe_scalar)
(import ir_verify)
(import stdlib.io)
(import stdlib.string)

(define (run-pipeline-bench
  [num-funcs : i64]
  [blocks-per-fn : i64]
  [rounds : i64]) : u64
  (when
    (or (< num-funcs 6) (< blocks-per-fn 6) (< rounds 1))
    (io.panic "large_multimod_ir: invalid arguments"))
  (let
    [m : ir_buf.IrModule (ir_buf.ir-module-new)]
    [r : i64 0]
    (while (< r rounds)
      (ir_frontend.ir-build-program! (&mut m) num-funcs blocks-per-fn r)
      (ir_analysis.ir-recompute-uses! (&mut m))
      (ir_analysis.ir-compute-dominators! (&mut m))
      (ir_analysis.ir-recompute-liveness! (&mut m))
      (ir_analysis.ir-worklist-seed! (&mut m) (+ (* r 17) 3))
      (ir_pipe_fe.run-fe-bank! (&mut m))
      (ir_analysis.ir-recompute-uses! (&mut m))
      (ir_pipe_scalar.run-scalar-bank! (&mut m))
      (ir_pipe_gvn.run-gvn-bank! (&mut m))
      (ir_analysis.ir-recompute-uses! (&mut m))
      (ir_analysis.ir-recompute-liveness! (&mut m))
      (ir_pipe_loop.run-loop-bank! (&mut m))
      (ir_pipe_isel.run-isel-bank! (&mut m))
      (ir_pipe_ra.run-ra-bank! (&mut m))
      (set! m.stats.round-count (+ m.stats.round-count 1))
      (let
        [_ck : u64
          (ir_verify.verify-and-checksum! (&mut m) 1048575 (= (+ r 1) rounds))]
        unit)
      (set! r (+ r 1)))
    m.stats.checksum))

(define (main) : i64
  (let
    [num-funcs : i64 (string.>int (io.arg 1))]
    [blocks-per-fn : i64 (string.>int (io.arg 2))]
    [rounds : i64 (string.>int (io.arg 3))]
    (io.println "{}" (run-pipeline-bench num-funcs blocks-per-fn rounds))
    0))