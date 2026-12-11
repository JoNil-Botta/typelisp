;; C285: a move-only global stays borrowed across calls that never assign it,
;; one recursive and one through a function value: accepted.
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector String) as svec)

(define names : svec.Vec
  (svec.new))
(define other : svec.Vec
  (svec.new))

;; Borrows a temporary that has a cleanup: once the effect graph collects it,
;; bodies typed later may still add cleanup edges (the graph grows), which is
;; when a body is normalized once with its predicted global writes.
(define (temp-len) : i64
  (string.string-length (& (string.int->string 12345))))

(define (warm [v : (& svec.Vec)]) : i64
  (+ (svec.len v) (temp-len)))

(define (count-down [n : i64]) : i64
  (if (= n 0)
    0
    (+ 1 (count-down (- n 1)))))

(define (fill-other!) : unit
  (svec.push-ref! (&mut other) "x"))

(define (invoke [f : (-> unit)]) : unit
  (f))

(define (measure [v : (& svec.Vec)]) : i64
  (let
    [depth : i64 (count-down 5)]
    (invoke fill-other!)
    (+ (svec.len v) depth)))

(define (main) : i64
  (svec.push-ref! (&mut names) "first")
  (+ (- (warm (& names)) 5) (measure (& names)) (svec.len (& other)) 34))