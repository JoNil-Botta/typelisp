(defstruct Payload
  (score i64)
  (text String))

(defstruct State
  (payload Payload))

(define answer : i64
  10)
(define state : State
  (State (Payload 4 "global")))