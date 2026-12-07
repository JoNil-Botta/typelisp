;; with cleanup runs on try propagation through with-arena.
(define closed : i64
  0)

(define (close-fd [fd : i64]) : unit
  (set! closed (+ closed fd)))

(defstruct Handle
  (:cleanup close-handle)
  (fd i64 (:cleanup close-fd)))

(defenum Res
  (OkR i64)
  (ErrR i64))

(define (bad) : Res
  (ErrR 2))

(define (work) : Res
  (with-arena r (with ([h (Handle 40) close-handle]) (OkR (try (bad))))))

(define (main) : i64
  (match (work)
    [(OkR n) 0]
    [(ErrR e) (+ e closed)]))