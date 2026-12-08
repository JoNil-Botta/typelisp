;; A reference-capturing closure escapes as an enum payload.
(defenum Cb
  (None)
  (Some (-> i64)))

(define (mk) : Cb
  (let
    [n : i64 42]
    [r : (& n i64) (& n)]
    (Cb.Some
      (lambda () : i64
        (deref r)))))

(define (main) : i64
  (match (mk)
    [(Cb.Some f) (f)]
    [(Cb.None) 0]))