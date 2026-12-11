;; C281 review probe q01: a top-level function named directly in a cast, in
;; another function; must stay E0205.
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
    (cast leak : u64)))

(define (main) : i64
  (stash)
  (with-scratch (go (mkf)))
  0)