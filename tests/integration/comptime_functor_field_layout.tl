;; Comptime `offset-of`, `size-of` and `align-of` on aggregates whose fields
;; hold a functor instance agree with the layout of runtime values: the field
;; occupies the instance's whole size, directly, wrapped in a tuple, nested in
;; another struct, or as an enum payload (#11055). A transformer body that
;; queries after the instance is generated, and a type naming an alias
;; imported only at the end of the file, reach the same layout. Before that
;; import is reached, the fields ahead of its type still have known offsets.
(import stdlib.comptime)
(import stdlib.io)
(import stdlib.string)
(import stdlib.vector)
(import (vector.vector i64 core) as ints)

(defstruct Direct
  (pre u8)
  (f ints.Vec)
  (post u8))

(defstruct Wrapped
  (pre u8)
  (f (Tuple u8 ints.Vec))
  (post u8))

(defstruct Inner
  (pre u8)
  (v ints.Vec))

(defstruct Nested
  (pre u8)
  (f Inner)
  (post u8))

(defenum MaybeVec
  (Nothing)
  (Just ints.Vec))

(defstruct Payload
  (pre u8)
  (f MaybeVec)
  (post u8))

;; `late` is imported at the end of the file. Its `Vec` has the layout of
;; `ints.Vec`, so `Late` is laid out as `Direct` is.
(defstruct Late
  (pre u8)
  (f late.Vec)
  (post u8))

(defstruct LateHead
  (tag u8)
  (n i32)
  (f late.Vec))

(defmacro (address [place : Expr]) : Expr
  `(unsafe
    (cast (ptr->int (ptr-cast (ptr-addr-of ,place) : (Ptr u8))) : i64)))

;; Compare the comptime layout of `holder-type`, whose field `f` has type
;; `field-type`, with two adjacent runtime values in a fixed array: the
;; offsets of `f` and `post`, and the stride between the two elements.
(defmacro (report
  [name : Expr]
  [holder-type : Expr]
  [field-type : Expr]
  [pair : Expr]) : Expr
  `(let
    [base : i64 (address (array-ref ,pair 0))]
    [field : i64 (- (address (array-ref ,pair 0).f) base)]
    [post : i64 (- (address (array-ref ,pair 0).post) base)]
    [stride : i64 (- (address (array-ref ,pair 1)) base)]
    [field-size : i64 (comptime (size-of (type ,field-type)))]
    [field-align : i64 (comptime (align-of (type ,field-type)))]
    [consistent : bool
      (and
        (= (comptime (offset-of (type ,holder-type) f)) field)
        (= (comptime (offset-of (type ,holder-type) post)) post)
        (= (comptime (size-of (type ,holder-type))) stride)
        (= (comptime (align-of (type ,holder-type))) field-align)
        (= post (+ field field-size))
        (= (% field field-align) 0))]
    (io.print-format
      "{} {} {} {}\n"
      ,name
      (string.int->string post)
      (string.int->string stride)
      (if consistent
        "ok"
        "MISMATCH"))))

;; Plain comptime folds: a macro operand would be checked before expansion
;; reaches the `late` import.
(define (late-consistent) : bool
  (if (=
    (comptime (offset-of (type Late) post))
    (comptime (offset-of (type Direct) post)))
    (= (comptime (size-of (type Late))) (comptime (size-of (type Direct))))
    false))

;; Queried in a transformer body, before expansion reaches the `late` import.
(defmacro (late-head-n) : i64
  (comptime.expr-int (offset-of (type LateHead) n)))

;; Queried in a transformer body, after the instance is generated.
(defmacro (direct-post) : i64
  (comptime.expr-int (offset-of (type Direct) post)))

(defmacro (nested-size) : i64
  (comptime.expr-int (size-of (type Nested))))

(define (main) : i64
  (let
    [direct (array (Direct 1 (ints.new) 2) (Direct 3 (ints.new) 4))]
    [wrapped
      (array
        (Wrapped 1 (tuple 2 (ints.new)) 3)
        (Wrapped 4 (tuple 5 (ints.new)) 6))]
    [nested
      (array
        (Nested 1 (Inner 2 (ints.new)) 3)
        (Nested 4 (Inner 5 (ints.new)) 6))]
    [payload (array (Payload 1 (Just (ints.new)) 2) (Payload 3 (Nothing) 4))]
    (report "direct" Direct ints.Vec direct)
    (report "tuple" Wrapped (Tuple u8 ints.Vec) wrapped)
    (report "nested" Nested Inner nested)
    (report "enum" Payload MaybeVec payload)
    (io.print-format
      "late {}\n"
      (if (late-consistent)
        "ok"
        "MISMATCH"))
    (io.print-format
      "macro {} {} {}\n"
      (string.int->string (direct-post))
      (string.int->string (nested-size))
      (string.int->string (late-head-n)))
    0))

(import (vector.vector u8 core) as late)