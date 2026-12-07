;; Empty views, slice rest patterns and reversed ranges are defined.
(import stdlib.iterator)

(define g : i64
  0)

(define (sum [xs : (& (Slice i64))]) : i64
  (match xs
    [(slice) 0]
    [(slice x & rest) (+ x (sum rest))]))

(define (main) : i64
  (set! g 4)
  (let
    [a : (Array i64 4) (array 1 2 3 4)]
    [empty (slice-view a g 0)]
    [s : i64 0]
    [down : i64 0]
    [i : u64 (cast 3 : u64)]
    (for [k (iterator.range 10 -5)]
      (set! s (+ s (array-ref a k))))
    (while (< (cast 0 : u64) (+ i (cast 1 : u64)))
      (set! down (+ down (array-ref a i)))
      (set! i (- i (cast 1 : u64))))
    (cond
      [(!= (length empty) 0) 1]
      [(!= (sum (slice-view a 1 3)) 9) 2]
      [(!= s 0) 3]
      [(!= down 10) 4]
      [else 0])))