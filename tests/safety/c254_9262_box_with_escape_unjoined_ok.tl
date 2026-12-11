;; #9262: `with-escape` on an atomic arena never rewinds it, so it is safe beside
;; an unjoined worker, the arena reached through a Box.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)
(import stdlib.io)
(import stdlib.time)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (begin
    (tl_arena_poison_enable)
    (let
      [b (box (arena.make-atomic))]
      [text (in-arena (deref b) (string.append "owned" "-text"))]
      [th
        (ti.spawn
          (lambda () : i64
            (let
              [_ (time.sleep-ms 60)]
              [n : i64
                (if (string.eq text "owned-text")
                  10
                  (io.panic "the worker lost a value of the arena"))]
              n)))]
      (let
        [n : i64
          (with-escape
            (deref b)
            (let
              [_ (time.sleep-ms 40)]
              (in-arena (deref b) 42)))]
        [_ (time.sleep-ms 80)]
        n))))