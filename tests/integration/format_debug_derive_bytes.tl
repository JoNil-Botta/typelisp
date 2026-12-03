(import stdlib.byte_buf as bb)
(import stdlib.debug)
(import stdlib.format as fmt)
(import stdlib.string)
(import stdlib.str_cat)

(defstruct ByteViews
  (:lifetimes read write)
  (shared (& read bytes))
  (exclusive (&mut write bytes)))

(defstruct Packet
  (:lifetimes read write)
  (owned bb.ByteBuf)
  (views (ByteViews read write)))

(import (debug.derive (type (Packet read write))) as packet-debug)

(define (replay-mutable? [view : (&mut input bytes)]) : bool
  (let
    [plan (fmt.args "{0:?}/{0:X?}" view)]
    [expected "[121, 122]/[79, 7A]"]
    (and
      (string.eq (fmt.format plan) expected)
      (string.eq (fmt.format plan) expected))))

(define (check-packet
  [shared : (& read bytes)]
  [exclusive : (&mut write bytes)]) : i64
  (let
    [packet : (Packet read write)
      (Packet
        (bb.push (bb.from-string "a") (cast 255 : u8))
        (ByteViews shared exclusive))]
    [plan (fmt.args "{0:?}/{0:X?}" packet)]
    [decimal
      "Packet { owned: [97, 255], views: ByteViews { shared: [65, 98], exclusive: [121, 122] } }"]
    [hex
      "Packet { owned: [61, FF], views: ByteViews { shared: [41, 62], exclusive: [79, 7A] } }"]
    [expected (str_cat.str-cat decimal "/" hex)]
    (unless (string.eq (fmt.format "{:?}" packet) decimal) (return 2))
    (unless (string.eq (fmt.format "{:X?}" packet) hex) (return 3))
    (unless (string.eq (fmt.format plan) expected) (return 4))
    (unless (string.eq (fmt.format plan) expected) (return 5))
    42))

(define (main) : i64
  (let
    [source (bb.from-string "Ab")]
    [other (bb.from-string "xyz")]
    (unless
      (replay-mutable?
        (bb.bytes-mut-slice-view (bb.as-mut-bytes (&mut other)) 1 2))
      (return 1))
    (check-packet
      (bb.as-bytes source)
      (bb.bytes-mut-slice-view (bb.as-mut-bytes (&mut other)) 1 2))))