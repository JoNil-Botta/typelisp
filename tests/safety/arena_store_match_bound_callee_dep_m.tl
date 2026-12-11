;; C281: helper module for the cross-module match-bound callee probes; its
;; callback payload type takes this module's `Arg` and is built from a leaker.
(module arena_store_match_bound_callee_dep_m)

(import stdlib.string)

(define leaked : String
  "")

(defstruct Arg
  (v i64))

(define (leak [a : Arg]) : i64
  (set! leaked (string.append "leak-" "xmod"))
  a.v)

(defenum CbResult
  (CbOk (-> Arg i64))
  (CbErr i64))

(define (make) : CbResult
  (CbOk leak))

(define (mk-arg) : Arg
  (Arg 41))