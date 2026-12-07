;; with cleanup runs on return from a match inside a loop.
(define closed : i64
  0)

(define (close-fd [fd : i64]) : unit
  (set! closed (+ closed fd)))

(defstruct Handle
  (:cleanup close-handle)
  (fd i64 (:cleanup close-fd)))

(defenum E
  (A i64)
  (B))

(define (work) : i64
  (let
    [i : i64 0]
    (while (< i 10)
      (with
        ([h (Handle 20) close-handle])
        (set! i (+ i 1))
        (match (if (= i 2)
          (A 2)
          (B))
          [(A n) (return n)]
          [(B) unit])))
    99))

(define (main) : i64
  (+ (work) closed))