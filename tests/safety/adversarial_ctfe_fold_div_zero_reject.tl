;; Adversarial CTFE differential (#7063, #7863): a comptime fold rejects integer division by zero.
;; Runtime traps with exit 135 for the same expression (see
;; adversarial_ctfe_runtime_div_zero_trap).
(define (main) : i64
  (comptime (/ (ann 1 : i64) (ann 0 : i64))))