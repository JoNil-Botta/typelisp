;; Spawning inside in-arena would place the task bookkeeping in that arena.
(import stdlib.arena)
(import stdlib.io)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (spin [n : i64]) : i64
  (let
    [i : i64 0]
    [acc : i64 0]
    (while (< i n)
      (set! acc (bit-xor acc (* i 7)))
      (set! i (+ i 1)))
    acc))

(define (main) : i64
  (let
    [n : i64 42]
    [owner : arena.Arena (arena.make-atomic)]
    (match (in-arena
      owner
      (ti.spawn
        (lambda () : i64
          (let
            [d : i64 (spin 200000000)]
            (io.println "worker n={} {}" n (bit-and d 1))
            n))))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk _) 0])
    (arena.destroy-safe! owner)
    (io.println "main destroyed {}" (bit-and (spin 800000000) 1))
    42))