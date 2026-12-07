;; Adversarial CTFE differential (#7063, #7863): runtime i64 division by zero traps.
;; Counterpart of adversarial_ctfe_fold_div_zero_reject.
(define gd : i64
  0)

(define (main) : i64
  (/ 1 gd))