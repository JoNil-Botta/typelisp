;; Same short names as shadow_funs.tl, with the opposite kinds: a global
;; `directory` and a function `handler` (#11529).
(define directory : i64
  7)

(define (handler [x : i64]) : i64
  (* x 1000))

(define (make-wide [x : i64]) : i64
  (* x 1000))

(define (lane [x : i64]) : i64
  (* x 1000))

(define data-check : i64
  3)