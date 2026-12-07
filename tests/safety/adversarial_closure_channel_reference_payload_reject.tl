;; A channel cannot carry borrowed references.
(import stdlib.arena)
(import stdlib.sync)
(import stdlib.string)
(import (sync.channel (& static i64)) as rc)

(define (main) : i64
  (match (rc.create 1)
    [(rc.CreateErr _) 1]
    [(rc.CreateOk co)
      (with
        ([ch co rc.release])
        (let
          [n : i64 42]
          (match (rc.send (& ch) (& n))
            [(rc.SendOk) 0]
            [_ 3]))
        (match (rc.recv (& ch))
          [(rc.RecvOk r) (deref r)]
          [_ 4]))]))