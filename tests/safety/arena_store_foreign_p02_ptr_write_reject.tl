;; C281 review probe p02: a function written through a raw pointer outside the
;; scratch call; must stay E0205.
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
    [slot : (MutPtr (-> i64 i64))
      (unsafe
        (int->ptr 4096 : (MutPtr (-> i64 i64))))]
    (unsafe
      (ptr-write! slot leak))
    (with-scratch (go (mkf)))
    0))