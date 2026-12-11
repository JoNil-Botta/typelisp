;; C281: a payload binding does not shadow the same-named global in a nested
;; match of a sibling arm, so the call there still reaches the leaker.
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

(define (use-callback [cb : Callback] [cb2 : Callback]) : i64
  (match cb
    [(CallbackSome run) (run 41)]
    [(CallbackNone)
      (match cb2
        [(CallbackNone) (run 1 2)]
        [(CallbackSome f) (f 1)])]))

(define (main) : i64
  (with-scratch (use-callback (CallbackSome step) (CallbackNone)))
  0)