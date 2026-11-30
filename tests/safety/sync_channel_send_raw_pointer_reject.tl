(import stdlib.sync)

(defstruct RawChannelMessage
  (ptr (Ptr i64)))

(import (sync.channel RawChannelMessage) as raw)

(define (main) : i64
  (match (raw.create 1)
    [(CreateErr _) 1]
    [(CreateOk channel)
      (unsafe
        (match (raw.send
          (& channel)
          (RawChannelMessage (int->ptr (cast 0 : u64) : (Ptr i64))))
          [(SendOk) 42]
          [_ 2]))]))