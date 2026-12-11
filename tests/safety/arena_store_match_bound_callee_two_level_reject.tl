;; C281: a payload bound through two levels of variant matches keeps its
;; declared type, so the call still reaches the leaker.
(import stdlib.string)

(define leaked : String
  "")

(define (leak [x : i64]) : i64
  (set! leaked (string.append "leak-" "two"))
  x)

(defenum Inner
  (InnerOk (-> i64 i64))
  (InnerErr i64))

(defenum Outer
  (OuterOk Inner)
  (OuterErr i64))

(define (mk) : Outer
  (OuterOk (InnerOk leak)))

(define (use) : i64
  (match (mk)
    [(OuterOk inner)
      (match inner
        [(InnerOk f) (f 41)]
        [(InnerErr c) c])]
    [(OuterErr c) c]))

(define (main) : i64
  (with-scratch (use))
  0)