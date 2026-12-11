;; C281 review probe q03: the address of a binding holding the function taken as
;; an integer; must stay E0205.
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "x"))
  x)

(define (go [f : (CFunc non-null (-> i32 i32))]) : i32
  (f (cast 1 : i32)))

(define (mkf) : (CFunc non-null (-> i32 i32))
  (c-fn-check (ptr-null : (CFunc nullable (-> i32 i32)))))

(define (main) : i64
  (let
    [e : (-> i64 i64) leak]
    [_a : u64
      (unsafe
        (ptr->int (ptr-addr-of e)))]
    (with-scratch (go (mkf)))
    0))