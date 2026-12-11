;; #11304: mutually recursive helpers that with-escape the arena
;; keeps what a worker allocates in it meanwhile.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)
(import stdlib.time)

(extern (tl_arena_poison_enable) : unit)

(define (leaf-rewind [a : (arena.Arena r)]) : i64
  (with-escape
    a
    (let
      [_ (time.sleep-ms 40)]
      (string.string-length (string.append "xx" "yy")))))

(define (ping [n : i64] [a : (arena.Arena r)]) : i64
  (if (<= n 0)
    (leaf-rewind a)
    (pong (- n 1) a)))

(define (pong [n : i64] [a : (arena.Arena r)]) : i64
  (if (<= n 0)
    0
    (ping (- n 1) a)))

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
            [n (ping 2 owner)]
            (if (= (+ n (ti.join-value-or (ti.join w) -1)) 14)
              42
              102))]))))