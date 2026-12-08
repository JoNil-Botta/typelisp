;; A program that never loads stdlib.format pays nothing for generated
;; Map/Set Debug: no owner hook is emitted and no Debug runtime is loaded.
(import stdlib.comptime)
(import stdlib.hashmap)
(import stdlib.set)
(import (hashmap.hashmap i64 i64) as int-map)
(import (set.set i64) as int-set)

;; Count of the Debug modules and hooks present at expansion time.
(defmacro (debug-loaded-count) : i64
  (let
    [count : i64 0]
    (when
      (comptime.module-value? "stdlib.format" "debug-hook-tail")
      (set! count (+ count 1)))
    (when
      (comptime.module-value? "stdlib.debug_unordered" "finish-map!")
      (set! count (+ count 1)))
    (when
      (comptime.module-value? "stdlib.hashmap.generated.i64.i64" "debug-Map")
      (set! count (+ count 1)))
    (when
      (comptime.module-value? "stdlib.set.generated.i64" "debug-Set")
      (set! count (+ count 1)))
    (comptime.expr-int count)))

(define (main) : i64
  (let
    [m : int-map.Map (int-map.new)]
    [s : int-set.Set (int-set.new)]
    (int-map.insert-ref! (&mut m) 5 37)
    (int-set.insert-ref! (&mut s) 5)
    (if (and
      (= (int-map.lookup-value-or (int-map.get (& m) 5) 0) 37)
      (int-set.contains? (& s) 5))
      (+ 42 (debug-loaded-count))
      1)))