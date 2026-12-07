;; A channel cannot carry closures.
(import stdlib.arena)
(import stdlib.sync)
(import stdlib.string)
(import (sync.channel (-> i64)) as fc)

(define (zero) : i64
  0)

(define (main) : i64
  (match (fc.create 1)
    [(fc.CreateErr _) 1]
    [(fc.CreateOk co)
      (with
        ([ch co fc.release])
        (let
          [n : i64 42]
          [r : (& n i64) (& n)]
          (match (fc.send
            (& ch)
            (lambda () : i64
              (deref r)))
            [(fc.SendOk) 0]
            [_ 3]))
        (match (fc.recv (& ch))
          [(fc.RecvOk f) (f)]
          [_ 4]))]))