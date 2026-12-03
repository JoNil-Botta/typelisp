(import stdlib.string)
(import stdlib.sync)
(import (sync.channel String) as queue)

(define (main) : i64
  (match (queue.create 1)
    [(CreateErr _) 1]
    [(CreateOk channel-owned)
      (with
        ([channel channel-owned queue.release])
        (let
          [closed : bool (queue.close (& channel))]
          (match (queue.send (& channel) "still mine")
            [(SendErr _ returned)
              (if (and closed (string.eq returned "still mine"))
                42
                2)]
            [_ 3])))]))