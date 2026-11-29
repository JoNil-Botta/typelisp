;; Sixteen scalar words and a loop counter cross the entry and back edges.
;; Keeping the input words live for the final sums forces spill-to-spill copies.
(define (mix [input : (& (Array u32 12))] [rounds : i64]) : bool
  (let
    [init4 : u32 (array-ref input 0)]
    [init5 : u32 (array-ref input 1)]
    [init6 : u32 (array-ref input 2)]
    [init7 : u32 (array-ref input 3)]
    [init8 : u32 (array-ref input 4)]
    [init9 : u32 (array-ref input 5)]
    [init10 : u32 (array-ref input 6)]
    [init11 : u32 (array-ref input 7)]
    [init12 : u32 (array-ref input 8)]
    [init13 : u32 (array-ref input 9)]
    [init14 : u32 (array-ref input 10)]
    [init15 : u32 (array-ref input 11)]
    [x0 : u32 1634760805]
    [x1 : u32 857760878]
    [x2 : u32 2036477234]
    [x3 : u32 1797285236]
    [x4 : u32 init4]
    [x5 : u32 init5]
    [x6 : u32 init6]
    [x7 : u32 init7]
    [x8 : u32 init8]
    [x9 : u32 init9]
    [x10 : u32 init10]
    [x11 : u32 init11]
    [x12 : u32 init12]
    [x13 : u32 init13]
    [x14 : u32 init14]
    [x15 : u32 init15]
    [r : i64 0]
    (while (< r rounds)
      (set! x0 (+ x0 x5))
      (set! x1 (bit-xor x1 x6))
      (set! x2 (+ x2 x7))
      (set! x3 (bit-xor x3 x8))
      (set! x4 (+ x4 x9))
      (set! x5 (bit-xor x5 x10))
      (set! x6 (+ x6 x11))
      (set! x7 (bit-xor x7 x12))
      (set! x8 (+ x8 x13))
      (set! x9 (bit-xor x9 x14))
      (set! x10 (+ x10 x15))
      (set! x11 (bit-xor x11 x0))
      (set! x12 (+ x12 x1))
      (set! x13 (bit-xor x13 x2))
      (set! x14 (+ x14 x3))
      (set! x15 (bit-xor x15 x4))
      (+= r 1))
    (and
      (= x0 1634760847)
      (= x1 1380981771)
      (= x2 2894238147)
      (= x3 306333728)
      (= (+ x4 init4) 1797285285)
      (= (+ x5 init5) 18)
      (= (+ x6 init6) 1634760848)
      (= (+ x7 init7) 1432399001)
      (= (+ x8 init8) 2036477377)
      (= (+ x9 init9) 3177230215)
      (= (+ x10 init10) 59)
      (= (+ x11 init11) 1634760866)
      (= (+ x12 init12) 3096503556)
      (= (+ x13 init13) 2894238144)
      (= (+ x14 init14) 3900904225)
      (= (+ x15 init15) 1797285318))))

(define (main) : i64
  (let
    [input : (Array u32 12) (array 4 5 6 7 8 9 10 11 12 13 14 15)]
    (if (mix (& input) 3)
      42
      1)))