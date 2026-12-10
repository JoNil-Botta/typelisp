(import stdlib.byte_buf as bb)
(import stdlib.debug)
(import stdlib.format as fmt)
(import stdlib.string)
(import stdlib.str_cat)

(defstruct Point
  (n i64))

(defstruct Item
  (:lifetimes a)
  (label (& a str)))

(defstruct BoxSlot
  (:lifetimes a)
  (stored (Box (& a i64))))

(defenum Choice
  (:lifetimes a)
  (Hold (&mut a i64)))

(import (stdlib.debug.derive (type (Item a))) as type-debug)
(import (stdlib.debug.derive (type (Choice a))) as choice)
(import (stdlib.debug.derive (type (Array (& a i64) 2))) as numbers)
(import (stdlib.debug.derive (type (Box (& a i64)))) as boxed)
(import (stdlib.debug.derive (type (& a Point))) as point)
(import (stdlib.debug.derive (type (&mut a Point))) as mutable-point)
(import (stdlib.debug.derive (type (& a str))) as text)
(import (stdlib.debug.derive (type (& a bytes))) as shared)
(import (stdlib.debug.derive (type (&mut a bytes))) as exclusive)

(define written : String
  "")

(define (record [_ctx : i64] [piece : String]) : i64
  (set! written (str_cat.str-cat written piece))
  0)

(define (context [depth : i64]) : fmt.DebugContext
  (fmt.DebugContext
    (fmt.DebugOptions
      (fmt.FormatOptions ' ' 0 0 false false 0 false 0)
      fmt.DebugDecimal)
    depth
    0
    false))

(define (point-depth? [p : (& a Point)] [depth : i64] [expected : String]) : bool
  (let
    [sink (fmt.formatter-writer 0 record)]
    (set! written "")
    (let
      [_point-result (point.debug-root (& p) (&mut sink) (context depth))]
      unit)
    (string.eq written expected)))

(define (mutable-depth? [p : (&mut a Point)]) : bool
  (let
    [sink (fmt.formatter-writer 0 record)]
    (set! written "")
    (let
      [_mutable-result (mutable-point.debug-root (& p) (&mut sink) (context 1))]
      unit)
    (fmt.debug-registration-call!
      (type (&mut a Point))
      p
      (&mut sink)
      (context 0))
    (and
      (string.eq written "Point { n: ... }...")
      (string.eq (fmt.format "{:?}" p) "Point { n: 7 }"))))

(define (views? [s : (& a str)] [r : (& a bytes)] [w : (&mut a bytes)]) : bool
  (let
    [sink (fmt.formatter-writer 0 record)]
    (set! written "")
    (let
      [_text-result (text.debug-root (& s) (&mut sink) (context 1))]
      unit)
    (let
      [_shared-result (shared.debug-root (& r) (&mut sink) (context 2))]
      unit)
    (let
      [_exclusive-result (exclusive.debug-root (& w) (&mut sink) (context 2))]
      unit)
    (and
      (string.eq written "\"abc\"[65][66]")
      (string.eq (fmt.format "{:?}" (Item s)) "Item { label: \"abc\" }"))))

(define (slots? [one : (& a i64)] [two : (&mut a i64)]) : bool
  (let
    [items : (Array (& a i64) 2) (array one one)]
    [holder : (BoxSlot a) (BoxSlot (box one))]
    [sink (fmt.formatter-writer 0 record)]
    [c : (Choice a) (Hold two)]
    (set! written "")
    (let
      [_boxed-result
        (boxed.debug-root (& holder.stored) (&mut sink) (context 2))]
      unit)
    (and
      (string.eq (fmt.format "{:?}" items) "[17, 17]")
      (string.eq written "17")
      (string.eq (fmt.format "{:X?}" c) "Hold(2A)"))))

(define (main) : i64
  (let
    [p (Point 7)]
    [n : i64 17]
    [m : i64 42]
    [s "abc"]
    [r (bb.from-string "A")]
    [w (bb.from-string "B")]
    (if (and
      (point-depth? (& p) 0 "...")
      (point-depth? (& p) 1 "Point { n: ... }")
      (point-depth? (& p) 2 "Point { n: 7 }")
      (mutable-depth? (&mut p))
      (slots? (& n) (&mut m))
      (views? (& s) (bb.as-bytes r) (bb.as-mut-bytes (&mut w))))
      42
      1)))