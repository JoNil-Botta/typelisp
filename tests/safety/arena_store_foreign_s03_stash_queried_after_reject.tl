;; C281 review probe s03: the casting helper runs in a later scratch call; must
;; stay E0205.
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

(define (stash [e : (-> i64 i64)]) : u64
  (unsafe
    (cast e : u64)))

(define (main) : i64
  (with-scratch (go (mkf)))
  (with-scratch (stash leak))
  0)