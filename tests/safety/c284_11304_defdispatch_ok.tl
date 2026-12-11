;; #11304: a defdispatch variant that with-escapes the arena
;; keeps what a worker allocates in it meanwhile.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.time)

(extern (tl_arena_poison_enable) : unit)

(define (fast-rewind [a : arena.Arena]) : i64
  (with-escape
    a
    (let
      [_ (time.sleep-ms 40)]
      (string.string-length (string.append "xx" "yy")))))

(define (plain-read [_a : arena.Arena]) : i64
  1)

(defdispatch choose-work (avx2 fast-rewind) (scalar plain-read))

(define (main) : i64
  (begin
    (tl_arena_poison_enable)
    (let
      [owner (arena.make-atomic)]
      [text (in-arena owner (string.append "owned" "-text"))]
      (match (ti.spawn
        (lambda () : i64
          (let
            [_ (time.sleep-ms 20)]
            [own (in-arena owner (string.append "work" "er"))]
            [_ (time.sleep-ms 60)]
            (if (and (string.eq text "owned-text") (string.eq own "worker"))
              10
              100))))
        [(ti.I64SpawnErr _) 1]
        [(ti.I64SpawnOk w)
          (let
            [n (choose-work owner)]
            (if (= (+ n (ti.join-value-or (ti.join w) -1)) 14)
              42
              102))]))))