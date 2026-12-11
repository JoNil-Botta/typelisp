;; C281: control for the two-payload probe: a call through the first payload
;; does not reach the leaker of the second payload's signature.
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i64] [y : i64]) : i64
  (set! leaked (string.append "leak-" "multi"))
  x)

(define (step [x : i64]) : i64
  (+ x 1))

(defenum Pair
  (Two (-> i64 i64) (-> i64 i64 i64))
  (NoPair))

(define (use [p : Pair]) : i64
  (match p
    [(Two b a) (b 1)]
    [(NoPair) 0]))

(define (main) : i64
  (with-scratch (use (Two step leak)))
  0)