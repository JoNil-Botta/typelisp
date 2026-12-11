;; C292 probe k03: extern data of C function pointer type called directly
;; inside `with-scratch`, while a leaker's address reaches foreign code; must be
;; E0205 (#11481).
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "x"))
  x)

(define (stash) : u64
  (unsafe
    (cast leak : u64)))

(extern cb (:symbol "probe_cb") : (CFunc non-null (-> i32 i32)))

(define (main) : i64
  (stash)
  (with-scratch (cb (cast 1 : i32)))
  0)