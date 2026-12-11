;; C281: module-qualified variant patterns type the payload too, and the call
;; still reaches the cross-module leaker.
(import arena_store_match_bound_callee_dep_m as m)

(define (use-cb) : i64
  (match (m.make)
    [(m.CbOk run) (run (m.mk-arg))]
    [(m.CbErr c) c]))

(define (main) : i64
  (with-scratch (use-cb))
  0)