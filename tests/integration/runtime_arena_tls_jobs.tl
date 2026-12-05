(import stdlib.arena)
(import stdlib.runtime)
(import stdlib.thread)

(define (observe-context [selected : i64]) : i64
  (let
    [previous : i64 (runtime.runtime-arena-current)]
    (unsafe
      (runtime.runtime-arena-set selected))
    (let
      [installed : i64 (runtime.runtime-arena-current)]
      [storage : (__tl_dyn-array i64) (__tl_make-array i64 4)]
      (set! (array-ref storage 3) 81)
      (unsafe
        (runtime.runtime-arena-set previous))
      (if (and
        (= installed selected)
        (!= previous selected)
        (= (runtime.runtime-arena-current) previous)
        (= (array-ref storage 3) 81))
        42
        0))))

(define (run-context-jobs) : i64
  (let
    [a : arena.Arena (arena.make-atomic)]
    [b : arena.Arena (arena.make-atomic)]
    [home : i64 (runtime.runtime-arena-current)]
    (match (unsafe
      (thread.spawn observe-context (arena.raw-handle a)))
      [(ThreadSpawnErr _) 1]
      [(ThreadSpawnOk worker)
        (let
          [local : i64 (observe-context (arena.raw-handle b))]
          [result
            (unsafe
              (thread.join worker))]
          (match result
            [(ThreadJoinErr _) 2]
            [(ThreadJoinOk remote)
              (arena.destroy-safe! b)
              (arena.destroy-safe! a)
              (if (and
                (= local 42)
                (= remote 42)
                (= (runtime.runtime-arena-current) home))
                42
                3)]))])))

(define (main) : i64
  (let
    ;; Windows spawn allocates its join-result cell in the caller's arena.
    [caller : arena.Arena (arena.make)]
    [status : i64 (in-arena caller (run-context-jobs))]
    ;; A failed join leaves the worker's result cell potentially live.
    (unless (= status 2) (arena.destroy-safe! caller))
    status))