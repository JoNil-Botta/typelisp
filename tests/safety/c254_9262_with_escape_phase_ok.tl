;; #9262: `with-escape` on an atomic arena never rewinds it, so it is safe beside
;; a dropped worker and an active phase token.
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
      [owner : arena.Arena (arena.make-atomic)]
      [text : String (in-arena owner (string.append "owned" "-text"))]
      [p (arena.phase owner)]
      (let
        [_
          (ti.spawn
            (lambda () : i64
              (let
                [_ (time.sleep-ms 20)]
                [own (in-arena owner (string.append "work" "er"))]
                [_ (time.sleep-ms 60)]
                [n : i64
                  (if (and
                    (string.eq text "owned-text")
                    (string.eq own "worker"))
                    10
                    (io.panic "the worker lost a value of the arena"))]
                n)))]
        unit)
      (let
        [n : i64
          (with-escape
            owner
            (let
              [_ (time.sleep-ms 40)]
              (in-arena owner 42)))]
        [_ (time.sleep-ms 80)]
        n))))