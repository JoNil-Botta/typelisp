;; #7063 red-team control (same result in every --backend-mode): An i64 spmd-reduce max with a varying seed is exact for every prefix and suffix range.
(define (mx [xs : (& xs (__tl_dyn-array i64))] [s : i64] [e : i64] [seed : i64]) : i64
  (spmd-reduce max ([i : i64 s e]) seed (- (array-ref xs i) (* i 3))))

(define (checksum) : i64
  (let
    [xs : (__tl_dyn-array i64) (__tl_make-array i64 40)]
    [i : i64 0]
    [h : i64 0]
    (while (< i 40)
      (set!
        (array-ref xs i)
        (*
          (% (* i 7919) 41)
          (if (= (% i 2) 0)
            1
            -1)))
      (set! i (+ i 1)))
    (set! i 0)
    (while (< i 40)
      (set!
        h
        (+ (* h 5) (mx (& xs) i 40 -1000) (mx (& xs) 0 i -9223372036854775808)))
      (set! i (+ i 1)))
    (% h 256)))

;; Exit with the checksum reduced into 0..255 so every host reports the same status.
(define (main) : i64
  (% (+ (% (checksum) 256) 256) 256))