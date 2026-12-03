(import stdlib.debug)
(import stdlib.format)

(defstruct Point
  (raw (Ptr i64)))

(import (stdlib.debug.derive (type (&mut a Point))) as registered)

(define (write
  [p : (&mut a Point)]
  [sink : (&mut s format.Formatter)]
  [ctx : format.DebugContext]) : format.FormatResult
  (registered.debug-root (& p) sink ctx))

(define (main) : i64
  0)