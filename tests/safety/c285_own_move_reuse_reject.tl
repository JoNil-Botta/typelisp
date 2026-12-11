;; Adversarial check: use of a moved non-Copy struct value.
(defstruct Packet
  (id i64)
  (payload String))

(define (consume [p : Packet]) : i64
  p.id)

(define (main) : i64
  (let
    [pkt : Packet (Packet 7 "abc")]
    [first : i64 (consume pkt)]
    (+ first pkt.id)))