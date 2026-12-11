;; C292 control: a callback that stores nothing, handed to a C function
;; pointer called directly inside `with-scratch`; admitted.
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "x"))
  x)

(define (pure [x : i64]) : i64
  (+ x 1))

(extern cbx (:symbol "probe_cbx") : (CFunc non-null (-> (-> i64 i64) i32)))

(define (main) : i64
  (with-scratch (cbx pure))
  0)