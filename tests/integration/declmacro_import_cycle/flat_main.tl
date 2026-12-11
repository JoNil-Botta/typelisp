;; main -> flat_gen <-> flat_use. flat_use's body is flattened before
;; flat_gen's generator call, and its type-directed `str-cat` operand names a
;; declaration that generator produces (#11320).
(import flat_gen)

(define (main) : i64
  (flat_gen.run))