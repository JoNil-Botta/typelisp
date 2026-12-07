;; with cleanup runs on break through an enclosing with-arena.
(import stdlib.string)

(define closed : i64
  0)

(define (close-fd [fd : i64]) : unit
  (set! closed (+ closed fd)))

(defstruct Handle
  (:cleanup close-handle)
  (fd i64 (:cleanup close-fd)))

(define (main) : i64
  (let
    [i : i64 0]
    (while (< i 10)
      (with-arena
        r
        (with
          ([h (Handle 20) close-handle])
          (set! i (+ i (string.string-length (& (string.int->string 10)))))
          (when (>= i 4) (break)))))
    (+ closed (- i 2))))