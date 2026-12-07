;; A match binder through & keeps the scrutinee borrowed.
(import stdlib.string)

(defenum MaybeS
  (SomeS String)
  (NoneS))

(define (main) : i64
  (let
    [m : MaybeS (SomeS (string.int->string 12345))]
    (match (& m)
      [(SomeS s)
        (set! m (NoneS))
        (string.string-length s)]
      [(NoneS) 0])))