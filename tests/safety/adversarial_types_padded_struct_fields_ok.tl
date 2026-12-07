;; A struct with padding between mixed-width fields keeps each field's sign and width.
(defstruct M
  (a u8)
  (b i64)
  (c u8)
  (d i32)
  (e u16))

(define (main) : i64
  (let
    [m : M
      (M (cast 255 : u8) -1 (cast 7 : u8) (cast -2 : i32) (cast 65535 : u16))]
    (if (and
      (= (cast m.a : i64) 255)
      (and
        (= m.b -1)
        (and
          (= (cast m.c : i64) 7)
          (and (= (cast m.d : i64) -2) (= (cast m.e : i64) 65535)))))
      1
      0)))