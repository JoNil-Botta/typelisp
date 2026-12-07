;; #7063 red-team control: A division by a loop-invariant divisor guarded by a varying test is not hoisted out of its guard (divisor 0 runs zero times).
(define (f [d : i64] [n : i64]) : i64
  (let
    [s : i64 0]
    [i : i64 0]
    (while (< i n)
      (when (!= d 0) (set! s (+ s (/ 1000 d))))
      (set! i (+ i 1)))
    s))

(define (checksum) : i64
  (+ (f 0 10) (f 7 3) (f -3 2)))

;; Exit with the checksum reduced into 0..255 so every host reports the same status.
(define (main) : i64
  (% (+ (% (checksum) 256) 256) 256))