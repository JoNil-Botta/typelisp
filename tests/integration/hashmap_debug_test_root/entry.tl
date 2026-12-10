;; #11204: a test that Debug-formats a hashmap reaches the generated `debug-Map`
;; hook, whose expansion imports `stdlib.debug_unordered`; that module's use of
;; `format.debug-map` must survive test-harness pruning.
(import stdlib.format)
(import stdlib.hashmap)
(import stdlib.io)
(import stdlib.string)
(import (hashmap.hashmap i64 i64) as int-map)

(define (render) : String
  (let
    [m : int-map.Map (int-map.with-capacity 4)]
    (int-map.insert! m 9 90)
    (int-map.insert! m 5 50)
    (format.format "{:?}" m)))

(test
  map-debug-renders
  (if (string.eq (render) "{5: 50, 9: 90}")
    unit
    (io.panic "map debug mismatch")))

(define (main) : i64
  (if (string.eq (render) "{5: 50, 9: 90}")
    42
    1))