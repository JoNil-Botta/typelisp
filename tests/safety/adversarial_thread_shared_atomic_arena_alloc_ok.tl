;; A task and its parent allocate in one atomic arena concurrently; the task is joined first.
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
(import stdlib.string)

(define (work [owner : (& owner arena.Arena)]) : i64
  0)

(define (main) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [a
      (ok
        (ti.spawn
          (lambda () : i64
            (let
              [bad : i64 0]
              (for [k (iterator.range 0 20000)]
                (let
                  [s : String
                    (in-arena owner (string.append "aaaaaaaa" "bbbbbbbb"))]
                  (when
                    (not (string.eq s "aaaaaaaabbbbbbbb"))
                    (set! bad (+ bad 1)))))
              bad))))]
    [bad2 : i64 0]
    (for [k (iterator.range 0 20000)]
      (let
        [s : String (in-arena owner (string.append "cccccccc" "dddddddd"))]
        (when (not (string.eq s "ccccccccdddddddd")) (set! bad2 (+ bad2 1)))))
    (let
      [bad1 (j a)]
      (if (= (+ bad1 bad2) 0)
        42
        1))))