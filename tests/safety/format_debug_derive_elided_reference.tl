(import stdlib.debug)
(import stdlib.format)

(defstruct Marked
  (p (MutPtr i64)))

(import (stdlib.debug.derive (type (&mut m Marked))) as marked)

(define (at-limit
  [value : (&mut m Marked)]
  [sink : (&mut s format.Formatter)]
  [ctx : format.DebugContext]) : unit
  (let
    [empty (format.DebugContext ctx.options 0 0 false)]
    (format.debug-child! sink empty value)))

(define (main) : i64
  0)