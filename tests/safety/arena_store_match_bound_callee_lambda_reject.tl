;; C281: a function payload holding a leaking lambda is reached through the
;; payload's signature bucket, so the call under a scoped arena stays E0205.
(import stdlib.string)

(define leaked : String
  "")

(defenum Callback
  (CallbackSome (-> i64 i64))
  (CallbackNone))

(define (callback) : Callback
  (CallbackSome
    (lambda ([x : i64]) : i64
      (set! leaked (string.append "leak-" "lambda"))
      x)))

(define (use-callback) : i64
  (match (callback)
    [(CallbackSome run) (run 41)]
    [(CallbackNone) 0]))

(define (main) : i64
  (with-scratch (use-callback))
  0)