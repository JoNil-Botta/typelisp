;; #7063 red-team control: A phi of an i8 sign extension and a u8 zero extension to i16 keeps both.
(define (f [c : bool] [a : i8] [b : u8]) : i64
  (let
    [v : i16
      (if c
        (cast a : i16)
        (cast b : i16))]
    (cast (cast v : u16) : i64)))

(define (main) : i64
  (let
    [x : i64 (f true (cast -1 : i8) (cast 255 : u8))]
    [y : i64 (f false (cast -1 : i8) (cast 255 : u8))]
    (if (and (= x 65535) (= y 255))
      1
      0)))