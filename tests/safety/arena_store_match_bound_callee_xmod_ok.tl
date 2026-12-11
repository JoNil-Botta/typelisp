;; C281: control for the cross-module probes: a leaker of another signature
;; is not reached through the typed cross-module payload.
(import arena_store_match_bound_callee_dep_n as m)

(defstruct Arg
  (w i64)
  (z i64))

(define (use-cb) : i64
  (match (m.make)
    [(CbOk run) (run (m.mk-arg))]
    [(CbErr c) c]))

(define (main) : i64
  (let
    [k : (-> i64 i64 i64) (m.keep)]
    (with-scratch (use-cb))))