;; A reinitialized owned field is cleaned once, in reverse field order.
(define log : i64
  0)

(define (close-fd [fd : i64]) : unit
  (set! log (+ (* log 10) fd)))

(defstruct Handle
  (:cleanup close-handle)
  (fd i64 (:cleanup close-fd)))

(defstruct Two
  (:cleanup close-two)
  (a Handle (:owned))
  (b Handle (:owned)))

(define (main) : i64
  (let
    [t : Two (Two (Handle 1) (Handle 2))]
    (close-handle t.a)
    (set! t.a (Handle 5))
    (set! log 0)
    (close-two t)
    log))