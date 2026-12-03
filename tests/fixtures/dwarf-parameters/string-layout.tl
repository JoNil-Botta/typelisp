(import stdlib.string)

(defstruct Packet
  (text String)
  (sentinel i64))

(defstruct Envelope
  (tag i64)
  (packet Packet))

(define (probe [borrowed : (& str)] [wrapper : (& Envelope)]) : i64
  (+ (string.string-length borrowed) wrapper.packet.sentinel))

(define (main) : i64
  (let
    [env (Envelope 7 (Packet "data" 33))]
    (- (probe (& env.packet.text) (& env)) 37)))