;; A joined vector result of a thread that allocated in an atomic arena survives that arena's destroy.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import stdlib.sync)
(import (sync.channel String) as texts)
(import stdlib.vector)
(import (vector.vector i64) as thread-i64-vec)

(extern (tl_arena_poison_enable) : unit)

(define (main) : i64
  (tl_arena_poison_enable)
  (let
    [a (arena.make-atomic)]
    (match (thread.spawn-i64-vec
      (lambda () : thread-i64-vec.Vec
        (in-arena
          a
          (let
            [v (thread-i64-vec.new)]
            (thread-i64-vec.push-ref! (&mut v) 42)
            v))))
      [(ThreadI64VecSpawnErr _) 1]
      [(ThreadI64VecSpawnOk w)
        (match (thread.join-i64-vec w)
          [(ThreadI64VecJoinOk v)
            (arena.destroy-safe! a)
            (let
              [u (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ")]
              [u2 (string.append "ABCDEFGHIJKLMNOP" "QRSTUVWXYZ")]
              (thread-i64-vec.get (& v) 0 7))]
          [(ThreadI64VecJoinErr _) 2])])))