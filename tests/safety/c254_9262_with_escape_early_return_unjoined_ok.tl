;; #9262: `with-escape` on an atomic arena never rewinds it, so it is safe beside
;; a dropped worker, the form left by an early return.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)
(import stdlib.io)
(import stdlib.time)

(extern (tl_arena_poison_enable) : unit)

(define (run) : i64
  (let
    [owner : arena.Arena (arena.make-atomic)]
    [text : String (in-arena owner (string.append "owned" "-text"))]
    (match (ti.spawn
      (lambda () : i64
        (let
          [_ (time.sleep-ms 20)]
          [own (in-arena owner (string.append "work" "er"))]
          [_ (time.sleep-ms 60)]
          [n : i64
            (if (and (string.eq text "owned-text") (string.eq own "worker"))
              10
              (io.panic "the worker lost a value of the arena"))]
          n)))
      [(ti.I64SpawnErr _) unit]
      [(ti.I64SpawnOk _) unit])
    (with-escape
      owner
      (let
        [_ (time.sleep-ms 40)]
        (return 42)))))

(define (main) : i64
  (begin
    (tl_arena_poison_enable)
    (let
      [n (run)]
      [_ (time.sleep-ms 80)]
      n)))