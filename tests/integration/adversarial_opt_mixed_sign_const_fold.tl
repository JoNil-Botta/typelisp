;; #7063 red-team control: Constant folds of compares across narrowing and sign-changing casts.
(define (main) : i64
  (let
    [a : i64
      (if (< (cast -1 : u32) (cast 1 : u32))
        1
        0)]
    [b : i64
      (if (> (cast (cast -1 : i8) : u16) (cast 255 : u16))
        2
        0)]
    [c : i64
      (if (< (cast (cast 200 : u8) : i8) (cast 0 : i8))
        4
        0)]
    [d : i64
      (if (= (cast (cast -129 : i8) : i64) 127)
        8
        0)]
    [e : i64
      (if (> (cast (cast 128 : i8) : i64) 0)
        16
        0)]
    (+ a b c d e)))