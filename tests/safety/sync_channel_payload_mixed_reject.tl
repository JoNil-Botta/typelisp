(import stdlib.arena)
(import stdlib.string)
(import stdlib.sync)

(defstruct Message
  (first String)
  (second String))

(import (sync.channel Message) as queue)

(define (publish [channel : (& queue.Channel)]) : queue.SendResult
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [ordinary : String (string.append "default" "-arena")]
    [mixed : Message
      (in-arena owner (Message (string.append "atomic" "-arena") ordinary))]
    (queue.send channel mixed)))

(define (main) : i64
  0)