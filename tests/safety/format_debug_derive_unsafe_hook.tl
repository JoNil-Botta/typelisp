(import stdlib.debug)
(import stdlib.format)

(defstruct Scalar
  (n i64))

(unsafe
  (define (debug-Scalar
    [_ : (& Scalar)]
    [sink : (&mut format.Formatter)]
    [_ctx : format.DebugContext]) : format.FormatResult
    (format.formatter-result sink)))

(defstruct Outer
  (xs (__tl_dyn-array (Tuple Scalar))))

(import (stdlib.debug.derive Outer) as registered)

(define (main) : i64
  (let
    [empty (__tl_make-array (Tuple Scalar) 0)]
    [value (Outer empty)]
    (format.format "{:?}" value)
    42))