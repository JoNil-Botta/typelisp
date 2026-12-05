;; A local array the loop updates at literal lanes and leaves through two exits
;; (the loop test and a `break`), then read at a computed lane after the loop:
;; loop_promote keeps the lanes in vars inside the loop and writes them back on
;; both exit edges, so the computed read sees the final values either way.
(define (spin [rounds : i64] [stop : u32] [pick : i64]) : i64
  (let
    [s : (Array u32 4)
      (array (cast 1 : u32) (cast 2 : u32) (cast 3 : u32) (cast 4 : u32))]
    [r : i64 0]
    (while (< r rounds)
      (set! (array-ref s 0) (+ (array-ref s 0) (array-ref s 1)))
      (set! (array-ref s 1) (bit-xor (array-ref s 1) (array-ref s 2)))
      (set! (array-ref s 2) (+ (array-ref s 2) (array-ref s 3)))
      (set! (array-ref s 3) (bit-xor (array-ref s 3) (array-ref s 0)))
      (when (> (array-ref s 0) stop) (break))
      (+= r 1))
    (+ (cast (array-ref s pick) : i64) (* r 1000))))

(define (main) : i64
  (if (and
    (= (spin 0 (cast 100 : u32) 2) 3)
    (= (spin 3 (cast 4000000000 : u32) 0) 3010)
    (= (spin 3 (cast 4000000000 : u32) 3) 3009)
    (= (spin 50 (cast 30 : u32) 1) 4003)
    (= (spin 50 (cast 30 : u32) 3) 4048))
    42
    1))