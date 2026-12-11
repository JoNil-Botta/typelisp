;; C281: a function payload bound by a variant pattern on a borrowed
;; scrutinee has the payload's declared type, so the call reaches only its
;; signature bucket and not an address-taken leaker of another signature.
(import stdlib.string)

(define leaked : String
  "")

(define (leak-flag [_x : i64] [_y : i64]) : bool
  (set! leaked (string.append "leak-" "flag"))
  true)

(define (step [x : i64]) : i64
  (+ x 1))

(defenum Callback
  (CallbackSome (-> i64 i64))
  (CallbackNone))

(define (use-callback [callback : Callback]) : i64
  (match (& callback)
    [(CallbackSome run) (run 41)]
    [(CallbackNone) 0]))

(define (main) : i64
  (let
    [_keep : (-> i64 i64 bool) leak-flag]
    (with-scratch (use-callback (CallbackSome step)))))