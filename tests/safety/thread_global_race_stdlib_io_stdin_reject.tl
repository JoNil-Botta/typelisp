;; Safe stdlib functions that mutate unsynchronized globals (`stdlib.io/io-stdin-eof-state`)
;; must be rejected inside spawned tasks in both source and prebuilt `.tlci` modes.
(import stdlib.io)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (main) : i64
  (match (ti.spawn
    (lambda () : i64
      (let
        [_chunk (io.read-stdin-bytes 16)]
        0)))
    [(ti.I64SpawnOk h) (ti.join-value-or (ti.join h) 1)]
    [(ti.I64SpawnErr _) 2]))