;; C277 review probe (p1_func_param): must stay E0205.
;; A C function pointer that takes a TypeLisp callback; the callback stores an
;; arena allocation into a global. Direct-extern analogue reaches the whole union.
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "cb"))
  x)

(define (go [f : (CFunc non-null (-> (-> i64 i64) i64))]) : i64
  (f leak))

(define (main) : i64
  (let
    [f : (CFunc non-null (-> (-> i64 i64) i64))
      (c-fn-check (ptr-null : (CFunc nullable (-> (-> i64 i64) i64))))]
    (with-scratch (go f))
    0))