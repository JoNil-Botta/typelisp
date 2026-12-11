;; C281: each payload of a two-payload variant gets its own declared type, so
;; a call through the second one reaches the leaker of that signature.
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
    [(Two b a) (a 1 2)]
    [(NoPair) 0]))

(define (main) : i64
  (with-scratch (use (Two step leak)))
  0)