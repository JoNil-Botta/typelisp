;; A borrowed hashmap value blocks an insert into the map.
(import stdlib.hashmap)
(import stdlib.string)
(import (hashmap.hashmap i64 String) as m)

(define (main) : i64
  (let
    [map : m.Map (m.new)]
    (m.insert-ref! (&mut map) 1 (string.int->string 12345))
    (match (m.get-value-borrowed (& map) 1)
      [(m.BorrowedValueFound s)
        (m.insert-ref! (&mut map) 2 (string.int->string 9))
        (string.string-length s)]
      [(m.BorrowedValueMissing) 0])))