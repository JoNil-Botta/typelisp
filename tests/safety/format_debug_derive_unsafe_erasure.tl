(import stdlib.debug)

(defstruct Pointer
  (value (Ptr i64)))

(import (stdlib.debug.derive Pointer) as registered)

(define (main) : i64
  (unsafe
    (let
      [writer registered.debug-root]
      42)))