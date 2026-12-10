;; C254: soundness check — a lambda with omitted return type joins param-wild
;; for its parameter types and must still trigger E0205 through a matching
;; indirect callback inside a scoped arena.
(import stdlib.string)

(define leaked : String
  "")

(define (ok-check [n : i64]) : bool
  (> n 0))

(define (call-check [cb : (-> i64 bool)] [n : i64]) : bool
  (cb n))

(define (make-leaker) : (-> i64 bool)
  (lambda ([n : i64])
    (set! leaked (string.append "leak-" "lambda"))
    (> n 0)))

(define (main) : i64
  (let
    [_keep : (-> i64 bool) (make-leaker)]
    (with-arena
      scratch
      (if (call-check ok-check 1)
        42
        0))))