;; #11304 accept: helpers that with-escape only their own local `arena.make` scratch (let- or with-bound) run inside an atomic arena while a worker is live.
(import stdlib.arena)
(import stdlib.string)
(import stdlib.thread)
(import (thread.handle i64) as ti)

(define (let-scratch) : i64
  (let
    [s (arena.make)]
    (with-escape s (string.string-length (string.append "a" "b")))))

(define (with-scratch-owner) : i64
  (with
    ([scratch (arena.make) arena.destroy-safe!])
    (with-escape scratch (string.string-length (string.append "cc" "dd")))))

(define (main) : i64
  (let
    [owner (arena.make-atomic)]
    [text (in-arena owner (string.append "owned" "-text"))]
    (match (ti.spawn
      (lambda () : i64
        (string.string-length text)))
      [(ti.I64SpawnErr _) 1]
      [(ti.I64SpawnOk w)
        (let
          [n : i64 (in-arena owner (+ (let-scratch) (with-scratch-owner)))]
          [m : i64 (+ (let-scratch) (with-scratch-owner))]
          [joined : i64 (ti.join-value-or (ti.join w) -1)]
          (if (and (= n 6) (= m 6) (= joined 10))
            42
            2))])))