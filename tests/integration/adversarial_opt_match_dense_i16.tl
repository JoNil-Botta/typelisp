;; #7063 red-team controls: a dense literal match on a i16 scrutinee (jump table) selects
;; exactly the listed arms around the range edges.
(define (chk [k : i64] [got : i64] [want : i64] [st : i64]) : i64
  (if (and (= st 42) (!= got want))
    (+ 100 k)
    st))

(define (c1 [x : i16]) : i64
  (match x
    [32763 1]
    [32764 2]
    [32765 3]
    [32766 4]
    [32767 5]
    [_ 0]))

(define (main) : i64
  (let
    [vals : (Array i16 8)
      (array 32760 32761 32762 32763 32764 32765 32766 32767)]
    [w1 : (Array i64 8) (array 0 0 0 1 2 3 4 5)]
    [st : i64 42]
    [i : i64 0]
    (while (< i 8)
      (let
        [x : i16 (array-ref vals i)]
        (set! st (chk 1 (c1 x) (array-ref w1 i) st))
        (set! i (+ i 1))))
    st))