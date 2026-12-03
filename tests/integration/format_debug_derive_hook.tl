(import stdlib.format)
(import stdlib.debug)
(import stdlib.string)

(defstruct Leaf
  (p (Ptr i64)))

(defstruct Pair
  (left Leaf)
  (right Leaf))

(define calls : i64
  0)
(define fail-hook : bool
  false)

;; lint-allow: function-name-case -- the hook name includes its nominal type.
(define (debug-Leaf
  [_v : (& Leaf)]
  [sink : (&mut sink format.Formatter)]
  [_ctx : format.DebugContext]) : format.FormatResult
  (+= calls 1)
  (format.formatter-write-string! sink "leaf")
  (if fail-hook
    (format.FormatErr 77)
    (format.formatter-result sink)))

(import (stdlib.debug.derive Pair) as reg)
(import (stdlib.debug.derive Leaf) as regleaf)

(define (accept [_context : i64] [_data : String]) : i64
  0)

(define (first-error? [v : (& v Pair)]) : bool
  (set! fail-hook true)
  (match (format.format-write-callback-dispatch
    "{:?}{:?}"
    (operands v v)
    0
    accept
    0)
    [(FormatErr n) (= n 77)]
    [_ false]))

(define (main) : i64
  (let
    [p
      (unsafe
        (int->ptr 1 : (Ptr i64)))]
    [v (Pair (Leaf p) (Leaf p))]
    (if (and
      (string.eq (format.format "{:?}" v) "Pair { left: leaf, right: leaf }")
      (= calls 2)
      (first-error? (& v))
      (= calls 3))
      42
      1)))