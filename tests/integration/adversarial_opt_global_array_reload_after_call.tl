;; #7063 red-team control: A global i32 array element read before and after a call that stores to it is loaded again.
(define g : (Array i32 3)
  (array 1 2 3))

(define (poke [k : i64]) : unit
  (set! (array-ref g k) (cast -7 : i32)))

(define (main) : i64
  (let
    [s : i64 0]
    [k : i64 0]
    (while (< k 3)
      (let
        [before : i32 (array-ref g 2)]
        (poke k)
        (set!
          s
          (+ (* s 100) (cast before : i64) (* 10 (cast (array-ref g 2) : i64)))))
      (set! k (+ k 1)))
    (% s 256)))