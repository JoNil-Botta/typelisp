(import stdlib.debug)
(import stdlib.format)
(import stdlib.string)

(defstruct Point
  (n i64))

(import (stdlib.debug.derive (type (& p Point))) as registered)
(import (stdlib.debug.derive (type (&mut q Point))) as mutable)
(import (stdlib.debug.derive Point) as ordinary)
(import (stdlib.debug.derive String) as text)

(define calls : i64
  0)

(define (observe [p : (& p Point)]) : (& p Point)
  (+= calls 1)
  p)

(define (observe-mut [p : (&mut p Point)]) : (&mut p Point)
  (+= calls 1)
  p)

(define (display [p : (& p Point)]) : String
  (format.format "{:?}" (observe p)))

(define (replay [p : (&mut p Point)]) : bool
  (let
    [ok
      (let
        [plan (format.args "{0:?}/{0:X?}" (observe-mut (&mut (deref p))))]
        [first (format.format plan)]
        [again (format.format plan)]
        (and
          (string.eq first "Point { n: 7 }/Point { n: 7 }")
          (string.eq again first)))]
    (set! p.n 8)
    ok))

(define (main) : i64
  (let
    [p (Point 7)]
    (if (and
      (string.eq (display (& p)) "Point { n: 7 }")
      (= calls 1)
      (replay (&mut p))
      (= calls 2)
      (= p.n 8))
      42
      1)))