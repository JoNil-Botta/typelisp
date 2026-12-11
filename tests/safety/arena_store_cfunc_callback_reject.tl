;; C277: soundness check — a C function pointer may hold a TypeLisp function
;; of the same signature. One that stores an arena allocation into a global
;; must still trigger E0205 when the pointer is called under a scoped arena.
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "cfunc"))
  x)

(define (call-c [f : (CFunc non-null (-> i64 i64))]) : i64
  (f 1))

(define (main) : i64
  (let
    [_keep : (-> i64 i64) leak]
    [f : (CFunc non-null (-> i64 i64))
      (c-fn-check (ptr-null : (CFunc nullable (-> i64 i64))))]
    (with-scratch (call-c f))
    0))