;; C281: a payload binding does not shadow the same-named global after the
;; match, so the call there still reaches the leaker.
(import stdlib.string)

(define leaked : String
  "")

(define (run [x : i64] [y : i64]) : i64
  (set! leaked (string.append "leak-" "global"))
  (+ x y))

(define (step [x : i64]) : i64
  (+ x 1))

(defenum Callback
  (CallbackSome (-> i64 i64))
  (CallbackNone))

(define (use-callback [cb : Callback]) : i64
  (+
    (match cb
      [(CallbackSome run) (run 41)]
      [(CallbackNone) 0])
    (run 1 2)))

(define (main) : i64
  (with-scratch (use-callback (CallbackSome step)))
  0)