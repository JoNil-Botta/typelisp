;; A scalar-only channel message is structurally Copyable, so the source
;; remains usable after the send.
(import stdlib.sync)

(defstruct Pair
  (left i64)
  (right i64))

(import (sync.channel Pair) as pairs)

(define (main) : i64
  (match (pairs.create 1)
    [(pairs.CreateErr _) 1]
    [(pairs.CreateOk channel-owned)
      (with
        ([channel channel-owned pairs.release])
        (let
          [msg : Pair (Pair 20 22)]
          [sent : pairs.SendResult (pairs.send (& channel) msg)]
          [after : i64 msg.left]
          (match sent
            [(pairs.SendOk) after]
            [(pairs.SendCommittedPoisoned) after]
            [(pairs.SendErr _ _) 2])))]))