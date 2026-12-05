;: Rounding a capacity past the largest i64 power of two traps with the
;: checked-size diagnostic before allocation instead of doubling forever.
(import stdlib.hashmap)
(import (hashmap.hashmap i64 i64) as map)

(define (main) : i64
  (let
    [m : map.Map (map.with-capacity 9223372036854775807)]
    (map.len (& m))))