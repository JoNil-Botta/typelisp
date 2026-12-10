;; #9262: early exit in later operand of multi-arg join-helper call leaks handle.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)

(define (join-with-tag [w : ti.Handle] [tag : i64]) : i64
  (match (ti.join w)
    [(ti.I64JoinOk v) (+ v tag)]
    [(ti.I64JoinErr _) -1]))

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [i : i64 0]
    [flag : bool true]
    (while (< i 1)
      (set! i 1)
      (match (ti.spawn
        (lambda () : i64
          (string-length (in-arena owner (string.append "owned" "-text")))))
        [(ti.I64SpawnErr _) unit]
        [(ti.I64SpawnOk w)
          (let
            [_ : i64
              (join-with-tag
                w
                (if flag
                  (break)
                  1))]
            unit)]))
    (arena.destroy-safe! owner)
    42))