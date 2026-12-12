;; None of these declarations is imported unqualified.
(define step : i64
  7)

(define (callback [x : i64]) : i64
  (+ x 76))

(define (produce [x : i64]) : i64
  (+ x 76))

(define probe : i64
  9)

(define (word [x : i64]) : i64
  x)

(define (lane [x : i64]) : i64
  (* x 77))

;; lint-allow: global-name-case -- collide with the imported enum variant.
(define Green : i64
  77)
(define offset : i64
  41)