;; `stdlib.io/io-stdin-eof-state` is atomic, so safe spawned tasks may read
;; stdin chunks in both source and prebuilt `.tlci` modes. With stdin at EOF,
;; eight workers that start together must each see the sticky EOF state.
(import stdlib.atomic)
(import stdlib.byte_buf)
(import stdlib.io)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define ready : atomic.AtomicI64Buffer
  (atomic.i64-buffer 1))

(define (worker) : i64
  (atomic.atomic-i64-add! (& ready) 0 1)
  (while (< (atomic.atomic-i64-load (& ready) 0) 8)
    unit)
  (let
    [chunk : byte_buf.ByteBuf (io.read-stdin-bytes 16)]
    (if (and (= (byte_buf.length (& chunk)) 0) (io.stdin-eof?))
      1
      0)))

;; Spawn `n` workers that stay live together, then join them all.
(define (fan [n : i64]) : i64
  (if (= n 0)
    0
    (match (ti.spawn
      (lambda () : i64
        (worker)))
      [(ti.I64SpawnOk h)
        (let
          [rest : i64 (fan (- n 1))]
          (+ rest (ti.join-value-or (ti.join h) 0)))]
      [(ti.I64SpawnErr _) 0])))

(define (main) : i64
  (if (= (fan 8) 8)
    42
    1))