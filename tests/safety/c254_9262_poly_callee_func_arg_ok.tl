;; #9262: `with-escape` on an atomic arena never rewinds it, so it is safe beside
;; a worker a lifetime-polymorphic callee starts and drops.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)
(import stdlib.io)
(import stdlib.time)

(extern (tl_arena_poison_enable) : unit)

(define g-owner
  (arena.make-atomic))

(define (run-poly [_o : (& a (arena.Arena r))] [f : (-> (in r ti.SpawnResult))]) : unit
  (let
    [_ (f)]
    unit))

(define (main) : i64
  (begin
    (tl_arena_poison_enable)
    (let
      [f
        (lambda () : ti.SpawnResult
          (let
            [text (in-arena g-owner (string.append "owned" "-text"))]
            (ti.spawn
              (lambda () : i64
                (let
                  [_ (time.sleep-ms 60)]
                  [n : i64
                    (if (string.eq text "owned-text")
                      10
                      (io.panic "the worker lost a value of the arena"))]
                  n)))))]
      (run-poly (& g-owner) f)
      (let
        [n : i64
          (with-escape
            g-owner
            (let
              [_ (time.sleep-ms 40)]
              (in-arena g-owner 42)))]
        [_ (time.sleep-ms 80)]
        n))))