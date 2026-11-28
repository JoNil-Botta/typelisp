(import stdlib.comptime)

(defmacro (identity-module [T : type]) : Module
  `(begin
    (module generated.unit_identity)
    (define (identity [value : ,T]) : ,T
      value)))

(import (identity-module unit) as units)

(test
  bare-unit-type-and-value
  (let
    [value : unit (units.identity unit)]
    value))