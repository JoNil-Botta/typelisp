;; The parent may not grow a vector a running task captured.
(import stdlib.thread)
(import stdlib.io)
(import stdlib.iterator)
(import (thread.handle i64) as ti)

(define (j [h : ti.Handle]) : i64
  (ti.join-value-or (ti.join h) -1))

(define (ok [r : ti.SpawnResult]) : ti.Handle
  (match r
    [(ti.I64SpawnOk h) h]
    [(ti.I64SpawnErr _) (io.panic "spawn failed")]))

(import stdlib.arena)
(import stdlib.vector)
(import (vector.vector i64) as v64)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [items : v64.Vec (in-arena owner (v64.new))]
    (v64.push-ref! (&mut items) 5)
    (let
      [a
        (ok
          (ti.spawn
            (lambda () : i64
              (let
                [s : i64 0]
                (for [k (iterator.range 0 200000)]
                  (set! s (+ s (v64.get (& items) 0 0))))
                (/ s 200000)))))]
      (for [k (iterator.range 0 100000)]
        (in-arena owner (v64.push-ref! (&mut items) 5)))
      (let
        [r (j a)]
        (if (= r 5)
          42
          1)))))