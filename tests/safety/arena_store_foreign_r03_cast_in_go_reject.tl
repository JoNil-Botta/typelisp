;; C281 review probe r03: the callee itself casts a leaking function to an
;; integer; must stay E0205.
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "x"))
  x)

(define (go [f : (CFunc non-null (-> i32 i32))]) : i32
  (f (cast 1 : i32)))

(define (go2 [f : (CFunc non-null (-> i32 i32))]) : i32
  (let
    [_a : u64
      (unsafe
        (cast leak : u64))]
    (f (cast 1 : i32))))

(define (main) : i64
  (let
    [f : (CFunc non-null (-> i32 i32))
      (c-fn-check (ptr-null : (CFunc nullable (-> i32 i32))))]
    (with-scratch (go2 f))
    0))