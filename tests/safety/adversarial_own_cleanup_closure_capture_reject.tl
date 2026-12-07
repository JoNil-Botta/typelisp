;; A closure must not capture a cleanup-owning value.
(define closed : i64
  0)

(define (close-fd [fd : i64]) : unit
  (set! closed (+ closed 1)))

(defstruct Handle
  (:cleanup close-handle)
  (fd i64 (:cleanup close-fd)))

(define (main) : i64
  (with
    ([h (Handle 40) close-handle])
    (let
      [f : (-> i64)
        (lambda () : i64
          h.fd)]
      (f))))