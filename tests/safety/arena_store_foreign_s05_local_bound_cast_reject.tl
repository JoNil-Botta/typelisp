;; C281 review probe s05: the callee casts a local binding of the leaking
;; function; must stay E0205.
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

(define (go2 [f : (CFunc non-null (-> i32 i32))]) : i32
  (let
    [e : (-> i64 i64) leak]
    [_a : u64
      (unsafe
        (cast e : u64))]
    (f (cast 1 : i32))))

(define (main) : i64
  (with-scratch (go2 (mkf)))
  0)