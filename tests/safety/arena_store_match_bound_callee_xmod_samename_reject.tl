;; C281: a payload type from another module that names a struct like a local
;; one is resolved in the enum's module, so the call still reaches the leaker.
(import arena_store_match_bound_callee_dep_m as m)

(defstruct Arg
  (w i64)
  (z i64))

(define (use-cb) : i64
  (match (m.make)
    [(CbOk run) (run (m.mk-arg))]
    [(CbErr c) c]))

(define (main) : i64
  (with-scratch (use-cb))
  0)