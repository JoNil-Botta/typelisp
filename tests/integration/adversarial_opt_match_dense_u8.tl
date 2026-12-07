;; #7063 red-team controls: a dense literal match on a u8 scrutinee (jump table) selects
;; exactly the listed arms around the range edges.
(define (chk [k : i64] [got : i64] [want : i64] [st : i64]) : i64
  (if (and (= st 42) (!= got want))
    (+ 100 k)
    st))

(define (c1 [x : u8]) : i64
  (match x
    [250 1]
    [251 2]
    [252 3]
    [253 4]
    [254 5]
    [255 6]
    [_ 0]))

(define (main) : i64
  (let
    [vals : (Array u8 9) (array 247 248 249 250 251 252 253 254 255)]
    [w1 : (Array i64 9) (array 0 0 0 1 2 3 4 5 6)]
    [st : i64 42]
    [i : i64 0]
    (while (< i 9)
      (let
        [x : u8 (array-ref vals i)]
        (set! st (chk 1 (c1 x) (array-ref w1 i) st))
        (set! i (+ i 1))))
    st))