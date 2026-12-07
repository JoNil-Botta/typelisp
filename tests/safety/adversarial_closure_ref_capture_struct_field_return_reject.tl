;; A reference-capturing closure escapes in a returned struct field.
(defstruct Holder
  (f (-> i64)))

(define (mk) : Holder
  (let
    [n : i64 42]
    [r : (& n i64) (& n)]
    (Holder
      (lambda () : i64
        (deref r)))))

(define (main) : i64
  (let
    [h : Holder (mk)]
    (h.f)))