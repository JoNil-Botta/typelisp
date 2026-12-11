;; C281 probe e02: a lambda cast to an integer directly; must stay E0205.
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

(define (stash) : u64
  (unsafe
    (cast
      (lambda [[x : i64]] : i64
        (leak x))
      : u64)))

(define (main) : i64
  (stash)
  (with-scratch (go (mkf)))
  0)