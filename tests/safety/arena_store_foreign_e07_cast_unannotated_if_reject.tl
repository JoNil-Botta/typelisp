;; C281 probe e07: a cast of an unannotated binding of a conditional function
;; value; must stay E0205.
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
  (let
    [g : (-> i64 i64)
      (if true
        leak
        leak)]
    (unsafe
      (cast g : u64))))

(define (main) : i64
  (stash)
  (with-scratch (go (mkf)))
  0)