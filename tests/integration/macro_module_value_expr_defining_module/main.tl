(import mac)

;; Same spelling as the macro's helper: `module-value-expr` must not pick it.
(define (helper [x : i64]) : i64
  (+ x 100))

(mac.gen probe)

(define (main) : i64
  (probe 41))