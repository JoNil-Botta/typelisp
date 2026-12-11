;; C292 probe k01: a C function pointer parameter called directly inside
;; `with-scratch`, while a leaker's address reaches foreign code; must be E0205
;; at the call site (#11481).
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "x"))
  x)

(define (mkf) : (CFunc non-null (-> i32 i32))
  (c-fn-check (ptr-null : (CFunc nullable (-> i32 i32)))))

(define (stash) : u64
  (unsafe
    (cast leak : u64)))

(define (run [f : (CFunc non-null (-> i32 i32))]) : i32
  (with-scratch (f (cast 1 : i32))))

(define (main) : i64
  (stash)
  (run (mkf))
  0)