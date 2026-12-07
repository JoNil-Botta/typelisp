;; Adversarial CTFE differential (#7063, #7863): runtime i64 shl by 64 traps.
(define gn : i64
  64)

(define (main) : i64
  (shl 1 gn))