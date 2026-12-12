;; #9262: `with-escape` on an atomic arena never rewinds it, so it is safe beside
;; a worker started through a lifetime-permuting recursive enum.
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.arena)
(import stdlib.string)
(import stdlib.io)
(import stdlib.time)

(extern (tl_arena_poison_enable) : unit)

(define g-owner
  (arena.make-atomic))

(defenum Swp
  (:lifetimes r1 r2)
  (Leaf (-> (in r1 ti.SpawnResult)) (& r2 i64))
  (Flip (Box (Swp r2 r1))))

(define (run-swp [s : (& a (Swp r1 r2))]) : unit
  (match s
    [(Swp.Leaf f _)
      (let
        [_ (f)]
        unit)]
    [(Swp.Flip inner) (run-swp (& (deref inner)))]))

(define (main) : i64
  (begin
    (tl_arena_poison_enable)
    (let
      [dummy : i64 0]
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
      [s (Swp.Flip (box (Swp.Leaf f (& dummy))))]
      (run-swp (& s))
      (let
        [n : i64
          (with-escape
            g-owner
            (let
              [_ (time.sleep-ms 40)]
              (in-arena g-owner 42)))]
        [_ (time.sleep-ms 80)]
        n))))