;; C292 control: a leaking callback handed to a C function pointer outside
;; any arena scope; admitted.
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "x"))
  x)

(extern cbx (:symbol "probe_cbx") : (CFunc non-null (-> (-> i64 i64) i32)))

(define (main) : i64
  (cbx leak)
  0)