(defstruct Payload
  (score i64))

(defstruct State
  (payload Payload))

(define state : State
  (State (Payload 4)))