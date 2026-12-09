;; `serialize.encoder` must produce exactly the value the full serializer's
;; encoder produces, including through nested structs, enums and arrays.
(import stdlib.json)
(import stdlib.serialize)
(import stdlib.string)
(import serialize_enum_fixture as enum_fixture)

(defstruct Leaf
  (zip i64)
  (city String))

(defstruct Branch
  (leaf Leaf)
  (status enum_fixture.Status)
  (leaves (Array Leaf 2))
  (samples (__tl_dyn-array i64)))

(defstruct Root
  (id u64)
  (active bool)
  (branch Branch)
  (statuses (Array enum_fixture.Status 3))
  (pair (Tuple i64 Leaf)))

(import (serialize.serialize json Root) as root_full)
(import (serialize.encoder json Root) as root_enc)
(import (serialize.encoder json Root) as root_enc_again)

(define (make-root [id : u64] [status : enum_fixture.Status]) : Root
  (let
    [samples : (__tl_dyn-array i64) (__tl_make-array 5 -6 7)]
    (Root
      id
      (= (% id 2) 1)
      (Branch
        (Leaf 90210 "Malmo")
        status
        (array (Leaf 1 "a") (Leaf 2 "b\"q"))
        samples)
      (array (enum_fixture.idle) (enum_fixture.moved) (enum_fixture.detailed))
      (tuple 3 (Leaf 4 "d")))))

(define (text [value : json.Value]) : String
  (match value
    [(json.JsonValue found) (json.stringify found)]))

(define (same-encoding? [value : Root]) : bool
  (let
    [full : String (text (root_full.encode-ref (& value)))]
    [enc : String (text (root_enc.encode-ref (& value)))]
    [again : String (text (root_enc_again.encode value))]
    (and (> (string-length full) 0) (string.eq full enc) (string.eq full again))))

(define (main) : i64
  (if (and
    (same-encoding? (make-root 7 (enum_fixture.detailed)))
    (same-encoding? (make-root 8 (enum_fixture.wide)))
    (same-encoding? (make-root 0 (enum_fixture.scored -3))))
    42
    1))