;; Generated Map Debug orders entries by their rendered keys, then values, in
;; the active mode; derived values nest in compact and pretty Debug. Rust leaves
;; HashMap order unspecified; these inputs render in BTreeMap order.
(import stdlib.debug)
(import stdlib.format)
(import stdlib.hashmap)
(import stdlib.io)

(defstruct Point
  (x i64)
  (y i64))

(import (stdlib.debug.derive Point) as point-debug)
(import (hashmap.hashmap String i64) as text-map)
(import (hashmap.hashmap String Point) as point-map)
(import (hashmap.hashmap i64 i64) as int-map)

(define (main) : unit
  (let
    [direct : text-map.Map (text-map.with-capacity 4)]
    [reversed : text-map.Map (text-map.with-capacity 4)]
    [points : point-map.Map (point-map.with-capacity 4)]
    [hex : int-map.Map (int-map.with-capacity 4)]
    [empty : int-map.Map (int-map.new)]
    (text-map.insert! direct "a" 1)
    (text-map.insert! direct "e" 2)
    (text-map.insert! reversed "e" 2)
    (text-map.insert! reversed "x" 0)
    (text-map.insert! reversed "a" 1)
    (text-map.remove! reversed "x")
    (point-map.insert! points "q" (Point 1 2))
    (point-map.insert! points "p" (Point 3 4))
    (int-map.insert! hex 9 16)
    (int-map.insert! hex 5 255)
    (io.println
      "{}"
      (format.format
        "{0:?}|{1:?}|{2:?}|{3:?}|{3:x?}|{3:X?}|{4:?}|{4:#?}\n{2:#?}"
        direct
        reversed
        points
        hex
        empty))))