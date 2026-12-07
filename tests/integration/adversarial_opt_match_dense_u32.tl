;; #7063 red-team controls: a dense literal match on a u32 scrutinee (jump table) selects
;; exactly the listed arms around the range edges.
(define (chk [k : i64] [got : i64] [want : i64] [st : i64]) : i64
  (if (and (= st 42) (!= got want))
    (+ 100 k)
    st))

(define (c1 [x : u32]) : i64
  (match x
    [2147483645 1]
    [2147483646 2]
    [2147483647 3]
    [2147483648 4]
    [2147483649 5]
    [2147483650 6]
    [_ 0]))

(define (main) : i64
  (let
    [vals : (Array u32 12)
      (array
        2147483642
        2147483643
        2147483644
        2147483645
        2147483646
        2147483647
        2147483648
        2147483649
        2147483650
        2147483651
        2147483652
        2147483653)]
    [w1 : (Array i64 12) (array 0 0 0 1 2 3 4 5 6 0 0 0)]
    [st : i64 42]
    [i : i64 0]
    (while (< i 12)
      (let
        [x : u32 (array-ref vals i)]
        (set! st (chk 1 (c1 x) (array-ref w1 i) st))
        (set! i (+ i 1))))
    st))