;; #7063 red-team controls: a dense literal match on a i32 scrutinee (jump table) selects
;; exactly the listed arms around the range edges.
(define (chk [k : i64] [got : i64] [want : i64] [st : i64]) : i64
  (if (and (= st 42) (!= got want))
    (+ 100 k)
    st))

(define (c1 [x : i32]) : i64
  (match x
    [-3 1]
    [-2 2]
    [-1 3]
    [0 4]
    [1 5]
    [2 6]
    [_ 0]))

(define (main) : i64
  (let
    [vals : (Array i32 12) (array -6 -5 -4 -3 -2 -1 0 1 2 3 4 5)]
    [w1 : (Array i64 12) (array 0 0 0 1 2 3 4 5 6 0 0 0)]
    [st : i64 42]
    [i : i64 0]
    (while (< i 12)
      (let
        [x : i32 (array-ref vals i)]
        (set! st (chk 1 (c1 x) (array-ref w1 i) st))
        (set! i (+ i 1))))
    st))