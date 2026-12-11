;; C281 review probe q05: a leaker of the C function pointer's own signature;
;; must stay E0205.
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i32]) : i32
  (set! leaked (string.append "leak-" "x"))
  x)

(define (go [f : (CFunc non-null (-> i32 i32))]) : i32
  (f (cast 1 : i32)))

(define (mkf) : (CFunc non-null (-> i32 i32))
  (c-fn-check (ptr-null : (CFunc nullable (-> i32 i32)))))

(define (main) : i64
  (let
    [_keep : (-> i32 i32) leak]
    (with-scratch (go (mkf)))
    0))