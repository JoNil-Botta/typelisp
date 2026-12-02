(import stdlib.debug)
(import stdlib.format)
(import stdlib.string)

(defstruct Point
  (n i64))

(defstruct Views
  (:lifetimes a b p)
  (slice (& a (Slice i64)))
  (number (&mut b i64))
  (point (& p Point)))

(import (stdlib.debug.derive (type (Views a b p))) as view)
(import (stdlib.debug.derive (Box Point)) as boxed)
(import (stdlib.debug.derive (Slice i64)) as sliced)
(import (stdlib.debug.derive (Tuple)) as empty)
(import (stdlib.debug.derive (Tuple i64)) as single)
(import (stdlib.debug.derive (type (__tl_dyn-array i64))) as dynamic)
(import (stdlib.debug.derive (Array (Array i64 2) 2)) as rows)
(import (stdlib.debug.derive (Array i64 0)) as zero)

(define (views [n : (&mut b i64)]) : i64
  (let
    [p (Point 42)]
    [a : (Array i64 3) (array 13 14 15)]
    [s (slice-view a 1 2)]
    [v (Views s n (& p))]
    [b (box (Point 42))]
    [d (__tl_make-array i64 0)]
    [filled (__tl_make-array i64 2)]
    [none (slice-view a 1 0)]
    [empty-array : (Array i64 0) (array)]
    [matrix : (Array (Array i64 2) 2) (array (array 10 11) (array 14 15))]
    (set! (array-ref filled 0) 10)
    (set! (array-ref filled 1) 15)
    (if (and
      (string.eq
        (format.format "{:#?}/{:x?}/{:X?}" empty-array empty-array empty-array)
        "[]/[]/[]")
      (string.eq
        (format.format "{:#x?}" matrix)
        "[\n    [\n        0xa,\n        0xb,\n    ],\n    [\n        0xe,\n        0xf,\n    ],\n]")
      (string.eq
        (format.format "{:?}|{:x?}|{:X?}|{:#?}" filled filled filled filled)
        "[10, 15]|[a, f]|[A, F]|[\n    10,\n    15,\n]")
      (string.eq (format.format "{:?}/{:X?}/{:#?}" none none none) "[]/[]/[]")
      (string.eq
        (format.format "{:?}" v)
        "Views { slice: [14, 15], number: 11, point: Point { n: 42 } }")
      (string.eq
        (format.format "{:?}/{:?}/{:?}/{:?}" b (tuple) (tuple (cast 7 : i64)) d)
        "Point { n: 42 }/()/(7,)/[]"))
      42
      1)))

(define (main) : i64
  (let
    [n : i64 11]
    (views (&mut n))))