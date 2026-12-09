(import stdlib.byte_buf as bytes)
(import stdlib.byte_buf_core as core)
(import stdlib.string)
(import stdlib.eq)
(import stdlib.hashmap)
(import (eq.eq String) as text-eq)
(import (eq.eq i64) as number-eq)
(import (hashmap.hashmap i64 i64) as counts)

(define (main) : i64
  (let
    [buf (bytes.with-capacity 2)]
    [builder (core.byte-buf-builder-with-capacity 2)]
    [map (counts.with-capacity 8)]
    [second-key : i64 103079215105]
    [replacement-key : i64 176093659137]
    (unless (= (bytes.len (& buf)) 0) (return 1))
    (set! buf (bytes.append-string buf "ab"))
    (unless (= (bytes.len (& buf)) 2) (return 2))
    (let
      [live (bytes.as-bytes (& buf))]
      (unless (= (bytes.bytes-length live) 2) (return 3))
      (unless (= (bytes.bytes-ref live 1) (cast 98 : u8)) (return 4)))
    (let
      [live (bytes.as-mut-bytes (&mut buf))]
      (bytes.bytes-set! live 0 (cast 65 : u8)))
    (unless (string.eq (bytes.to-string buf) "Ab") (return 5))
    (unless (= (core.byte-buf-builder-len (& builder)) 0) (return 6))
    (core.byte-buf-builder-append-string (&mut builder) "AB")
    (unless (= (core.byte-buf-builder-len (& builder)) 2) (return 7))
    (let
      [before (core.byte-buf-builder-finish-string (& builder))]
      (core.byte-buf-builder-push (&mut builder) (cast 67 : u8))
      (unless (text-eq.eq (& before) "AB") (return 8))
      (unless
        (text-eq.eq? (core.byte-buf-builder-finish-string (& builder)) "ABC")
        (return 9)))
    ;; These keys differ from 1 only above bit 32 and still share its home slot.
    (unless (= (counts.capacity (& map)) 8) (return 15))
    (unless (= (counts.hash-key second-key) second-key) (return 16))
    (unless (= (counts.hash-key -1) -1) (return 17))
    (unless (= (counts.slot-index 1 7) 5) (return 18))
    (unless (= (counts.slot-index 9 7) 7) (return 19))
    (unless (= (counts.slot-index second-key 7) 5) (return 20))
    (unless (= (counts.slot-index replacement-key 7) 5) (return 21))
    (unless (= (counts.slot-index -1 15) 9) (return 22))
    (unless (= (counts.slot-index -1 0) 0) (return 23))
    (counts.insert! map 1 11)
    (counts.insert! map second-key 22)
    (unless (= (counts.find-index (& map) second-key) 6) (return 24))
    (counts.remove! map 1)
    (unless (= (counts.deleted (& map)) 1) (return 25))
    (unless (= (counts.get-value-or (& map) second-key -1) 22) (return 10))
    (unless (= (counts.get-value-or (& map) 1 -1) -1) (return 11))
    (counts.insert! map replacement-key 33)
    (unless (= (counts.find-index (& map) replacement-key) 5) (return 26))
    (unless (= (counts.deleted (& map)) 0) (return 27))
    (unless (= (counts.len (& map)) 2) (return 12))
    (unless
      (number-eq.eq (& 33) (& (counts.get-value-or (& map) replacement-key -1)))
      (return 13))
    (when (number-eq.eq? (& 22) (& 33)) (return 14))
    42))