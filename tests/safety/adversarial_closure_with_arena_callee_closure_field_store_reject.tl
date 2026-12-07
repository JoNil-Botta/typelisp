;; A closure built inside with-arena is stored into an outer struct field.
(defstruct H
  (f (-> i64)))

(define (zero) : i64
  0)

(define (mk [n : i64]) : (-> i64)
  (lambda () : i64
    n))

(define (main) : i64
  (let
    [h : H (H zero)]
    (with-arena phase (set! h.f (mk 42)))
    (h.f)))