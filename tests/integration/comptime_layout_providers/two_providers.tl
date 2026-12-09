;; Two providers generate same-named instances of their own `cell` functor:
;; both instance modules end in `generated.i64` and both declare `Cell`. Each
;; keeps its own layout, which comptime `size-of`, `align-of` and `offset-of`
;; report as the runtime values have it, directly and as fields (#8105).
(import stdlib.io)
(import stdlib.string)
(import provider_a)
(import provider_b)
(import (provider_a.cell i64) as cell_a)
(import (provider_b.cell i64) as cell_b)

(defstruct Both
  (pre u8)
  (a cell_a.Cell)
  (b cell_b.Cell)
  (post u8))

(defmacro (address [place : Expr]) : Expr
  `(unsafe
    (cast (ptr->int (ptr-cast (ptr-addr-of ,place) : (Ptr u8))) : i64)))

(define (ok [consistent : bool]) : String
  (if consistent
    "ok"
    "MISMATCH"))

(define (main) : i64
  (let
    [as (array (cell_a.make 5) (cell_a.make 6))]
    [bs (array (cell_b.make 5) (cell_b.make 6))]
    [boths
      (array
        (Both 1 (cell_a.make 7) (cell_b.make 8) 2)
        (Both 3 (cell_a.make 9) (cell_b.make 10) 4))]
    [a-base : i64 (address (array-ref as 0))]
    [b-base : i64 (address (array-ref bs 0))]
    [both-base : i64 (address (array-ref boths 0))]
    [a-stride : i64 (- (address (array-ref as 1)) a-base)]
    [b-stride : i64 (- (address (array-ref bs 1)) b-base)]
    [a-value : i64 (- (address (array-ref as 0).value) a-base)]
    [b-tag : i64 (- (address (array-ref bs 0).tag) b-base)]
    [both-b : i64 (- (address (array-ref boths 0).b) both-base)]
    [both-post : i64 (- (address (array-ref boths 0).post) both-base)]
    [both-stride : i64 (- (address (array-ref boths 1)) both-base)]
    (io.print-format
      "a {} {} {}\n"
      (string.int->string (comptime (size-of (type cell_a.Cell))))
      (string.int->string (comptime (offset-of (type cell_a.Cell) value)))
      (ok
        (and
          (= (comptime (size-of (type cell_a.Cell))) a-stride)
          (= (comptime (offset-of (type cell_a.Cell) value)) a-value)
          (= (comptime (align-of (type cell_a.Cell))) 8))))
    (io.print-format
      "b {} {} {}\n"
      (string.int->string (comptime (size-of (type cell_b.Cell))))
      (string.int->string (comptime (offset-of (type cell_b.Cell) tag)))
      (ok
        (and
          (= (comptime (size-of (type cell_b.Cell))) b-stride)
          (= (comptime (offset-of (type cell_b.Cell) tag)) b-tag))))
    (io.print-format
      "both {} {} {}\n"
      (string.int->string (comptime (offset-of (type Both) b)))
      (string.int->string (comptime (offset-of (type Both) post)))
      (ok
        (and
          (= (comptime (offset-of (type Both) b)) both-b)
          (= (comptime (offset-of (type Both) post)) both-post)
          (= (comptime (size-of (type Both))) both-stride))))
    (if (and
      (= (array-ref as 1).value 6)
      (= (array-ref bs 1).hi 3)
      (= (array-ref boths 1).b.value 10))
      0
      1)))