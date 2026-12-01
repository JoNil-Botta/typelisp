;; Pins the verdict for nested expansions of one macro (#9722): free template
;; lifetimes share one renamed identity per macro and spelling, so the inner
;; expansion's `(& a i64)` accepts the outer expansion's lambda parameter of
;; type `(& a i64)`.
(import lm)

(define (main) : i64
  (let
    [w : i64 42]
    (lm.deep i64 (& w))))