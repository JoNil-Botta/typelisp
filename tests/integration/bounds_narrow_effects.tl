;; A scanner loop for the unsigned loop-bound narrowing (bounds_narrow): the
;; index advances by a data-dependent amount, the element check is the body's
;; first effect, and every iteration prints and stores before advancing. With a
;; bound past the array the check fails on a later iteration, so the output of
;; the earlier iterations must precede the same trap at every opt level.
(import stdlib.io)
(import stdlib.string)

(define seen : i64
  0)

(define (walk [a : (& (Array i64 8))] [n : i64]) : i64
  (let
    [i : i64 0]
    [acc : i64 0]
    (while (< i n)
      (let
        [v : i64 (array-ref a i)]
        (io.write-print-signed 1 true v)
        (set! seen (+ seen 1))
        (set! acc (+ acc v))
        (set!
          i
          (if (= (bit-and v 1) 0)
            (+ i 1)
            (+ i 2)))))
    acc))

(define (main) : i64
  (if (!= (io.arg-count) 2)
    1
    (let
      [a : (Array i64 8) (array 1 4 7 10 13 16 19 22)]
      [total : i64 (walk (& a) (string.>int (io.arg 1)))]
      (io.print-format "{} {}\n" total seen)
      42)))