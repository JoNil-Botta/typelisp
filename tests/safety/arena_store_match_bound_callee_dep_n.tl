;; C281: helper module for the cross-module match-bound callee control; its
;; callback payload is built from a non-leaking function, while a leaker of
;; another signature is address-taken.
(module arena_store_match_bound_callee_dep_n)

(import stdlib.string)

(define leaked : String
  "")

(defstruct Arg
  (v i64))

(define (leak2 [a : i64] [b : i64]) : i64
  (set! leaked (string.append "leak-" "xmod"))
  a)

(define (good [a : Arg]) : i64
  a.v)

(defenum CbResult
  (CbOk (-> Arg i64))
  (CbErr i64))

(define (make) : CbResult
  (CbOk good))

(define (mk-arg) : Arg
  (Arg 41))

(define (keep) : (-> i64 i64 i64)
  leak2)