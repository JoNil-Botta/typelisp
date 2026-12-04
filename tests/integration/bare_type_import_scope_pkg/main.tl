;; Two package modules import the same generated vector instance (#10634).
;; `ma` materializes it; `mf` imports the existing instance and must still see
;; its types bare under its own key.
(import ma)
(import mf)

(define (main) : i64
  (+ (ma.count) (mf.count)))