;; C281 review probe p1d: control: a leaking callback handed to a direct C
;; extern reaches the whole union; must stay E0205.
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "cb"))
  x)

(extern (apply-cb [f : (-> i64 i64)]) : i64 (:abi c))

(define (go) : i64
  (apply-cb leak))

(define (main) : i64
  (with-scratch (go))
  0)