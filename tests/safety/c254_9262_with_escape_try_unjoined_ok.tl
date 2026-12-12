;; #9262: `with-escape` on an atomic arena never rewinds it, so it is safe beside
;; a dropped worker, the form left by a `try` error exit.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)
(import stdlib.io)
(import stdlib.time)

(extern (tl_arena_poison_enable) : unit)

(defenum I64Result
  (Ok i64)
  (Err i64))

(define (run [r : I64Result]) : I64Result
  (let
    [owner (arena.make-atomic)]
    [text (in-arena owner (string.append "owned" "-text"))]
    (I64Result.Ok
      (with-escape
        (begin
          (match (ti.spawn
            (lambda () : i64
              (let
                [_ (time.sleep-ms 60)]
                [n : i64
                  (if (string.eq text "owned-text")
                    10
                    (io.panic "the worker lost a value of the arena"))]
                n)))
            [(ti.I64SpawnErr _) unit]
            [(ti.I64SpawnOk _) unit])
          owner)
        (let
          [v : i64 (try r)]
          (while true
            unit)
          v)))))

(define (main) : i64
  (begin
    (tl_arena_poison_enable)
    (match (let
      [r (run (I64Result.Err 42))]
      [_ (time.sleep-ms 80)]
      r)
      [(I64Result.Ok n) n]
      [(I64Result.Err e) e])))