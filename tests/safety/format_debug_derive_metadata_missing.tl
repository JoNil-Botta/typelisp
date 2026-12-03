(import stdlib.format)
(import format_debug_effect_fixture as fixture)

(defstruct Item
  (n i64))

(import (fixture.unsafe-registration Item (begin)) as registered)

(define (main) : i64
  (format.format "{:?}" (Item 1))
  0)