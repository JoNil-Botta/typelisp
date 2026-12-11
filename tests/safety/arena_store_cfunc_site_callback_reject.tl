;; C292 probe k08: a leaking callback handed to an extern data C function
;; pointer called directly inside `with-scratch`; foreign code may invoke it, so
;; it must be E0205 (#11481).
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "x"))
  x)

(extern cbx (:symbol "probe_cbx") : (CFunc non-null (-> (-> i64 i64) i32)))

(define (main) : i64
  (with-scratch (cbx leak))
  0)