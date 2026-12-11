;; #9262: `with-escape` on an atomic arena never rewinds it, so it is safe beside
;; a dropped worker, the arena in a module-global struct.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)
(import stdlib.io)
(import stdlib.time)

(extern (tl_arena_poison_enable) : unit)

(defstruct Holder
  (:lifetimes r)
  (a (arena.Arena r)))

(define g-h
  (Holder (arena.make-atomic)))

(define (main) : i64
  (begin
    (tl_arena_poison_enable)
    (let
      [text (in-arena g-h.a (string.append "owned" "-text"))]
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
      (let
        [n : i64
          (with-escape
            g-h.a
            (let
              [_ (time.sleep-ms 40)]
              (in-arena g-h.a 42)))]
        [_ (time.sleep-ms 80)]
        n))))